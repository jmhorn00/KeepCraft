#!/usr/bin/env bash
# Restart the server, honoring RESTART_POLICY.
#
#   restart.sh                 scheduled restart (timer/cron); applies the policy
#   restart.sh --now           restart now regardless of players (still counts down)
#   restart.sh --policy P      override: always | empty-only | empty-or-max
#   restart.sh --tick          called every minute by the watchdog/health check: finishes a
#                              pending restart once empty or past its deadline, and does
#                              idle-early restarts (RESTART_IDLE_EARLY=true)
#   restart.sh --systemd       accepted for compatibility (mode is read from .keepcraft/mode)
#
# Every restart: countdown at each RESTART_WARN mark -> pre-restart backup ->
# restart-requested -> stop -> supervisor starts it -> wait for "Done (".
# Exit: 0 restarted, 1 failed, 4 skipped (players online / nothing to do).
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

NOW=0 TICK=0 POLICY="" REASON="Scheduled restart"
kc_common_args "$@"
set -- "${KC_ARGS[@]+"${KC_ARGS[@]}"}"
while (($#)); do
  case "$1" in
    --now) NOW=1 ;;
    --tick) TICK=1 ;;
    --policy)
      POLICY="$2"
      shift
      ;;
    --reason)
      REASON="$2"
      shift
      ;;
    --systemd) ;;
    -h | --help)
      sed -n '2,16p' "$0" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    *)
      echo "unknown option: $1" >&2
      exit 3
      ;;
  esac
  shift
done
kc_load_config
POLICY="${POLICY:-$RESTART_POLICY}"
case "$POLICY" in always | empty-only | empty-or-max) ;; *) kc_die "$E_CONFIG" "bad RESTART_POLICY: $POLICY" ;; esac
IDLE_DONE="$STATE_DIR/idle-restart-done"
EMPTY_SINCE="$STATE_DIR/empty-since"

players_now() { kc_player_count 10 2>/dev/null || echo -1; }

# Write restart-pending so the policy survives this script being killed.
set_pending() { # deadline_epoch
  kc_py json-set "$RESTART_PENDING" "deadline=$(date -u -d "@$1" '+%Y-%m-%dT%H:%M:%SZ')" \
    "reason=$REASON" "deadline_epoch=$1"
}

do_restart() {
  kc_lock restart 0 || kc_die "$E_SKIPPED" "another restart is in progress"
  local n old_pid=""
  n="$(players_now)"
  if ((n > 0)); then
    local first
    first="$(cut -d, -f1 <<<"$RESTART_WARN")"
    kc_countdown "$first" "$REASON"
  fi
  "$KC_LINUX_DIR/backup.sh" --trigger pre-restart >/dev/null || kc_warn "pre-restart backup failed; restarting anyway"

  old_pid="$(kc_pid || true)"
  kc_say "Restarting now."
  touch "$RESTART_REQUESTED"
  case "$(kc_mode)" in
    systemd)
      if ((EUID == 0)); then systemctl restart "keepcraft@$SERVER_NAME"; else sudo -n systemctl restart "keepcraft@$SERVER_NAME"; fi
      ;;
    *)
      "$KC_LINUX_DIR/stop.sh" --for-restart || true
      if ! kc_lock_held supervisor; then
        rm -f "$RESTART_REQUESTED"
        "$KC_LINUX_DIR/start.sh" || true
      fi
      ;;
  esac

  # wait for a new process, then for it to be ready
  local i pid=""
  for ((i = 0; i < 120; i++)); do
    pid="$(kc_pid || true)"
    [[ -n "$pid" && "$pid" != "$old_pid" ]] && break
    sleep 0.5
  done
  rm -f "$RESTART_PENDING" "$EMPTY_SINCE"
  if [[ -n "$pid" && "$pid" != "$old_pid" ]] && kc_wait_ready "$DONE_TIMEOUT" "$pid"; then
    kc_info "restart complete (pid $pid)"
    ((KC_JSON)) && echo '{"result":"restarted"}'
    exit 0
  fi
  kc_notify crash "restart failed: server did not report 'Done (' within ${DONE_TIMEOUT}s"
  exit "$E_FAILED"
}

tick() {
  kc_running || exit 0
  kc_lock_held restart && exit 0
  local n now
  n="$(players_now)"
  now="$(date +%s)"
  ((n >= 0)) || exit 0

  # finish a pending restart left behind by a killed restart.sh
  if [[ -f "$RESTART_PENDING" ]]; then
    local deadline
    deadline="$(kc_py json-get "$RESTART_PENDING" deadline_epoch 2>/dev/null || echo 0)"
    REASON="$(kc_py json-get "$RESTART_PENDING" reason 2>/dev/null || echo "$REASON")"
    if ! pgrep -f "$KC_LINUX_DIR/restart.sh( |$)" | grep -vq "^$$\$"; then
      if ((n == 0 || now >= deadline)); then do_restart; fi
    fi
    exit 0
  fi

  # idle-early
  [[ "$RESTART_IDLE_EARLY" == true && -n "$RESTART_AT" ]] || exit 0
  if ((n > 0)); then
    rm -f "$EMPTY_SINCE"
    exit 0
  fi
  [[ -f "$EMPTY_SINCE" ]] || echo "$now" >"$EMPTY_SINCE"
  local until since
  until="$(kc_py until "$RESTART_AT")"
  since="$(<"$EMPTY_SINCE")"
  if ((until <= 6 * 3600 && now - since >= IDLE_MINUTES * 60)); then
    if [[ -f "$IDLE_DONE" ]] && ((now - $(<"$IDLE_DONE") < 6 * 3600)); then exit 0; fi
    echo "$now" >"$IDLE_DONE"
    REASON="Early restart (server idle)"
    do_restart
  fi
  exit 0
}

scheduled() {
  if ! kc_running; then
    kc_info "server is not running; nothing to restart"
    exit "$E_SKIPPED"
  fi
  if [[ -f "$IDLE_DONE" ]] && (($(date +%s) - $(<"$IDLE_DONE") < 6 * 3600)); then
    kc_info "already restarted early while idle; skipping scheduled restart"
    rm -f "$IDLE_DONE"
    exit "$E_SKIPPED"
  fi
  local n
  n="$(players_now)"
  case "$POLICY" in
    always) do_restart ;;
    empty-only)
      if ((n > 0)); then
        kc_notify restart_skipped "$n player(s) online; RESTART_POLICY=empty-only"
        exit "$E_SKIPPED"
      fi
      do_restart
      ;;
    empty-or-max)
      ((n > 0)) || do_restart
      local deadline
      deadline=$(($(date +%s) + $(kc_duration "$RESTART_MAX_DELAY")))
      set_pending "$deadline"
      kc_say "Restarting when empty, or at $(date -d "@$deadline" '+%H:%M')."
      kc_info "$n player(s) online; waiting until empty or $(date -d "@$deadline" '+%H:%M')"
      while (($(date +%s) < deadline)); do
        sleep "$RESTART_POLL"
        kc_running || {
          rm -f "$RESTART_PENDING"
          exit "$E_SKIPPED"
        }
        n="$(players_now)"
        ((n == 0)) && break
      done
      do_restart
      ;;
  esac
}

if ((TICK)); then tick; fi
if ((NOW)); then
  REASON="${REASON/Scheduled restart/Restart}"
  do_restart
fi
scheduled
