# Keepcraft

Keepcraft keeps a Minecraft server updated, backed up and running, with git as the source of
truth and plain scripts underneath.

**Status: Phases 0–3 of the plan: Linux and Windows ops.** Start/stop with crash recovery,
scheduled restarts with player-aware policies, verified backups with GFS retention, restore, a
hung-server health check, log rotation, notifications, and installers for systemd, cron+tmux and
Windows Task Scheduler. Doctor/restore-test/templating (Phase 4) and the update engine (Phase 6+)
come next.

The ops scripts need only **bash 4+, python3 (stdlib) and tar** (zstd optional; tmux for cron mode).
The game-agnostic Python core lives in [keep-core](https://github.com/jmhorn00/keep-core).

## Quickstart (Linux, 2 minutes)

```bash
# 1. your server dir with a server jar and eula.txt (eula=true)
cd /srv/minecraft/craft-01
git clone https://github.com/jmhorn00/keepcraft ops-src && cp -r ops-src/ops .   # or use the template repo

# 2. configure
cp ops/ops.env.example ops/ops.env
$EDITOR ops/ops.env            # SERVER_NAME, SERVER_DIR, SERVER_JAR, RAM, BACKUP_DIR, RESTART_AT...

# 3a. systemd (recommended)
sudo ./ops/linux/install-systemd.sh --name craft-01 --user minecraft
journalctl -u keepcraft@craft-01 -f

# 3b. or cron + tmux (no root)
./ops/linux/install-cron.sh --name craft-01
tmux attach -t kc-craft-01
```

## Quickstart (Windows 10/11, Server 2019+)

PowerShell 5.1 or 7, no extra binaries (uses the built-in `tar.exe`).

```powershell
# in an elevated PowerShell, from your server folder (server jar + eula.txt with eula=true)
Copy-Item ops\ops.env.example ops\ops.env; notepad ops\ops.env
powershell -ExecutionPolicy Bypass -File ops\windows\Install-Tasks.ps1 -Name craft-01
ops\windows\Get-ServerStatus.ps1
```

`Install-Tasks.ps1` creates a local `keepcraft` user, grants it Modify on the server and backup
folders and "Log on as a batch job", and registers `Server` (at startup), `Backup`, `Restart` and
`LogRotate` under `\Keepcraft\craft-01\`. `-WhatIf` shows the plan; `Uninstall-Tasks.ps1 -Name
craft-01 [-RemoveUser]` removes it. The `Server` task runs `Start-Server.ps1`, a PowerShell
supervisor that gives Windows the same crash, restart and health behavior as systemd.

| Windows script | Linux equivalent |
|---|---|
| `Start-Server.ps1` (supervisor) / `-Detach` | `start.sh --supervise` / `start.sh` |
| `Stop-Server.ps1 [-Warn] [-ForRestart]` | `stop.sh` |
| `Restart-Server.ps1 [-Now] [-Policy] [-Tick]` | `restart.sh` |
| `Backup-Server.ps1 -Trigger …` | `backup.sh` |
| `Restore-Server.ps1 -List` / `-Backup latest` | `restore.sh` |
| `Get-ServerStatus.ps1 [-Json]` | `status.sh` |
| `Invoke-LogRotate.ps1` | `logrotate.sh` |
| `Keepcraft.psm1` (`Send-Rcon`, notify targets, …) | `lib.sh`, `rcon.py`, `kc.py` |

Both Linux installers are idempotent, enable RCON with a random password if it is off, and are undone by
`ops/linux/uninstall.sh --name craft-01` (worlds and backups are never touched).

## Commands

| Script | Does |
|---|---|
| `start.sh` | Start detached and wait for `Done (`. `--foreground` (systemd), `--supervise` (crash loop), `--tmux`, `--tmux --if-down` (watchdog) |
| `stop.sh` | `[--warn [S]] [--for-restart] [--timeout S]`: countdown, `save-all flush`, `stop`, then SIGTERM, then SIGKILL |
| `restart.sh` | Policy-aware restart: `always`, `empty-only`, `empty-or-max` (default). `--now`, `--tick` |
| `status.sh` | Up/down, PID, uptime, players, TPS/MSPT (spark), last backup, crashes, disk; `--json` = status v1 |
| `backup.sh` | `--trigger scheduled\|pre-restart\|pre-deploy\|manual`: autosave paused, verified, manifest v1, GFS prune, rclone offsite, restic engine |
| `restore.sh` | `--list`, `latest` or a file; keeps the old world as `world.pre-restore-<ts>`; refuses newer MC versions without `--force` |
| `health.sh` | RCON probe; after `HEALTH_FAILS` failures: thread dump (jcmd), `hung_server` notice, force restart |
| `logrotate.sh` | Archive old logs monthly, keep `CRASH_KEEP` crash reports, rotate ops logs |
| `notify.sh` | `EVENT MESSAGE` to `NOTIFY_TARGETS` (discord, ntfy, slack, email, webhook) |
| `rcon.py` | Dependency-free RCON client |

Every script takes `--json` and uses the same exit codes:
`0` ok, `1` failed, `2` can't reach server/RCON, `3` auth or config error,
`4` skipped (lock held, players online), `5` gave up (crash limit).

State lives in `SERVER_DIR/.keepcraft/`: `server.pid`, `clean-stop`, `restart-requested`,
`restart-pending`, `crashes.log`, `last-backup.json`, `ops.log`.

## How it behaves

- **Crash:** a non-zero exit without `clean-stop` is a crash. It restarts after 10s, then 30s, then 60s.
  More than `CRASH_MAX` crashes in `CRASH_WINDOW` sends `crash_limit` and the server stays down.
- **Deliberate stop:** `stop.sh` (or `stop` typed in the console) keeps it down; the watchdog leaves it alone.
- **Scheduled restart:** with players online under `empty-or-max`, players get one message
  ("Restarting when empty, or at 07:00.") and the restart waits for an empty server or
  `RESTART_MAX_DELAY`. Every restart takes a `pre-restart` backup first.
- **Hung server:** RCON `list` must answer within `HEALTH_RCON_TIMEOUT`; checks pause during startup and backups.

> RCON note: vanilla Minecraft binds RCON to `server-ip` (all interfaces when blank).
> Firewall `RCON_PORT` or set `server-ip` if the box is public.

## Develop

```bash
sudo apt-get install bats shellcheck tmux zstd
shellcheck -x -P SCRIPTDIR -S warning ops/linux/*.sh
bats tests/bats          # runs every script against tests/fixtures/fake-java (real RCON, no Minecraft needed)

# Windows scripts (Pester 5; also runs under pwsh on Linux)
Invoke-Pester tests/pester
```
