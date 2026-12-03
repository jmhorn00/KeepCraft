#!/usr/bin/env bats
# rcon.py, kc.py helpers, logrotate, installers (dry run), notify.
load helpers

setup() { kc_setup; }
teardown() { kc_teardown; }

@test "rcon.py talks to a live server and reports bad auth with exit 3" {
  KC_DETACH=nohup "$OPS/start.sh"
  run python3 "$OPS/rcon.py" --port "$RCON_PORT" --password testpw list
  [ "$status" -eq 0 ]
  [[ "$output" == "There are 0 of a max of 20 players online:"* ]]
  run python3 "$OPS/rcon.py" --port "$RCON_PORT" --password wrong list
  [ "$status" -eq 3 ]
  run python3 "$OPS/rcon.py" --port "$RCON_PORT" --properties "$SERVER_DIR/server.properties" save-all flush
  [[ "$output" == *"Saved the game"* ]]
}

@test "rcon.py exits 2 when nothing listens" {
  run python3 "$OPS/rcon.py" --port "$(free_port)" --password x list
  [ "$status" -eq 2 ]
}

@test "kc.py: durations, versions, java requirements" {
  [ "$(python3 "$OPS/kc.py" duration 3h)" = 10800 ]
  [ "$(python3 "$OPS/kc.py" duration 90)" = 90 ]
  [ "$(python3 "$OPS/kc.py" version-cmp 1.21.4 26.1)" = -1 ]
  [ "$(python3 "$OPS/kc.py" version-cmp 26.1.1 26.1)" = 1 ]
  [ "$(python3 "$OPS/kc.py" version-cmp 1.21 1.21.0)" = 0 ]
  [ "$(python3 "$OPS/kc.py" java-required 1.21.4)" = 21 ]
  [ "$(python3 "$OPS/kc.py" java-required 1.20.4)" = 17 ]
  [ "$(python3 "$OPS/kc.py" java-required 1.16.5)" = 8 ]
  [ "$(python3 "$OPS/kc.py" java-major "$REPO_ROOT/tests/fixtures/fake-java")" = 21 ]
  FAKE_JAVA_VERSION=1.8.0_392 run python3 "$OPS/kc.py" java-major "$REPO_ROOT/tests/fixtures/fake-java"
  [ "$output" = 8 ]
}

@test "kc.py: players and spark parsing" {
  run python3 "$OPS/kc.py" players "There are 2 of a max of 20 players online: a, b"
  [ "$output" = "2 20 a,b" ]
  run python3 "$OPS/kc.py" players "There are 0 of a max of 10 players online:"
  [ "$output" = "0 10 " ]
}

@test "kc.py: lock-meta reads keepcraft.lock" {
  cat >"$T/keepcraft.lock" <<'L'
[meta]
minecraft = "1.21.4"
java = 21
[loader]
name = "fabric"
version = "0.16.9"
L
  run python3 "$OPS/kc.py" lock-meta "$T/keepcraft.lock"
  [[ "$output" == *"mc=1.21.4"* ]]
  [[ "$output" == *"loader=fabric 0.16.9"* ]]
  [[ "$output" == *"lock_hash=sha256:"* ]]
}

@test "logrotate archives old logs and keeps CRASH_KEEP crash reports" {
  mkdir -p "$SERVER_DIR/logs" "$SERVER_DIR/crash-reports"
  for i in 1 2 3; do
    echo "log $i" | gzip >"$SERVER_DIR/logs/2026-01-0$i-1.log.gz"
    touch -d "2026-01-0$i" "$SERVER_DIR/logs/2026-01-0$i-1.log.gz"
  done
  echo recent | gzip >"$SERVER_DIR/logs/recent.log.gz"
  for i in $(seq 1 25); do echo "c$i" >"$SERVER_DIR/crash-reports/crash-$i.txt"; done
  echo "CRASH_KEEP=20" >>"$OPS_ENV"
  run "$OPS/logrotate.sh" --json
  [ "$status" -eq 0 ]
  [ -f "$SERVER_DIR/logs/archive/2026-01.tar.gz" ]
  [ "$(tar -tzf "$SERVER_DIR/logs/archive/2026-01.tar.gz" | grep -c log.gz)" -eq 3 ]
  [ -f "$SERVER_DIR/logs/recent.log.gz" ]
  [ "$(ls "$SERVER_DIR/crash-reports" | wc -l)" -eq 20 ]
}

@test "install-cron --dry-run writes one fenced block" {
  command -v crontab >/dev/null || skip "no crontab"
  run "$OPS/install-cron.sh" --name test-01 --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"# >>> keepcraft test-01 >>>"* ]]
  [[ "$output" == *"start.sh --tmux --if-down"* ]]
  [[ "$output" == *"0 */6 * * *"*"backup.sh --trigger scheduled"* ]]
  [[ "$output" == *"59 3 * * *"*"restart.sh"* ]]
}

@test "install-systemd --dry-run plans units, drop-ins and sudoers" {
  run "$OPS/install-systemd.sh" --name test-01 --user kc-test --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"keepcraft@test-01.service.d/keepcraft.conf"* ]]
  [[ "$output" == *"User=kc-test"* ]]
  [[ "$output" == *"OnCalendar=*-*-* 00/6:00:00"* ]]
  [[ "$output" == *"OnCalendar=*-*-* 03:59:58"* ]]
  [[ "$output" == *"NOPASSWD:"*"restart keepcraft@test-01"* ]]
  [[ "$output" == *"enable --now keepcraft@test-01.service"* ]]
}

@test "notify sends a webhook payload at or above NOTIFY_LEVEL" {
  port="$(free_port)"
  python3 - "$port" "$T/hook.json" <<'PY' &
import http.server, sys
class H(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        body = self.rfile.read(int(self.headers["Content-Length"]))
        open(sys.argv[2], "wb").write(body)
        self.send_response(204); self.end_headers()
    def log_message(self, *a): pass
s = http.server.HTTPServer(("127.0.0.1", int(sys.argv[1])), H)
s.handle_request()
PY
  sleep 0.3
  printf 'NOTIFY_TARGETS=webhook\nNOTIFY_LEVEL=warn\nWEBHOOK_URL=http://127.0.0.1:%s/\n' "$port" >>"$OPS_ENV"
  run "$OPS/notify.sh" restart_skipped "info is below warn"
  [ ! -f "$T/hook.json" ]
  run "$OPS/notify.sh" backup_failed "disk on fire"
  [ "$status" -eq 0 ]
  wait_for test -s "$T/hook.json"
  grep -q '"event": "backup_failed"' "$T/hook.json"
  grep -q '"level": "error"' "$T/hook.json"
}
