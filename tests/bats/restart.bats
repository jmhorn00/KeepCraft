#!/usr/bin/env bats
# Restart policies, pending restarts, hung-server health check.
load helpers

setup() { kc_setup; KC_DETACH=nohup "$OPS/start.sh" >/dev/null 2>&1; }
teardown() { kc_teardown; }

@test "restart --now: countdown, pre-restart backup, new process" {
  first="$(pid)"
  fake '{"players":["alice"]}'
  run "$OPS/restart.sh" --now
  [ "$status" -eq 0 ]
  [ "$(pid)" != "$first" ]
  grep -q "say Restart in 2 s" "$SERVER_DIR/fake-commands.log"
  ls "$BACKUP_DIR"/*.json | xargs grep -l '"pre-restart"' >/dev/null
}

@test "empty server: scheduled restart happens without a countdown" {
  first="$(pid)"
  run "$OPS/restart.sh"
  [ "$status" -eq 0 ]
  [ "$(pid)" != "$first" ]
  ! grep -q "say Scheduled restart in" "$SERVER_DIR/fake-commands.log"
}

@test "empty-only with players online skips and notifies" {
  fake '{"players":["alice"]}'
  first="$(pid)"
  run "$OPS/restart.sh" --policy empty-only
  [ "$status" -eq 4 ]
  [ "$(pid)" = "$first" ]
  grep -q "notify restart_skipped" "$SERVER_DIR/.keepcraft/ops.log"
}

@test "empty-or-max waits for players to leave, with one message" {
  fake '{"players":["alice"]}'
  first="$(pid)"
  "$OPS/restart.sh" >/dev/null 2>&1 &
  r=$!
  wait_for test -f "$SERVER_DIR/.keepcraft/restart-pending"
  wait_for grep -q "say Restarting when empty, or at" "$SERVER_DIR/fake-commands.log"
  fake '{"players":[]}'
  rc=0; wait "$r" || rc=$?
  [ "$rc" -eq 0 ]
  [ "$(pid)" != "$first" ]
  [ ! -f "$SERVER_DIR/.keepcraft/restart-pending" ]
  [ "$(grep -c 'Restarting when empty' "$SERVER_DIR/fake-commands.log")" -eq 1 ]
}

@test "empty-or-max restarts at the deadline even with players" {
  sed -i 's/^RESTART_MAX_DELAY=.*/RESTART_MAX_DELAY=2s/' "$OPS_ENV"
  fake '{"players":["alice"]}'
  first="$(pid)"
  run "$OPS/restart.sh"
  [ "$status" -eq 0 ]
  [ "$(pid)" != "$first" ]
  grep -q "say Scheduled restart in 2 s" "$SERVER_DIR/fake-commands.log"
}

@test "--tick finishes a pending restart left by a killed restart.sh" {
  python3 "$OPS/kc.py" json-set "$SERVER_DIR/.keepcraft/restart-pending" \
    "deadline_epoch=$(($(date +%s) - 1))" "reason=Scheduled restart" "deadline=2026-01-01T00:00:00Z"
  first="$(pid)"
  run "$OPS/restart.sh" --tick
  [ "$status" -eq 0 ]
  [ "$(pid)" != "$first" ]
}

@test "idle-early restart when empty and RESTART_AT is near" {
  at="$(date -d '+2 hours' +%H:%M)"
  sed -i "s/^RESTART_AT=.*/RESTART_AT=$at/" "$OPS_ENV"
  printf 'RESTART_IDLE_EARLY=true\nIDLE_MINUTES=0\n' >>"$OPS_ENV"
  first="$(pid)"
  run "$OPS/restart.sh" --tick
  [ "$status" -eq 0 ]
  [ "$(pid)" != "$first" ]
  [ -f "$SERVER_DIR/.keepcraft/idle-restart-done" ]
  run "$OPS/restart.sh"
  [ "$status" -eq 4 ]
  [[ "$output" == *"already restarted early"* ]]
}

@test "health: hung server is force-restarted after HEALTH_FAILS" {
  first="$(pid)"
  fake '{"hang":true}'
  run "$OPS/health.sh"
  [ "$status" -eq 0 ]
  [ "$(cat "$SERVER_DIR/.keepcraft/health-fails")" = 1 ]
  sed -i 's/^STOP_TIMEOUT=.*/STOP_TIMEOUT=1/' "$OPS_ENV"
  run "$OPS/health.sh"
  [ "$status" -eq 1 ]
  grep -q "notify hung_server" "$SERVER_DIR/.keepcraft/ops.log"
  rm -f "$SERVER_DIR/fake.json"
  wait_for bash -c "p=\$(cat $SERVER_DIR/.keepcraft/server.pid 2>/dev/null) && [ \"\$p\" != $first ] && [ -f $SERVER_DIR/.keepcraft/ready ]"
}

@test "health is skipped while a backup holds the lock" {
  fake '{"hang":true}'
  flock "$SERVER_DIR/.keepcraft/backup.lock" sleep 3 &
  sleep 0.3
  run "$OPS/health.sh"
  [ "$status" -eq 0 ]
  [ ! -f "$SERVER_DIR/.keepcraft/health-fails" ]
}
