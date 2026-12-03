#!/usr/bin/env bash
# Hung-server check (systemd timer or the cron watchdog, every minute).
#
# RCON "list" must answer within HEALTH_RCON_TIMEOUT. After HEALTH_FAILS failures in a row:
# thread dump (jcmd) -> notify hung_server -> force restart.
# Skipped during startup (before "Done (") and while a backup holds the lock.
# Also drives pending/idle-early restarts (restart.sh --tick).
# Exit: 0 healthy or skipped, 1 hung (restart attempted).
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

kc_common_args "$@"
kc_load_config
FAILS_FILE="$STATE_DIR/health-fails"

pid="$(kc_pid)" || exit 0
[[ -f "$READY_FLAG" ]] || exit 0
kc_lock_held backup && exit 0
kc_lock_held restart && exit 0
kc_rcon_ok || exit 0  # without RCON there is nothing to probe

if kc_rcon --timeout "$HEALTH_RCON_TIMEOUT" list >/dev/null 2>&1; then
  rm -f "$FAILS_FILE"
  "$KC_LINUX_DIR/restart.sh" --tick || true
  exit 0
fi

fails=$(($(cat "$FAILS_FILE" 2>/dev/null || echo 0) + 1))
echo "$fails" >"$FAILS_FILE"
kc_warn "RCON health probe failed ($fails/$HEALTH_FAILS)"
((fails >= HEALTH_FAILS)) || exit 0

rm -f "$FAILS_FILE"
dump=""
if command -v jcmd >/dev/null; then
  dump="$STATE_DIR/hang-$(date +%Y%m%d-%H%M%S).txt"
  timeout 30 jcmd "$pid" Thread.print >"$dump" 2>&1 || true
fi
kc_notify hung_server "no RCON answer for $fails checks; force restarting${dump:+ (thread dump: $dump)}"

# force restart: short stop timeout, kill, start
case "$(kc_mode)" in
  systemd)
    touch "$RESTART_REQUESTED"
    kill -KILL "$pid" 2>/dev/null || true  # foreground exits 1, systemd restarts it
    ;;
  *)
    touch "$RESTART_REQUESTED"
    "$KC_LINUX_DIR/stop.sh" --for-restart --timeout 10 >/dev/null 2>&1 || true
    if ! kc_lock_held supervisor; then "$KC_LINUX_DIR/start.sh" || true; fi
    ;;
esac
exit 1
