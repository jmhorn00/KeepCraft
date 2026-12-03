#!/usr/bin/env bash
# Start the server.
#
#   start.sh                 start detached (systemd unit, tmux, or nohup) and wait for "Done ("
#   start.sh --foreground    run once in the foreground (systemd ExecStart); exit code = outcome
#   start.sh --supervise     foreground loop: restart on crash with backoff, honor clean-stop
#   start.sh --tmux          run the supervisor in tmux session kc-<name>, wait for ready
#   start.sh --tmux --if-down  watchdog (cron, every minute): start only if it should be up
#
# Exit: 0 up/ok, 1 failed to become ready, 3 config error, 5 crash limit reached.
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

AIKAR_FLAGS=(
  -XX:+UseG1GC -XX:+ParallelRefProcEnabled -XX:MaxGCPauseMillis=200
  -XX:+UnlockExperimentalVMOptions -XX:+DisableExplicitGC -XX:+AlwaysPreTouch
  -XX:G1NewSizePercent=30 -XX:G1MaxNewSizePercent=40 -XX:G1HeapRegionSize=8M
  -XX:G1ReservePercent=20 -XX:G1HeapWastePercent=5 -XX:G1MixedGCCountTarget=4
  -XX:InitiatingHeapOccupancyPercent=15 -XX:G1MixedGCLiveThresholdPercent=90
  -XX:G1RSetUpdatingPauseTimePercent=5 -XX:SurvivorRatio=32 -XX:+PerfDisableSharedMem
  -XX:MaxTenuringThreshold=1 -Dusing.aikars.flags=https://mcflags.emc.gs -Daikars.new.flags=true
)

usage() { sed -n '2,10p' "$0" | sed 's/^# \{0,1\}//'; }

java_cmd() {
  JAVA_CMD=("$JAVA" "-Xms$MIN_RAM" "-Xmx$MAX_RAM")
  case "$JVM_FLAGS" in
    aikar) JAVA_CMD+=("${AIKAR_FLAGS[@]}") ;;
    none | "") ;;
    *)
      local extra
      read -r -a extra <<<"$JVM_FLAGS"
      JAVA_CMD+=("${extra[@]}")
      ;;
  esac
  JAVA_CMD+=(-jar "$SERVER_JAR" nogui)
}

preflight() {
  [[ -d "$SERVER_DIR" ]] || kc_die "$E_CONFIG" "SERVER_DIR does not exist: $SERVER_DIR"
  [[ -f "$SERVER_DIR/$SERVER_JAR" || -f "$SERVER_JAR" ]] ||
    kc_die "$E_CONFIG" "server jar not found: $SERVER_DIR/$SERVER_JAR"
  command -v "$JAVA" >/dev/null || kc_die "$E_CONFIG" "java not found: $JAVA"

  local mc have need
  mc="$(kc_mc_version || true)"
  have="$(kc_py java-major "$JAVA")" || kc_die "$E_CONFIG" "cannot determine java version"
  if [[ -n "$mc" ]]; then
    need="$(kc_py java-required "$mc" "$STATE_DIR/java-required.json")"
    if ((have < need)); then
      kc_die "$E_CONFIG" "Minecraft $mc needs Java $need+, but $JAVA is Java $have. Install Java $need and set JAVA= in ops.env."
    fi
  fi

  if ! grep -qiE '^\s*eula\s*=\s*true' "$SERVER_DIR/eula.txt" 2>/dev/null; then
    kc_die "$E_CONFIG" "EULA not accepted. Read https://aka.ms/MinecraftEULA and set eula=true in $SERVER_DIR/eula.txt"
  fi

  local port
  port="$(kc_py props-get "$PROPS" server-port 2>/dev/null || echo 25565)"
  if ! kc_py port-free "$port"; then
    kc_die "$E_FAILED" "port $port is already in use"
  fi
}

# Launch java once and wait for it. Returns java's exit code.
launch_once() {
  java_cmd
  rm -f "$READY_FLAG" "$CLEAN_STOP"
  : >"$CONSOLE_LOG"
  [[ -p "$CONSOLE_FIFO" ]] || {
    rm -f "$CONSOLE_FIFO"
    mkfifo -m 600 "$CONSOLE_FIFO"
  }
  exec 3<>"$CONSOLE_FIFO"
  KC_LAUNCHED_AT="$(date +%s)"
  kc_info "launching: ${JAVA_CMD[*]}"
  (cd "$SERVER_DIR" && exec "${JAVA_CMD[@]}") <&3 > >(tee -a "$CONSOLE_LOG") 2>&1 &
  KC_CHILD=$!
  echo "$KC_CHILD" >"$PID_FILE"
  (kc_wait_ready "$DONE_TIMEOUT" "$KC_CHILD" && kc_info "ready (pid $KC_CHILD)" ||
    kc_warn "no 'Done (' within ${DONE_TIMEOUT}s") &
  local rc=0
  # wait can return early on a trapped signal; keep waiting while the child lives
  while kill -0 "$KC_CHILD" 2>/dev/null; do
    wait "$KC_CHILD" && rc=0 || rc=$?
  done
  exec 3>&-
  rm -f "$PID_FILE" "$READY_FLAG"
  return "$rc"
}

on_term() {
  kc_info "received stop signal; stopping server"
  touch "$CLEAN_STOP"
  [[ -n "${KC_CHILD:-}" ]] && kill -TERM "$KC_CHILD" 2>/dev/null || true
}

newest_crash_report() {
  local f
  f="$(ls -t "$SERVER_DIR"/crash-reports/*.txt 2>/dev/null | head -n1 || true)"
  [[ -n "$f" && "$(stat -c %Y "$f")" -ge "${KC_LAUNCHED_AT:-0}" ]] && echo "$f"
}

# Classify an exit. 0 = deliberate stop, 10 = restart requested, 1 = crash, 5 = crash limit.
classify_exit() {
  local rc="$1"
  if [[ -f "$RESTART_REQUESTED" ]]; then
    rm -f "$RESTART_REQUESTED"
    kc_info "server exited for restart"
    return 10
  fi
  if [[ -f "$CLEAN_STOP" ]]; then
    kc_info "server stopped cleanly"
    return 0
  fi
  if ((rc == 0)); then
    # someone typed "stop" in the console: treat as deliberate, stay down
    touch "$CLEAN_STOP"
    kc_info "server stopped from the console (exit 0); leaving it down"
    return 0
  fi
  local report summary msg
  report="$(newest_crash_report || true)"
  summary=""
  [[ -n "$report" ]] && summary="$(kc_py crash-summary "$report")"
  msg="exit code $rc${summary:+: $summary}${report:+ ($report)}"
  if ! kc_record_crash; then
    touch "$CRASH_LIMIT_FLAG"
    kc_notify crash_limit "more than $CRASH_MAX crashes in ${CRASH_WINDOW}s; staying down. Last: $msg"
    return 5
  fi
  kc_notify crash "server crashed, restarting: $msg"
  return 1
}

run_foreground() {
  preflight
  rm -f "$CRASH_LIMIT_FLAG"
  trap on_term TERM INT
  local rc=0 c=0
  launch_once || rc=$?
  classify_exit "$rc" || c=$?
  case "$c" in
    0) exit 0 ;;
    10) exit 1 ;;            # let systemd restart it (Restart=on-failure)
    5) exit "$E_GAVE_UP" ;;  # RestartPreventExitStatus=5
    *) exit 1 ;;
  esac
}

run_supervise() {
  kc_lock supervisor 0 || kc_die "$E_SKIPPED" "another supervisor is running"
  preflight
  rm -f "$CRASH_LIMIT_FLAG"
  trap on_term TERM INT
  local backoff=(10 30 60) streak=0
  while :; do
    local rc=0 c=0
    launch_once || rc=$?
    classify_exit "$rc" || c=$?
    case "$c" in
      0) exit 0 ;;
      10) streak=0 ;;
      5) exit "$E_GAVE_UP" ;;
      *)
        local wait="${backoff[$((streak < 2 ? streak : 2))]}"
        streak=$((streak + 1))
        kc_info "restarting in ${wait}s"
        sleep "${KC_BACKOFF_OVERRIDE:-$wait}"
        [[ -f "$CLEAN_STOP" ]] && exit 0
        ;;
    esac
  done
}

wait_ready_or_fail() {
  if kc_wait_ready "$DONE_TIMEOUT"; then
    kc_info "server is up"
    exit 0
  fi
  kc_err "server did not report 'Done (' within ${DONE_TIMEOUT}s; see $CONSOLE_LOG"
  exit "$E_FAILED"
}

start_tmux() {
  command -v tmux >/dev/null || kc_die "$E_CONFIG" "tmux is not installed"
  if tmux has-session -t "$TMUX_SESSION" 2>/dev/null || kc_lock_held supervisor; then
    kc_running && {
      kc_info "already running"
      exit 0
    }
    wait_ready_or_fail
  fi
  preflight
  rm -f "$READY_FLAG"
  : >"$CONSOLE_LOG"
  local cmd
  printf -v cmd 'OPS_ENV=%q %q --supervise' "${OPS_ENV:-$KC_OPS_DIR/ops.env}" "$KC_LINUX_DIR/start.sh"
  tmux new-session -d -s "$TMUX_SESSION" "$cmd"
  kc_info "started in tmux session $TMUX_SESSION (attach: tmux attach -t $TMUX_SESSION)"
  wait_ready_or_fail
}

start_nohup() {
  if kc_lock_held supervisor; then
    kc_info "already running"
    exit 0
  fi
  preflight
  rm -f "$READY_FLAG"
  : >"$CONSOLE_LOG"
  nohup "$KC_LINUX_DIR/start.sh" --supervise >>"$STATE_DIR/supervisor.log" 2>&1 &
  disown
  wait_ready_or_fail
}

watchdog() {
  if kc_running; then
    "$KC_LINUX_DIR/health.sh" || true
    exit 0
  fi
  if [[ -f "$CLEAN_STOP" || -f "$CRASH_LIMIT_FLAG" ]]; then exit 0; fi
  if kc_lock_held supervisor || kc_lock_held restart || kc_lock_held restore; then exit 0; fi
  kc_warn "watchdog: server should be up but is not; starting"
  if [[ "$MODE" == tmux ]]; then start_tmux; else start_nohup; fi
}

main() {
  kc_common_args "$@"
  set -- "${KC_ARGS[@]+"${KC_ARGS[@]}"}"
  MODE=detach
  local if_down=0
  while (($#)); do
    case "$1" in
      --foreground) MODE=foreground ;;
      --supervise) MODE=supervise ;;
      --tmux) MODE=tmux ;;
      --if-down) if_down=1 ;;
      -h | --help)
        usage
        exit 0
        ;;
      *) kc_die "$E_CONFIG" "unknown option: $1" ;;
    esac
    shift
  done
  kc_load_config
  if ((if_down)); then watchdog; fi
  case "$MODE" in
    foreground) run_foreground ;;
    supervise) run_supervise ;;
    tmux) start_tmux ;;
    detach)
      if kc_running; then
        kc_info "already running (pid $(kc_pid))"
        exit 0
      fi
      if [[ "$(kc_mode)" == systemd ]]; then
        kc_service_start && exit 0 || exit "$E_FAILED"
      elif [[ "${KC_DETACH:-}" != nohup ]] && command -v tmux >/dev/null; then
        start_tmux
      else
        start_nohup
      fi
      ;;
  esac
}

main "$@"
