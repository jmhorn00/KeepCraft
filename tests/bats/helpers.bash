# Shared setup for the ops bats suites: a throwaway server dir + fake java.
REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
OPS="$REPO_ROOT/ops/linux"

free_port() { python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])'; }

kc_setup() {
  export KC_OFFLINE=1
  T="$(mktemp -d "${BATS_TMPDIR:-/tmp}/kc.XXXXXX")"
  export T SERVER_DIR="$T/server" BACKUP_DIR="$T/backups"
  mkdir -p "$SERVER_DIR" "$BACKUP_DIR" "$T/ops"
  GAME_PORT="$(free_port)"
  RCON_PORT="$(free_port)"
  cat >"$SERVER_DIR/server.properties" <<P
server-port=$GAME_PORT
enable-rcon=true
rcon.port=$RCON_PORT
rcon.password=testpw
P
  echo "eula=true" >"$SERVER_DIR/eula.txt"
  : >"$SERVER_DIR/server.jar"
  cat >"$T/ops/ops.env" <<E
SERVER_NAME=test-01
SERVER_DIR=$SERVER_DIR
SERVER_JAR=server.jar
JAVA=$REPO_ROOT/tests/fixtures/fake-java
MIN_RAM=64M
MAX_RAM=128M
JVM_FLAGS=none
MC_VERSION=1.21.4
RCON_PORT=$RCON_PORT
WORLD_DIRS=world
STOP_TIMEOUT=10
DONE_TIMEOUT=15
CRASH_MAX=2
CRASH_WINDOW=600
RESTART_AT=04:00
RESTART_WARN=2,1
RESTART_POLICY=empty-or-max
RESTART_MAX_DELAY=1h
RESTART_POLL=1
HEALTH_RCON_TIMEOUT=1
HEALTH_FAILS=2
BACKUP_DIR=$BACKUP_DIR
KEEP_HOURLY=24
KEEP_DAILY=7
KEEP_WEEKLY=4
NOTIFY_TARGETS=
NOTIFY_LEVEL=info
E
  export OPS_ENV="$T/ops/ops.env"
  export KC_BACKOFF_OVERRIDE=0
}

kc_teardown() {
  if [[ -f "$SERVER_DIR/.keepcraft/server.pid" ]]; then
    touch "$SERVER_DIR/.keepcraft/clean-stop"
    kill -KILL "$(cat "$SERVER_DIR/.keepcraft/server.pid")" 2>/dev/null || true
  fi
  pkill -f "$OPS/start.sh --supervise" 2>/dev/null || true
  tmux kill-session -t kc-test-01 2>/dev/null || true
  sleep 0.2
  rm -rf "$T"
}

fake() { echo "$1" >"$SERVER_DIR/fake.json"; }
pid() { cat "$SERVER_DIR/.keepcraft/server.pid" 2>/dev/null; }

# wait_for CMD... : retry up to ~10s
wait_for() {
  local i
  for ((i = 0; i < 50; i++)); do
    if "$@"; then return 0; fi
    sleep 0.2
  done
  return 1
}
