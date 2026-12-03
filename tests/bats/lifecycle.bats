#!/usr/bin/env bats
# Start, status, stop, watchdog, crash recovery and crash limit against a fake java.
load helpers

setup() { kc_setup; }
teardown() { kc_teardown; }

@test "start (nohup) waits for Done and writes the pid" {
  KC_DETACH=nohup run "$OPS/start.sh"
  [ "$status" -eq 0 ]
  [[ "$output" == *"server is up"* ]]
  kill -0 "$(pid)"
}

@test "start in tmux and status --json follows schema v1" {
  run "$OPS/start.sh" --tmux
  [ "$status" -eq 0 ]
  tmux has-session -t kc-test-01
  fake '{"players":["alice","bob"]}'
  run "$OPS/status.sh" --json
  [ "$status" -eq 0 ]
  echo "$output" | python3 -c '
import json,sys
s=json.load(sys.stdin)
assert s["schema"]==1 and s["state"]=="up", s
assert s["players"]=={"online":2,"max":20,"names":["alice","bob"]}, s
assert s["tps"]==20.0 and s["mspt"]==22.1, s
assert s["mc"]=="1.21.4"
'
}

@test "status reports down with exit 1" {
  run "$OPS/status.sh" --json
  [ "$status" -eq 1 ]
  [[ "$output" == *'"state": "down"'* ]]
}

@test "refuses to start without an accepted EULA (exit 3)" {
  echo "eula=false" >"$SERVER_DIR/eula.txt"
  KC_DETACH=nohup run "$OPS/start.sh"
  [ "$status" -eq 3 ]
  [[ "$output" == *"EULA"* ]]
}

@test "refuses a Java that is too old for the MC version (exit 3)" {
  FAKE_JAVA_VERSION=17.0.2 KC_DETACH=nohup run "$OPS/start.sh"
  [ "$status" -eq 3 ]
  [[ "$output" == *"needs Java 21"* ]]
}

@test "refuses when the game port is taken" {
  python3 -c "import socket,time; s=socket.socket(); s.bind(('0.0.0.0',$GAME_PORT)); s.listen(); time.sleep(5)" &
  sleep 0.3
  KC_DETACH=nohup run "$OPS/start.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"already in use"* ]]
}

@test "stop saves, stops and writes clean-stop; watchdog leaves it down" {
  KC_DETACH=nohup "$OPS/start.sh"
  run "$OPS/stop.sh"
  [ "$status" -eq 0 ]
  [ -f "$SERVER_DIR/.keepcraft/clean-stop" ]
  grep -qx "save-all flush" "$SERVER_DIR/fake-commands.log"
  grep -qx "stop" "$SERVER_DIR/fake-commands.log"
  run "$OPS/start.sh" --tmux --if-down
  [ "$status" -eq 0 ]
  ! tmux has-session -t kc-test-01 2>/dev/null
  [ ! -f "$SERVER_DIR/.keepcraft/server.pid" ]
}

@test "stop --warn counts down in chat" {
  KC_DETACH=nohup "$OPS/start.sh"
  run "$OPS/stop.sh" --warn
  [ "$status" -eq 0 ]
  grep -q "say Server stopping in 2 s" "$SERVER_DIR/fake-commands.log"
  grep -q "say Server stopping in 1 s" "$SERVER_DIR/fake-commands.log"
}

@test "stop force-kills a server that ignores stop" {
  fake '{"hang":true}'
  KC_DETACH=nohup "$OPS/start.sh"
  p="$(pid)"
  # RCON hangs; with no RCON the stdin fallback is used, which the fake ignores while hanging
  sed -i 's/^STOP_TIMEOUT=.*/STOP_TIMEOUT=1/' "$OPS_ENV"
  kill -STOP "$p"
  run "$OPS/stop.sh"
  kill -CONT "$p" 2>/dev/null || true
  [ "$status" -eq 1 ]
  ! kill -0 "$p" 2>/dev/null
}

@test "watchdog starts a server that should be up" {
  run "$OPS/start.sh" --tmux --if-down
  [ "$status" -eq 0 ]
  kill -0 "$(pid)"
}

@test "crash -> supervisor restarts it with a crash notice" {
  KC_DETACH=nohup "$OPS/start.sh"
  first="$(pid)"
  fake '{"crash_after":0,"once":true}'
  wait_for bash -c "p=\$(cat $SERVER_DIR/.keepcraft/server.pid 2>/dev/null) && [ \"\$p\" != $first ] && [ -f $SERVER_DIR/.keepcraft/ready ]"
  grep -q "notify crash: server crashed, restarting: exit code 1: Exception in server tick loop" "$SERVER_DIR/.keepcraft/ops.log"
  [ "$(wc -l <"$SERVER_DIR/.keepcraft/crashes.log")" -eq 1 ]
}

@test "crash limit -> gives up, stays down, watchdog does not start it" {
  fake '{"crash_after":0.3}'
  KC_DETACH=nohup run "$OPS/start.sh"
  wait_for test -f "$SERVER_DIR/.keepcraft/crash-limit"
  wait_for grep -q "notify crash_limit" "$SERVER_DIR/.keepcraft/ops.log"
  wait_for bash -c "! flock -n $SERVER_DIR/.keepcraft/supervisor.lock true 2>/dev/null; [ \$? -ne 0 ]"
  rm -f "$SERVER_DIR/fake.json"
  run "$OPS/start.sh" --tmux --if-down
  [ "$status" -eq 0 ]
  [ ! -f "$SERVER_DIR/.keepcraft/server.pid" ]
  run "$OPS/status.sh" --json
  [[ "$output" == *'"state": "crash_limit"'* ]]
}

@test "foreground mode exits 0 after a clean stop" {
  "$OPS/start.sh" --foreground >/dev/null 2>&1 &
  fg=$!
  wait_for test -f "$SERVER_DIR/.keepcraft/ready"
  "$OPS/stop.sh"
  rc=0; wait "$fg" || rc=$?
  [ "$rc" -eq 0 ]
}

@test "foreground mode exits 1 on a crash (systemd restarts it)" {
  fake '{"crash_after":0.3}'
  run "$OPS/start.sh" --foreground
  [ "$status" -eq 1 ]
}
