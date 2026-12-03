#!/usr/bin/env bash
# Back up the world(s).
#
#   backup.sh [--trigger scheduled|pre-restart|pre-deploy|manual] [--no-prune] [--json]
#
# lock -> save-off + save-all flush (if up) -> archive to temp -> verify level.dat ->
# move into place + manifest -> GFS prune -> optional rclone offsite -> last-backup.json.
# save-on always runs (trap). Engines: tar (default, zstd or gzip) or restic.
# Exit: 0 ok, 1 failed, 4 skipped (another backup holds the lock).
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TRIGGER=manual PRUNE=1
kc_common_args "$@"
set -- "${KC_ARGS[@]+"${KC_ARGS[@]}"}"
while (($#)); do
  case "$1" in
    --trigger)
      TRIGGER="$2"
      shift
      ;;
    --no-prune) PRUNE=0 ;;
    -h | --help)
      sed -n '2,10p' "$0" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    *)
      echo "unknown option: $1" >&2
      exit 3
      ;;
  esac
  shift
done
case "$TRIGGER" in scheduled | pre-restart | pre-deploy | manual) ;; *)
  echo "bad --trigger: $TRIGGER" >&2
  exit 3
  ;;
esac
kc_load_config
mkdir -p "$BACKUP_DIR"

if ! kc_lock backup 0; then
  kc_info "skipped: another backup is running"
  ((KC_JSON)) && echo '{"result":"skipped"}'
  exit "$E_SKIPPED"
fi

T0="$(date +%s)"
TMP=""
SAVES_OFF=0

saves_on() {
  if ((SAVES_OFF)); then
    kc_console save-on >/dev/null 2>&1 || kc_warn "could not re-enable autosave (save-on)"
    SAVES_OFF=0
  fi
  return 0
}
cleanup() {
  saves_on
  [[ -n "$TMP" && -e "$TMP" ]] && rm -f "$TMP"
  return 0
}
trap cleanup EXIT

fail() {
  kc_err "$*"
  kc_py last-backup-write "$LAST_BACKUP" "at=$(kc_now_iso)" ok=false "trigger=$TRIGGER" || true
  kc_notify backup_failed "$*"
  ((KC_JSON)) && printf '{"result":"failed","error":"%s"}\n' "${*//\"/\'}"
  exit "$E_FAILED"
}

# ---- quiesce
if kc_running; then
  if kc_console save-off >/dev/null 2>&1; then
    SAVES_OFF=1
    out="$(kc_rcon --timeout "$SAVE_TIMEOUT" save-all flush 2>/dev/null || true)"
    if [[ "$out" != *"Saved the game"* ]]; then
      # console fallback (no RCON reply): watch the log for the save line
      [[ -z "$out" ]] && kc_console "save-all flush" >/dev/null 2>&1 || true
      for ((i = 0; i < SAVE_TIMEOUT * 2; i++)); do
        tail -n 50 "$CONSOLE_LOG" 2>/dev/null | grep -q "Saved the game" && break
        sleep 0.5
      done
    fi
  else
    kc_warn "server is up but the console is unreachable; backing up without pausing saves"
  fi
fi

# ---- collect world paths
read -r -a worlds <<<"${WORLD_DIRS//,/ }"
present=()
for w in "${worlds[@]}"; do [[ -e "$SERVER_DIR/$w" ]] && present+=("$w"); done
((${#present[@]})) || fail "no world directories found in $SERVER_DIR (WORLD_DIRS=$WORLD_DIRS)"

meta="$(kc_py lock-meta "$SERVER_DIR/keepcraft.lock" 2>/dev/null || true)"
mc="$(sed -n 's/^mc=//p' <<<"$meta")"
[[ -z "$mc" ]] && mc="$(kc_mc_version || true)"
loader="$(sed -n 's/^loader=//p' <<<"$meta")"
lock_hash="$(sed -n 's/^lock_hash=//p' <<<"$meta")"

stamp="$(date '+%Y-%m-%d_%H%M')"

# ---- restic engine
if [[ "$BACKUP_ENGINE" == restic ]]; then
  command -v restic >/dev/null || fail "BACKUP_ENGINE=restic but restic is not installed"
  : "${RESTIC_REPOSITORY:?RESTIC_REPOSITORY must be set (ops.secrets.env)}"
  out="$(cd "$SERVER_DIR" && restic backup --json --tag "keepcraft,$SERVER_NAME,$TRIGGER" "${present[@]}" 2>&1)" ||
    fail "restic backup failed: $(tail -n 3 <<<"$out")"
  saves_on
  snap="$(grep -o '"snapshot_id":"[^"]*"' <<<"$out" | tail -n1 | cut -d'"' -f4)"
  size="$(grep -o '"total_bytes_processed":[0-9]*' <<<"$out" | tail -n1 | cut -d: -f2)"
  man="$BACKUP_DIR/${SERVER_NAME}_${stamp}.restic.json"
  kc_py manifest-write "$man" "server=$SERVER_NAME" "file=restic:$snap" "created=$(kc_now_iso)" \
    "trigger=$TRIGGER" "mc=$mc" "loader=$loader" "lock_hash=$lock_hash" "size=${size:-0}" \
    "sha256=" "duration_s=$(($(date +%s) - T0))" verified=true engine=restic
  if ((PRUNE)); then
    restic forget --tag "keepcraft,$SERVER_NAME" --keep-hourly "$KEEP_HOURLY" \
      --keep-daily "$KEEP_DAILY" --keep-weekly "$KEEP_WEEKLY" --prune >/dev/null ||
      kc_warn "restic forget/prune failed"
  fi
  kc_py last-backup-write "$LAST_BACKUP" "at=$(kc_now_iso)" ok=true "file=restic:$snap" \
    "size=${size:-0}" "trigger=$TRIGGER"
  kc_info "backup ok: restic snapshot $snap"
  ((KC_JSON)) && cat "$man"
  exit 0
fi

# ---- tar engine
if command -v zstd >/dev/null; then
  ext=tar.zst compress=(--zstd)
else
  ext=tar.gz compress=(-z)
fi
name="${SERVER_NAME}_${stamp}.$ext"
[[ -e "$BACKUP_DIR/$name" ]] && name="${SERVER_NAME}_${stamp}$(date +%S).$ext"
TMP="$BACKUP_DIR/.tmp-$name"

kc_info "archiving ${present[*]} -> $name"
tar -C "$SERVER_DIR" "${compress[@]}" -cf "$TMP" "${present[@]}" 2>"$STATE_DIR/backup-tar.err" ||
  fail "tar failed: $(tail -n 3 "$STATE_DIR/backup-tar.err")"
saves_on # autosave back on as soon as the archive is written

# ---- verify
tar "${compress[@]}" -tf "$TMP" 2>/dev/null | grep -qE '(^|/)level\.dat$' ||
  fail "verification failed: level.dat not found in archive"

size="$(stat -c %s "$TMP")"
sha="$(sha256sum "$TMP" | cut -d' ' -f1)"
mv "$TMP" "$BACKUP_DIR/$name"
TMP=""
kc_py manifest-write "$BACKUP_DIR/$name.json" "server=$SERVER_NAME" "file=$name" \
  "created=$(kc_now_iso)" "trigger=$TRIGGER" "mc=$mc" "loader=$loader" "lock_hash=$lock_hash" \
  "size=$size" "sha256=$sha" "duration_s=$(($(date +%s) - T0))" verified=true engine=tar

# ---- prune
if ((PRUNE)); then
  while read -r gone; do
    [[ -n "$gone" ]] && kc_info "pruned $gone"
  done < <(kc_py gfs-prune "$BACKUP_DIR" "$KEEP_HOURLY" "$KEEP_DAILY" "$KEEP_WEEKLY")
fi

# ---- offsite
if [[ -n "$OFFSITE_RCLONE" ]]; then
  if command -v rclone >/dev/null; then
    rclone copy "$BACKUP_DIR/$name" "$OFFSITE_RCLONE" &&
      rclone copy "$BACKUP_DIR/$name.json" "$OFFSITE_RCLONE" ||
      kc_notify backup_failed "offsite copy to $OFFSITE_RCLONE failed (local backup ok)"
  else
    kc_warn "OFFSITE_RCLONE set but rclone is not installed"
  fi
fi

kc_py last-backup-write "$LAST_BACKUP" "at=$(kc_now_iso)" ok=true "file=$name" "size=$size" "trigger=$TRIGGER"

free="$(kc_disk_free "$BACKUP_DIR")"
if [[ -n "$free" ]] && ((free < 2 * size)); then
  kc_notify disk_low "only $((free / 1024 / 1024))M free in $BACKUP_DIR; last backup was $((size / 1024 / 1024))M"
fi

kc_info "backup ok: $name ($((size / 1024))K in $(($(date +%s) - T0))s)"
((KC_JSON)) && cat "$BACKUP_DIR/$name.json"
exit 0
