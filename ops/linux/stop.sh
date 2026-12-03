#!/usr/bin/env bash
# Stop the server gracefully.
#
#   stop.sh [--warn [SECONDS]] [--no-warn] [--for-restart] [--timeout S] [--json]
#
#   --warn          count down in chat at the RESTART_WARN marks (or from SECONDS)
#   --for-restart   do not write clean-stop: the supervisor brings it back
#
# Order: countdown -> save-all flush -> stop -> wait STOP_TIMEOUT -> SIGTERM -> 15s -> SIGKILL.
# Exit: 0 stopped (or was not running), 1 had to force kill.
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

main() {
  kc_common_args "$@"
  set -- "${KC_ARGS[@]+"${KC_ARGS[@]}"}"
  local warn=0 warn_max="" for_restart=0 timeout=""
  while (($#)); do
    case "$1" in
      --warn)
        warn=1
        if [[ "${2:-}" =~ ^[0-9]+$ ]]; then
          warn_max="$2"
          shift
        fi
        ;;
      --no-warn) warn=0 ;;
      --for-restart) for_restart=1 ;;
      --timeout)
        timeout="$2"
        shift
        ;;
      -h | --help)
        sed -n '2,11p' "$0" | sed 's/^# \{0,1\}//'
        exit 0
        ;;
      *) kc_die "$E_CONFIG" "unknown option: $1" ;;
    esac
    shift
  done
  kc_load_config
  timeout="${timeout:-$STOP_TIMEOUT}"

  local pid
  if ! pid="$(kc_pid)"; then
    ((for_restart)) || touch "$CLEAN_STOP"
    kc_info "not running"
    result stopped 0
  fi

  # mark intent first so the supervisor classifies the exit correctly
  ((for_restart)) || touch "$CLEAN_STOP"

  if ((warn)); then
    local first
    first="$(cut -d, -f1 <<<"$RESTART_WARN")"
    kc_countdown "${warn_max:-$first}" "${KC_STOP_REASON:-Server stopping}"
  fi

  kc_info "saving and stopping (pid $pid)"
  kc_console "save-all flush" >/dev/null 2>&1 || kc_warn "save-all failed (console unreachable)"
  kc_console stop >/dev/null 2>&1 || kc_warn "stop command failed; will signal"

  if kc_wait_exit "$pid" "$timeout"; then
    wait_supervisor
    kc_info "stopped"
    result stopped 0
  fi
  kc_warn "still running after ${timeout}s; sending SIGTERM"
  kill -TERM "$pid" 2>/dev/null || true
  if kc_wait_exit "$pid" 15; then
    wait_supervisor
    result terminated 1
  fi
  kc_warn "still running; sending SIGKILL"
  kill -KILL "$pid" 2>/dev/null || true
  kc_wait_exit "$pid" 5 || true
  rm -f "$PID_FILE" "$READY_FLAG"
  wait_supervisor
  result killed 1
}

# After a clean stop the supervisor exits too; wait so a following start does not race it.
wait_supervisor() {
  ((for_restart)) && return 0
  local i
  for ((i = 0; i < 20; i++)); do
    kc_lock_held supervisor || return 0
    sleep 0.5
  done
}

result() {
  if ((KC_JSON)); then printf '{"server":"%s","result":"%s"}\n' "$SERVER_NAME" "$1"; fi
  exit "$2"
}

main "$@"
