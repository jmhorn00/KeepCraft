#!/usr/bin/env bash
# Keepcraft ops library. Sourced by every script in ops/linux.
# Config: ops/ops.env, then ops/ops.secrets.env (overrides). Bash 4+, python3, tar.
# shellcheck disable=SC2034  # many variables are used by the sourcing scripts

set -euo pipefail

# ---------------------------------------------------------------- exit codes
readonly E_OK=0 E_FAILED=1 E_UNREACHABLE=2 E_CONFIG=3 E_SKIPPED=4 E_GAVE_UP=5

KC_LINUX_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
KC_OPS_DIR="$(dirname "$KC_LINUX_DIR")"
KC_PY="${KC_PYTHON:-python3}"
KC_JSON=0
KC_SCRIPT="$(basename "${0:-kc}" .sh)"

kc_py() { "$KC_PY" "$KC_LINUX_DIR/kc.py" "$@"; }

# ---------------------------------------------------------------- config
kc_load_config() {
  local env_file="${OPS_ENV:-$KC_OPS_DIR/ops.env}"
  local secrets="${OPS_SECRETS_ENV:-$(dirname "$env_file")/ops.secrets.env}"
  if [[ ! -f "$env_file" ]]; then
    echo "keepcraft: config not found: $env_file (copy ops/ops.env.example to ops/ops.env)" >&2
    exit "$E_CONFIG"
  fi
  set -a
  # shellcheck disable=SC1090
  source "$env_file"
  # shellcheck disable=SC1090
  [[ -f "$secrets" ]] && source "$secrets"
  set +a

  : "${SERVER_NAME:?SERVER_NAME is required in ops.env}"
  : "${SERVER_DIR:?SERVER_DIR is required in ops.env}"
  SERVER_JAR="${SERVER_JAR:-server.jar}"
  JAVA="${JAVA:-java}"
  MIN_RAM="${MIN_RAM:-2G}" MAX_RAM="${MAX_RAM:-4G}" JVM_FLAGS="${JVM_FLAGS:-aikar}"
  RCON_HOST="${RCON_HOST:-127.0.0.1}" RCON_PORT="${RCON_PORT:-25575}"
  WORLD_DIRS="${WORLD_DIRS:-world}"
  STOP_TIMEOUT="${STOP_TIMEOUT:-90}" DONE_TIMEOUT="${DONE_TIMEOUT:-180}"
  CRASH_MAX="${CRASH_MAX:-5}" CRASH_WINDOW="${CRASH_WINDOW:-600}"
  RESTART_AT="${RESTART_AT-04:00}" RESTART_WARN="${RESTART_WARN:-600,300,60,30,10}"
  RESTART_POLICY="${RESTART_POLICY:-empty-or-max}" RESTART_MAX_DELAY="${RESTART_MAX_DELAY:-3h}"
  RESTART_IDLE_EARLY="${RESTART_IDLE_EARLY:-false}" IDLE_MINUTES="${IDLE_MINUTES:-30}"
  RESTART_POLL="${RESTART_POLL:-300}"
  HEALTH_RCON_TIMEOUT="${HEALTH_RCON_TIMEOUT:-10}" HEALTH_FAILS="${HEALTH_FAILS:-3}"
  BACKUP_DIR="${BACKUP_DIR:-$SERVER_DIR/../backups/$SERVER_NAME}"
  BACKUP_ENGINE="${BACKUP_ENGINE:-tar}" BACKUP_EVERY="${BACKUP_EVERY:-6h}"
  KEEP_HOURLY="${KEEP_HOURLY:-24}" KEEP_DAILY="${KEEP_DAILY:-7}" KEEP_WEEKLY="${KEEP_WEEKLY:-4}"
  OFFSITE_RCLONE="${OFFSITE_RCLONE:-}"
  LOG_KEEP_DAYS="${LOG_KEEP_DAYS:-14}" CRASH_KEEP="${CRASH_KEEP:-20}"
  NOTIFY_TARGETS="${NOTIFY_TARGETS:-}" NOTIFY_LEVEL="${NOTIFY_LEVEL:-warn}"
  SAVE_TIMEOUT="${SAVE_TIMEOUT:-60}"

  STATE_DIR="$SERVER_DIR/.keepcraft"
  PID_FILE="$STATE_DIR/server.pid"
  CLEAN_STOP="$STATE_DIR/clean-stop"
  RESTART_REQUESTED="$STATE_DIR/restart-requested"
  RESTART_PENDING="$STATE_DIR/restart-pending"
  CRASH_LOG="$STATE_DIR/crashes.log"
  CRASH_LIMIT_FLAG="$STATE_DIR/crash-limit"
  READY_FLAG="$STATE_DIR/ready"
  LAST_BACKUP="$STATE_DIR/last-backup.json"
  CONSOLE_LOG="$STATE_DIR/console.log"
  CONSOLE_FIFO="$STATE_DIR/console.in"
  OPS_LOG="$STATE_DIR/ops.log"
  MODE_FILE="$STATE_DIR/mode"
  PROPS="$SERVER_DIR/server.properties"
  TMUX_SESSION="kc-$SERVER_NAME"
  mkdir -p "$STATE_DIR"
}

# Parse the flags every script shares; leaves the rest in KC_ARGS.
kc_common_args() {
  KC_ARGS=()
  while (($#)); do
    case "$1" in
      --json) KC_JSON=1 ;;
      *) KC_ARGS+=("$1") ;;
    esac
    shift
  done
}

# ---------------------------------------------------------------- logging
kc_log() { # level message...
  local level="$1"
  shift
  local line
  line="$(date '+%Y-%m-%d %H:%M:%S') [$KC_SCRIPT] $level: $*"
  if ((KC_JSON)); then echo "$line" >&2; else echo "$line" >&2; fi
  [[ -n "${STATE_DIR:-}" && -d "${STATE_DIR:-}" ]] && echo "$line" >>"$OPS_LOG" 2>/dev/null || true
}
kc_info() { kc_log INFO "$@"; }
kc_warn() { kc_log WARN "$@"; }
kc_err() { kc_log ERROR "$@"; }
kc_die() { # code message...
  local code="$1"
  shift
  kc_err "$@"
  exit "$code"
}

# ---------------------------------------------------------------- notify
kc_level_num() {
  case "$1" in info) echo 10 ;; warn) echo 20 ;; error) echo 30 ;; *) echo 20 ;; esac
}
kc_event_level() {
  case "$1" in
    crash | disk_low) echo warn ;;
    restart_skipped | deploy_ok) echo info ;;
    *) echo error ;;
  esac
}

kc_notify() { # event message
  local event="$1" msg="$2" level target
  level="$(kc_event_level "$event")"
  kc_log "${level^^}" "notify $event: $msg"
  (($(kc_level_num "$level") >= $(kc_level_num "$NOTIFY_LEVEL"))) || return 0
  IFS=',' read -r -a _targets <<<"$NOTIFY_TARGETS"
  for target in "${_targets[@]}"; do
    target="${target// /}"
    [[ -z "$target" ]] && continue
    if [[ -x "$KC_LINUX_DIR/notify/$target.sh" ]]; then
      KC_EVENT="$event" KC_LEVEL="$level" KC_MESSAGE="$msg" \
        "$KC_LINUX_DIR/notify/$target.sh" || kc_warn "notify target $target failed"
    else
      kc_warn "unknown notify target: $target"
    fi
  done
}

# ---------------------------------------------------------------- process
kc_pid() {
  [[ -f "$PID_FILE" ]] || return 1
  local pid
  pid="$(<"$PID_FILE")"
  [[ "$pid" =~ ^[0-9]+$ ]] || return 1
  kill -0 "$pid" 2>/dev/null || return 1
  echo "$pid"
}
kc_running() { kc_pid >/dev/null; }
kc_uptime() { ps -o etimes= -p "$1" 2>/dev/null | tr -d ' '; }

kc_wait_exit() { # pid timeout_s
  local pid="$1" t="$2" i
  for ((i = 0; i < t * 2; i++)); do
    kill -0 "$pid" 2>/dev/null || return 0
    sleep 0.5
  done
  return 1
}

# ---------------------------------------------------------------- locks
# kc_lock NAME [wait_s] - takes an flock on $STATE_DIR/NAME.lock for the life of the script.
kc_lock() {
  local name="$1" wait="${2:-0}"
  local f="$STATE_DIR/$name.lock"
  exec {KC_LOCK_FD}>"$f"
  if ! flock -w "$wait" "$KC_LOCK_FD"; then
    return 1
  fi
  echo $$ >"$f"
}
kc_lock_held() { # NAME - true if someone else holds it
  local f="$STATE_DIR/$1.lock"
  [[ -f "$f" ]] || return 1
  ! flock -n "$f" true 2>/dev/null
}

# ---------------------------------------------------------------- rcon / console
kc_rcon_password() {
  if [[ -n "${RCON_PASSWORD:-}" ]]; then echo "$RCON_PASSWORD"; else kc_py props-get "$PROPS" rcon.password 2>/dev/null || true; fi
}

kc_rcon() { # [--timeout S] command...
  local timeout=10
  if [[ "${1:-}" == --timeout ]]; then
    timeout="$2"
    shift 2
  fi
  local pw
  pw="$(kc_rcon_password)"
  RCON_PASSWORD="$pw" "$KC_PY" "$KC_LINUX_DIR/rcon.py" --host "$RCON_HOST" \
    --port "$(kc_py props-get "$PROPS" rcon.port 2>/dev/null || echo "$RCON_PORT")" \
    --timeout "$timeout" "$@"
}

kc_rcon_ok() {
  [[ "$(kc_py props-get "$PROPS" enable-rcon 2>/dev/null || echo false)" == true ]] &&
    [[ -n "$(kc_rcon_password)" ]]
}

# Send a console command: RCON first, then the stdin pipe, then tmux.
kc_console() {
  if kc_rcon_ok && kc_rcon "$@" 2>/dev/null; then return 0; fi
  if [[ -p "$CONSOLE_FIFO" ]] && kc_running; then
    # the launcher holds the pipe open, so this write does not block
    timeout 5 bash -c 'printf "%s\n" "$1" >"$2"' _ "$*" "$CONSOLE_FIFO" && return 0
  fi
  if command -v tmux >/dev/null && tmux has-session -t "$TMUX_SESSION" 2>/dev/null; then
    tmux send-keys -t "$TMUX_SESSION" "$*" Enter
    return 0
  fi
  return "$E_UNREACHABLE"
}

kc_say() { kc_console "say $*" >/dev/null 2>&1 || true; }

# Prints "online max names_csv"; returns 2 when unreachable.
kc_players() {
  local out
  out="$(kc_rcon --timeout "${1:-$HEALTH_RCON_TIMEOUT}" list 2>/dev/null)" || return "$E_UNREACHABLE"
  kc_py players "$out"
}
kc_player_count() {
  local p
  p="$(kc_players "$@")" || return $?
  echo "${p%% *}"
}

# Wait until the console log shows the ready line. Returns 1 on timeout or death.
kc_wait_ready() { # timeout_s [pid]
  local t="$1" pid="${2:-}" i
  for ((i = 0; i < t * 2; i++)); do
    if [[ -f "$READY_FLAG" ]]; then return 0; fi
    if grep -q 'Done (' "$CONSOLE_LOG" 2>/dev/null; then
      touch "$READY_FLAG"
      return 0
    fi
    if [[ -n "$pid" ]] && ! kill -0 "$pid" 2>/dev/null; then return 1; fi
    sleep 0.5
  done
  return 1
}

# Chat countdown at each RESTART_WARN mark <= max, then sleep out the last mark.
kc_countdown() { # max_seconds message
  local max="$1" msg="$2" marks=() m prev=""
  IFS=',' read -r -a marks <<<"$RESTART_WARN"
  for m in "${marks[@]}"; do
    ((m <= max)) || continue
    [[ -n "$prev" ]] && sleep $(((prev - m) * ${KC_TIME_SCALE:-1}))
    if ((m >= 60)); then kc_say "$msg in $((m / 60)) min"; else kc_say "$msg in $m s"; fi
    prev="$m"
  done
  [[ -n "$prev" ]] && sleep $((prev * ${KC_TIME_SCALE:-1}))
  return 0
}

# ---------------------------------------------------------------- misc
kc_duration() { kc_py duration "$1"; }
kc_now_iso() { date -u '+%Y-%m-%dT%H:%M:%SZ'; }
kc_disk_free() { df -PB1 "$1" 2>/dev/null | awk 'NR==2 {print $4}'; }
kc_mode() { [[ -f "$MODE_FILE" ]] && cat "$MODE_FILE" || echo manual; }

kc_mc_version() {
  if [[ -n "${MC_VERSION:-}" ]]; then
    echo "$MC_VERSION"
    return
  fi
  local lock
  for lock in "$SERVER_DIR/keepcraft.lock" "$KC_OPS_DIR/../keepcraft.lock"; do
    if [[ -f "$lock" ]]; then
      kc_py lock-meta "$lock" | sed -n 's/^mc=//p'
      return
    fi
  done
}

# Crash bookkeeping: record now, return 0 if still under the limit, 1 if over.
kc_record_crash() {
  local now cutoff n
  now="$(date +%s)"
  cutoff=$((now - CRASH_WINDOW))
  echo "$now" >>"$CRASH_LOG"
  n="$(awk -v c="$cutoff" '$1 >= c' "$CRASH_LOG" | wc -l)"
  ((n <= CRASH_MAX))
}
kc_crash_count() {
  local cutoff
  cutoff=$(($(date +%s) - CRASH_WINDOW))
  [[ -f "$CRASH_LOG" ]] || {
    echo 0
    return
  }
  awk -v c="$cutoff" '$1 >= c' "$CRASH_LOG" | wc -l
}

# Start/stop through whatever supervises this instance.
kc_service_start() {
  case "$(kc_mode)" in
    systemd)
      rm -f "$CLEAN_STOP"
      if ((EUID == 0)); then systemctl start "keepcraft@$SERVER_NAME"; else sudo -n systemctl start "keepcraft@$SERVER_NAME"; fi
      kc_wait_ready "$DONE_TIMEOUT"
      ;;
    *) "$KC_LINUX_DIR/start.sh" ;;
  esac
}
kc_service_stop() { "$KC_LINUX_DIR/stop.sh" "$@"; }

# ---------------------------------------------------------------- install helpers
# Enable RCON in server.properties with a random password when it is off or empty.
# Note: vanilla binds RCON to server-ip (all interfaces when blank); firewall RCON_PORT.
kc_enable_rcon() {
  local changed=0 pw
  [[ -f "$PROPS" ]] || touch "$PROPS"
  if [[ "$(kc_py props-get "$PROPS" enable-rcon 2>/dev/null || true)" != true ]]; then changed=1; fi
  pw="$(kc_py props-get "$PROPS" rcon.password 2>/dev/null || true)"
  if [[ -z "$pw" ]]; then
    pw="$(head -c 24 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | head -c 24)"
    changed=1
  fi
  if ((changed)); then
    kc_py props-set "$PROPS" enable-rcon=true "rcon.port=$RCON_PORT" "rcon.password=$pw" broadcast-rcon-to-ops=false
    kc_info "enabled RCON on port $RCON_PORT with a generated password (in server.properties)"
  fi
}

# RESTART_AT minus the longest warning, as HH:MM:SS. Empty when restarts are off.
kc_restart_fire_time() {
  [[ -n "$RESTART_AT" ]] || return 0
  local first
  first="$(cut -d, -f1 <<<"$RESTART_WARN")"
  date -d "$RESTART_AT today $first seconds ago" '+%H:%M:%S'
}

# BACKUP_EVERY -> "systemd-oncalendar|cron-expression"
kc_backup_schedule() {
  local s
  s="$(kc_duration "$BACKUP_EVERY")"
  if ((s >= 86400)); then
    echo "*-*-* 00:00:00|0 0 * * *"
  elif ((s >= 3600)); then
    echo "*-*-* 00/$((s / 3600)):00:00|0 */$((s / 3600)) * * *"
  else
    echo "*:00/$((s / 60)):00|*/$((s / 60)) * * * *"
  fi
}
