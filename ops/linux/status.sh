#!/usr/bin/env bash
# Report server status: up/down, PID, uptime, players, TPS/MSPT (spark), last backup,
# last restore test, disk free, crash count and pending restart.
#
#   status.sh [--json]     (--json follows the status v1 schema)
# Exit: 0 up, 1 down, 2 up but RCON unreachable.
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

kc_common_args "$@"
kc_load_config

export KC_STATE=down KC_PID="" KC_UPTIME="" KC_PLAYERS_ONLINE="" KC_PLAYERS_MAX="" KC_PLAYER_NAMES=""
export KC_TPS="" KC_MSPT="" KC_MC KC_RELEASE="" KC_CRASHES KC_DISK_FREE
export KC_LAST_BACKUP_FILE="$LAST_BACKUP" KC_RESTART_PENDING_FILE="$RESTART_PENDING" BACKUP_DIR SERVER_NAME
KC_MC="$(kc_mc_version || true)"
KC_CRASHES="$(kc_crash_count)"
KC_DISK_FREE="$(kc_disk_free "$SERVER_DIR")"
[[ -L "$SERVER_DIR/current" ]] && KC_RELEASE="$(basename "$(readlink "$SERVER_DIR/current")")"
rc=1
if pid="$(kc_pid)"; then
  KC_PID="$pid"
  KC_UPTIME="$(kc_uptime "$pid")"
  if [[ -f "$READY_FLAG" ]]; then KC_STATE=up; else KC_STATE=starting; fi
  rc=0
  if players="$(kc_players 5)"; then
    read -r KC_PLAYERS_ONLINE KC_PLAYERS_MAX KC_PLAYER_NAMES <<<"$players"
    if sp="$(kc_rcon --timeout 5 spark tps 2>/dev/null)" && [[ "$sp" != *"Unknown"* ]]; then
      read -r KC_TPS KC_MSPT <<<"$(kc_py spark "$sp")"
      [[ "$KC_TPS" == null ]] && KC_TPS=""
      [[ "$KC_MSPT" == null ]] && KC_MSPT=""
    fi
  elif [[ "$KC_STATE" == up ]]; then
    rc=2
  fi
elif [[ -f "$CRASH_LIMIT_FLAG" ]]; then
  KC_STATE=crash_limit
fi

json="$(kc_py status-json)"
if ((KC_JSON)); then
  echo "$json"
else
  "$KC_PY" - "$json" <<'PY'
import json, sys
s = json.loads(sys.argv[1])
def age(a):
    if a is None: return "never"
    for unit, n in (("d", 86400), ("h", 3600), ("m", 60)):
        if a >= n: return f"{a // n}{unit} ago"
    return f"{a}s ago"
p = s["players"]
rows = [
    ("server", s["server"]), ("state", s["state"]),
    ("pid", s["pid"] or "-"), ("uptime", age(s["uptime_s"]).replace(" ago", "") if s["uptime_s"] is not None else "-"),
    ("players", f'{p["online"]}/{p["max"] if p["max"] is not None else "?"} {", ".join(p["names"])}'.rstrip()),
    ("tps / mspt", f'{s["tps"] if s["tps"] is not None else "-"} / {s["mspt"] if s["mspt"] is not None else "-"}'),
    ("minecraft", s["mc"] or "-"), ("release", s["release"] or "-"),
    ("last backup", f'{age(s["last_backup"]["age_s"])}' + ("" if s["last_backup"]["ok"] in (None, True) else " (FAILED)")),
    ("restore test", f'{age(s["last_restore_test"]["age_s"])}' + ("" if s["last_restore_test"]["ok"] in (None, True) else " (FAILED)")),
    ("crashes", f'{s["crashes_in_window"]} in window'),
    ("disk free", f'{(s["disk_free_bytes"] or 0) / 1024**3:.1f}G'),
    ("restart", (s["restart_pending"] or {}).get("deadline", "none pending")),
]
for k, v in rows: print(f"{k:<13} {v}")
PY
fi
exit "$rc"
