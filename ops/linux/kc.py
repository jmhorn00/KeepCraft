#!/usr/bin/env python3
"""Keepcraft ops helper: the bits that are painful in bash. Stdlib only, Python 3.8+.

Called by lib.sh and the ops scripts; not a public interface. Subcommands:

  duration 3h                       -> seconds
  until HH:MM                       -> seconds until the next local HH:MM
  java-major JAVA                   -> major version of a java binary
  java-required MC_VERSION [CACHE]  -> Java major the MC version needs
  version-cmp A B                   -> -1 / 0 / 1 (Minecraft versions)
  port-free PORT                    -> exit 0 if bindable
  props-get FILE KEY                -> value from a .properties file
  props-set FILE KEY=VALUE...       -> set keys in place
  lock-meta LOCKFILE                -> mc=, loader=, lock_hash= lines
  players "LIST OUTPUT"             -> online max names(csv)
  spark "SPARK TPS OUTPUT"          -> tps mspt (or "null null")
  manifest-write OUT key=value...   -> write backup manifest v1
  manifest-set FILE key=value...    -> update fields (dotted keys ok)
  last-backup-write OUT key=value...
  gfs-prune DIR SERVER H D W [--dry-run] -> deletes old backups, prints them
  backup-list DIR [--json]
  json-get FILE dotted.key
  status-json                       -> status v1 from KC_* env vars
  crash-summary FILE                -> one-line summary of a crash report
  notify TARGET                     -> send KC_EVENT/KC_LEVEL/KC_MESSAGE to a target
"""

from __future__ import annotations

import datetime as dt
import glob
import hashlib
import json
import os
import re
import socket
import subprocess
import sys
import urllib.request

UTC = dt.timezone.utc
BACKUP_RE = re.compile(
    r"^(?P<server>.+)_(?P<date>\d{4}-\d{2}-\d{2})_(?P<time>\d{4})(?P<sec>\d{2})?"
    r"\.(?P<ext>tar\.zst|tar\.gz)$"
)


def die(msg: str, code: int = 1) -> None:
    print(f"kc.py: {msg}", file=sys.stderr)
    sys.exit(code)


# ---------------------------------------------------------------- time
def duration(s: str) -> int:
    s = s.strip()
    if not s:
        return 0
    m = re.fullmatch(r"(\d+)\s*([smhdw]?)", s)
    if not m:
        die(f"bad duration {s!r}", 3)
    n, unit = int(m.group(1)), m.group(2) or "s"
    return n * {"s": 1, "m": 60, "h": 3600, "d": 86400, "w": 604800}[unit]


def seconds_until(hhmm: str, now: dt.datetime | None = None) -> int:
    now = now or dt.datetime.now()
    h, m = (int(x) for x in hhmm.split(":"))
    target = now.replace(hour=h, minute=m, second=0, microsecond=0)
    if target <= now:
        target += dt.timedelta(days=1)
    return int((target - now).total_seconds())


def iso(t: dt.datetime) -> str:
    return t.astimezone(UTC).strftime("%Y-%m-%dT%H:%M:%SZ")


def parse_iso(s: str) -> dt.datetime:
    return dt.datetime.strptime(s.replace("Z", "+0000"), "%Y-%m-%dT%H:%M:%S%z")


# ---------------------------------------------------------------- versions
def parse_mc(v: str) -> tuple[int, ...]:
    """1.21.4 and 26.1[.2] both sort correctly as int tuples (1.x < 26.x)."""
    m = re.fullmatch(r"(\d+)\.(\d+)(?:\.(\d+))?", v.strip())
    if not m:
        die(f"unsupported Minecraft version {v!r} (snapshots are not supported)", 3)
    return tuple(int(x or 0) for x in m.groups())


def version_cmp(a: str, b: str) -> int:
    pa, pb = parse_mc(a), parse_mc(b)
    return (pa > pb) - (pa < pb)


def java_required_offline(mc: str) -> int:
    v = parse_mc(mc)
    if v >= (26, 0, 0):
        return 25
    if v >= (1, 20, 5):
        return 21
    if v >= (1, 18, 0):
        return 17
    if v >= (1, 17, 0):
        return 16
    return 8


def java_required(mc: str, cache: str | None = None) -> int:
    if cache and os.path.exists(cache):
        try:
            with open(cache) as f:
                data = json.load(f)
            if mc in data:
                return int(data[mc])
        except (OSError, ValueError):
            pass
    req = None
    if os.environ.get("KC_OFFLINE") != "1":
        try:
            with urllib.request.urlopen(
                "https://piston-meta.mojang.com/mc/game/version_manifest_v2.json", timeout=5
            ) as r:
                manifest = json.load(r)
            url = next(x["url"] for x in manifest["versions"] if x["id"] == mc)
            with urllib.request.urlopen(url, timeout=5) as r:
                req = int(json.load(r)["javaVersion"]["majorVersion"])
        except Exception:  # noqa: BLE001 - offline, unknown version: fall back
            req = None
    if req is None:
        return java_required_offline(mc)
    if cache:
        try:
            data = {}
            if os.path.exists(cache):
                with open(cache) as f:
                    data = json.load(f)
            data[mc] = req
            with open(cache, "w") as f:
                json.dump(data, f)
        except (OSError, ValueError):
            pass
    return req


def java_major(java: str) -> int:
    try:
        out = subprocess.run(
            [java, "-version"], capture_output=True, text=True, timeout=30
        )
    except (OSError, subprocess.TimeoutExpired):
        die(f"cannot run {java}", 3)
    text = out.stderr + out.stdout
    m = re.search(r'version "(\d+)(?:\.(\d+))?', text)
    if not m:
        die(f"cannot parse java version from: {text.strip()[:200]}", 3)
    major = int(m.group(1))
    if major == 1 and m.group(2):  # 1.8 -> 8
        major = int(m.group(2))
    return major


# ---------------------------------------------------------------- files
def props_read(path: str) -> dict[str, str]:
    out: dict[str, str] = {}
    try:
        with open(path, encoding="utf-8") as f:
            for line in f:
                line = line.rstrip("\n")
                if line and not line.startswith("#") and "=" in line:
                    k, v = line.split("=", 1)
                    out[k.strip()] = v.strip()
    except OSError:
        pass
    return out


def props_set(path: str, pairs: list[str]) -> None:
    updates = dict(p.split("=", 1) for p in pairs)
    lines: list[str] = []
    if os.path.exists(path):
        with open(path, encoding="utf-8") as f:
            lines = f.read().splitlines()
    seen = set()
    for i, line in enumerate(lines):
        if "=" in line and not line.startswith("#"):
            k = line.split("=", 1)[0].strip()
            if k in updates:
                lines[i] = f"{k}={updates[k]}"
                seen.add(k)
    lines += [f"{k}={v}" for k, v in updates.items() if k not in seen]
    tmp = path + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        f.write("\n".join(lines) + "\n")
    os.replace(tmp, path)


def lock_meta(path: str) -> dict[str, str]:
    out = {"mc": "", "loader": "", "lock_hash": ""}
    if not os.path.exists(path):
        return out
    with open(path, "rb") as f:
        raw = f.read()
    out["lock_hash"] = "sha256:" + hashlib.sha256(raw).hexdigest()
    try:
        import tomllib  # type: ignore[import-not-found]

        data = tomllib.loads(raw.decode("utf-8"))
        out["mc"] = str(data.get("meta", {}).get("minecraft", ""))
        loader = data.get("loader", {})
        if loader:
            out["loader"] = f"{loader.get('name', '')} {loader.get('version', '')}".strip()
    except Exception:  # noqa: BLE001 - python < 3.11 or bad toml: regex fallback
        m = re.search(r'^minecraft\s*=\s*"([^"]+)"', raw.decode("utf-8", "replace"), re.M)
        if m:
            out["mc"] = m.group(1)
    return out


def coerce(v: str):  # type: ignore[no-untyped-def]
    if v in ("true", "false"):
        return v == "true"
    if v in ("null", ""):
        return None
    if re.fullmatch(r"-?\d+", v):
        return int(v)
    return v


def set_dotted(d: dict, key: str, value) -> None:  # type: ignore[no-untyped-def, type-arg]
    parts = key.split(".")
    for p in parts[:-1]:
        d = d.setdefault(p, {})
    d[parts[-1]] = value


def write_json(path: str, data: dict) -> None:  # type: ignore[type-arg]
    tmp = path + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump(data, f, indent=1)
        f.write("\n")
    os.replace(tmp, path)


def read_json(path: str) -> dict:  # type: ignore[type-arg]
    try:
        with open(path, encoding="utf-8") as f:
            return json.load(f)  # type: ignore[no-any-return]
    except (OSError, ValueError):
        return {}


def manifest_write(out: str, pairs: list[str]) -> None:
    m: dict = {"schema": 1}  # type: ignore[type-arg]
    for p in pairs:
        k, v = p.split("=", 1)
        set_dotted(m, k, coerce(v) if k not in ("mc", "file", "server", "sha256") else v)
    m.setdefault("restore_test", {"at": None, "ok": None})
    m.setdefault("engine", "tar")
    for key in ("mc", "loader", "lock_hash"):
        if m.get(key) == "":
            m[key] = None
    write_json(out, m)


def manifest_set(path: str, pairs: list[str]) -> None:
    m = read_json(path)
    for p in pairs:
        k, v = p.split("=", 1)
        set_dotted(m, k, coerce(v))
    write_json(path, m)


# ---------------------------------------------------------------- backups
def backup_entries(directory: str) -> list[dict]:  # type: ignore[type-arg]
    out = []
    for path in glob.glob(os.path.join(directory, "*.tar.*")):
        name = os.path.basename(path)
        m = BACKUP_RE.match(name)
        if not m:
            continue
        t = dt.datetime.strptime(m.group("date") + m.group("time") + (m.group("sec") or "00"),
                                 "%Y-%m-%d%H%M%S")
        man = read_json(path + ".json")
        out.append({"path": path, "file": name, "time": t, "manifest": man})
    out.sort(key=lambda e: e["time"], reverse=True)
    return out


def gfs_keep(entries: list[dict], hourly: int, daily: int, weekly: int,  # type: ignore[type-arg]
             now: dt.datetime | None = None) -> set[str]:
    """Return the set of paths to keep. Entries must be sorted newest first."""
    now = now or dt.datetime.now()
    keep: set[str] = set()
    seen_h: set[str] = set()
    seen_d: set[str] = set()
    seen_w: set[str] = set()
    for e in entries:
        t: dt.datetime = e["time"]
        age = now - t
        if e["manifest"].get("trigger") == "pre-deploy":
            keep.add(e["path"])
        hk, dk = t.strftime("%Y-%m-%d %H"), t.strftime("%Y-%m-%d")
        iso_y, iso_w, _ = t.isocalendar()
        wk = f"{iso_y}-W{iso_w}"
        if age <= dt.timedelta(hours=hourly) and hk not in seen_h:
            keep.add(e["path"])
        if age <= dt.timedelta(days=daily) and dk not in seen_d:
            keep.add(e["path"])
        if age <= dt.timedelta(weeks=weekly) and wk not in seen_w:
            keep.add(e["path"])
        seen_h.add(hk)
        seen_d.add(dk)
        seen_w.add(wk)
    if entries:  # never delete the newest backup
        keep.add(entries[0]["path"])
    return keep


def gfs_prune(directory: str, hourly: int, daily: int, weekly: int, dry: bool) -> list[str]:
    entries = backup_entries(directory)
    keep = gfs_keep(entries, hourly, daily, weekly)
    deleted = []
    for e in entries:
        if e["path"] in keep:
            continue
        deleted.append(e["file"])
        if not dry:
            for p in (e["path"], e["path"] + ".json"):
                try:
                    os.remove(p)
                except FileNotFoundError:
                    pass
    return deleted


def human(n: float) -> str:
    for unit in ("B", "K", "M", "G", "T"):
        if n < 1024 or unit == "T":
            return f"{n:.0f}{unit}" if unit == "B" else f"{n:.1f}{unit}"
        n /= 1024
    return str(n)


# ---------------------------------------------------------------- server output
def players(text: str) -> tuple[int, int | None, list[str]]:
    # "There are 2 of a max of 20 players online: a, b"  (also "2/20" variants)
    m = re.search(r"There are (\d+) (?:of a max of|out of maximum) (\d+) players online:?\s*(.*)",
                  text)
    if not m:
        m2 = re.search(r"(\d+)\s*/\s*(\d+)", text)
        if m2:
            return int(m2.group(1)), int(m2.group(2)), []
        return 0, None, []
    names = [n.strip() for n in m.group(3).split(",") if n.strip()]
    return int(m.group(1)), int(m.group(2)), names


def spark(text: str) -> tuple[float | None, float | None]:
    text = re.sub(r"§.", "", text)
    tps = mspt = None
    m = re.search(r"TPS from last[^:]*:\s*\*?([\d.]+)", text)
    if m:
        tps = float(m.group(1))
    m = re.search(r"Tick durations[^:]*:\s*([\d.]+)/([\d.]+)", text)
    if m:
        mspt = float(m.group(2))  # median of the min/median/95th/max series
    return tps, mspt


def crash_summary(path: str) -> str:
    try:
        with open(path, encoding="utf-8", errors="replace") as f:
            text = f.read()
    except OSError:
        return ""
    desc = re.search(r"^Description:\s*(.+)$", text, re.M)
    exc = re.search(r"^([\w.$]+(?:Exception|Error)[^\n]*)$", text, re.M)
    parts = [x.group(1).strip() for x in (desc, exc) if x]
    return " | ".join(parts)[:500]


# ---------------------------------------------------------------- status
def env(name: str, default: str = "") -> str:
    return os.environ.get(name, default)


def env_int(name: str) -> int | None:
    v = env(name)
    return int(v) if re.fullmatch(r"-?\d+", v) else None


def env_float(name: str) -> float | None:
    try:
        return float(env(name))
    except ValueError:
        return None


def status_json() -> dict:  # type: ignore[type-arg]
    now = dt.datetime.now(UTC)
    lb = read_json(env("KC_LAST_BACKUP_FILE"))
    last_backup = {"age_s": None, "ok": None}
    if lb.get("at"):
        last_backup = {"age_s": int((now - parse_iso(lb["at"])).total_seconds()),
                       "ok": lb.get("ok")}
    last_rt = {"age_s": None, "ok": None}
    for e in backup_entries(env("BACKUP_DIR")) if env("BACKUP_DIR") else []:
        rt = e["manifest"].get("restore_test") or {}
        if rt.get("at"):
            last_rt = {"age_s": int((now - parse_iso(rt["at"])).total_seconds()),
                       "ok": rt.get("ok")}
            break
    names = [n for n in env("KC_PLAYER_NAMES").split(",") if n]
    pending = read_json(env("KC_RESTART_PENDING_FILE")) or None
    return {
        "schema": 1,
        "server": env("SERVER_NAME"),
        "state": env("KC_STATE", "down"),
        "pid": env_int("KC_PID"),
        "uptime_s": env_int("KC_UPTIME"),
        "players": {"online": env_int("KC_PLAYERS_ONLINE") or 0,
                    "max": env_int("KC_PLAYERS_MAX"), "names": names},
        "tps": env_float("KC_TPS"),
        "mspt": env_float("KC_MSPT"),
        "mc": env("KC_MC") or None,
        "release": env("KC_RELEASE") or None,
        "last_backup": last_backup,
        "last_restore_test": last_rt,
        "crashes_in_window": env_int("KC_CRASHES") or 0,
        "disk_free_bytes": env_int("KC_DISK_FREE"),
        "restart_pending": pending,
    }


# ---------------------------------------------------------------- notify
def http_post(url: str, payload: dict, headers: dict | None = None,  # type: ignore[type-arg]
              raw: bytes | None = None) -> None:
    data = raw if raw is not None else json.dumps(payload).encode()
    h = {"Content-Type": "application/json", "User-Agent": "keepcraft-ops"}
    h.update(headers or {})
    req = urllib.request.Request(url, data=data, headers=h, method="POST")
    with urllib.request.urlopen(req, timeout=15) as r:
        r.read()


def notify(target: str) -> None:
    server, event = env("SERVER_NAME"), env("KC_EVENT")
    level, msg = env("KC_LEVEL"), env("KC_MESSAGE")
    title = f"[{server}] {event} ({level})"
    icon = {"info": "ℹ️", "warn": "⚠️", "error": "🚨"}.get(level, "")
    if target == "discord":
        url = env("DISCORD_WEBHOOK_URL") or die("DISCORD_WEBHOOK_URL not set", 3)
        http_post(url, {"username": "Keepcraft", "content": f"{icon} **{title}**\n{msg}"[:1900]})
    elif target == "slack":
        url = env("SLACK_WEBHOOK_URL") or die("SLACK_WEBHOOK_URL not set", 3)
        http_post(url, {"text": f"{icon} *{title}*\n{msg}"})
    elif target == "ntfy":
        url = env("NTFY_URL") or die("NTFY_URL not set", 3)
        headers = {"Title": title, "Priority": {"error": "5", "warn": "4"}.get(level, "3"),
                   "Content-Type": "text/plain"}
        if env("NTFY_TOKEN"):
            headers["Authorization"] = "Bearer " + env("NTFY_TOKEN")
        http_post(url, {}, headers, raw=msg.encode())
    elif target == "webhook":
        url = env("WEBHOOK_URL") or die("WEBHOOK_URL not set", 3)
        http_post(url, {"server": server, "event": event, "level": level, "message": msg,
                        "at": iso(dt.datetime.now(UTC))})
    elif target == "email":
        import smtplib
        from email.message import EmailMessage

        to = env("EMAIL_TO") or die("EMAIL_TO not set", 3)
        m = EmailMessage()
        m["Subject"], m["From"], m["To"] = title, env("SMTP_FROM", "keepcraft@localhost"), to
        m.set_content(msg)
        with smtplib.SMTP(env("SMTP_HOST", "localhost"), int(env("SMTP_PORT", "25")),
                          timeout=15) as s:
            if env("SMTP_USER"):
                s.starttls()
                s.login(env("SMTP_USER"), env("SMTP_PASSWORD"))
            s.send_message(m)
    else:
        die(f"unknown notify target {target!r}", 3)


# ---------------------------------------------------------------- main
def main(argv: list[str]) -> int:
    if not argv:
        print(__doc__)
        return 3
    cmd, args = argv[0], argv[1:]
    if cmd == "duration":
        print(duration(args[0]))
    elif cmd == "until":
        print(seconds_until(args[0]))
    elif cmd == "java-major":
        print(java_major(args[0]))
    elif cmd == "java-required":
        print(java_required(args[0], args[1] if len(args) > 1 else None))
    elif cmd == "version-cmp":
        print(version_cmp(args[0], args[1]))
    elif cmd == "port-free":
        s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        try:
            s.bind(("0.0.0.0", int(args[0])))
        except OSError:
            return 1
        finally:
            s.close()
    elif cmd == "free-port":
        s = socket.socket()
        s.bind(("127.0.0.1", 0))
        print(s.getsockname()[1])
        s.close()
    elif cmd == "props-get":
        v = props_read(args[0]).get(args[1])
        if v is None:
            return 1
        print(v)
    elif cmd == "props-set":
        props_set(args[0], args[1:])
    elif cmd == "lock-meta":
        for k, v in lock_meta(args[0]).items():
            print(f"{k}={v}")
    elif cmd == "players":
        online, mx, names = players(args[0] if args else sys.stdin.read())
        print(online, "" if mx is None else mx, ",".join(names))
    elif cmd == "spark":
        tps, mspt = spark(args[0] if args else sys.stdin.read())
        print("null" if tps is None else tps, "null" if mspt is None else mspt)
    elif cmd == "manifest-write":
        manifest_write(args[0], args[1:])
    elif cmd in ("manifest-set", "json-set"):
        manifest_set(args[0], args[1:])
    elif cmd == "last-backup-write":
        d: dict = {}  # type: ignore[type-arg]
        for p in args[1:]:
            k, v = p.split("=", 1)
            d[k] = coerce(v)
        write_json(args[0], d)
    elif cmd == "gfs-prune":
        dry = "--dry-run" in args
        a = [x for x in args if x != "--dry-run"]
        for f in gfs_prune(a[0], int(a[1]), int(a[2]), int(a[3]), dry):
            print(f)
    elif cmd == "backup-list":
        entries = backup_entries(args[0])
        if "--json" in args:
            print(json.dumps([e["manifest"] or {"file": e["file"]} for e in entries], indent=1))
        else:
            for e in entries:
                m = e["manifest"]
                size = m.get("size") or os.path.getsize(e["path"])
                print(f"{e['file']:<44} {e['time']:%Y-%m-%d %H:%M}  "
                      f"{m.get('trigger', '?'):<11} mc {m.get('mc') or '?':<8} {human(size):>7}"
                      f"{'' if m.get('verified') else '  (unverified)'}")
    elif cmd == "json-get":
        cur = read_json(args[0])
        for p in args[1].split("."):
            cur = cur.get(p) if isinstance(cur, dict) else None
        if cur is None:
            return 1
        print(json.dumps(cur) if isinstance(cur, (dict, list, bool)) else cur)
    elif cmd == "now":
        print(iso(dt.datetime.now(UTC)))
    elif cmd == "status-json":
        print(json.dumps(status_json()))
    elif cmd == "crash-summary":
        print(crash_summary(args[0]))
    elif cmd == "notify":
        notify(args[0])
    else:
        die(f"unknown command {cmd!r}", 3)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
