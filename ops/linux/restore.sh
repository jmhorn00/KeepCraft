#!/usr/bin/env bash
# List or restore backups.
#
#   restore.sh --list [--json]
#   restore.sh <file|latest> [--force] [--yes]
#
# stop -> move current world(s) to <world>.pre-restore-<ts> -> extract -> start -> wait "Done (".
# Refuses a backup from a newer Minecraft version than the server unless --force.
# Exit: 0 ok, 1 failed, 3 bad input.
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

kc_common_args "$@"
set -- "${KC_ARGS[@]+"${KC_ARGS[@]}"}"
LIST=0 FORCE=0 YES=0 TARGET=""
while (($#)); do
  case "$1" in
    --list | -l) LIST=1 ;;
    --force) FORCE=1 ;;
    --yes | -y) YES=1 ;;
    -h | --help)
      sed -n '2,9p' "$0" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    -*)
      echo "unknown option: $1" >&2
      exit 3
      ;;
    *) TARGET="$1" ;;
  esac
  shift
done
kc_load_config

if ((LIST)); then
  if ((KC_JSON)); then kc_py backup-list "$BACKUP_DIR" --json; else kc_py backup-list "$BACKUP_DIR"; fi
  exit 0
fi
[[ -n "$TARGET" ]] || kc_die "$E_CONFIG" "usage: restore.sh <file|latest> [--force] [--yes]   (see --list)"

if [[ "$TARGET" == latest ]]; then
  TARGET="$(kc_py backup-list "$BACKUP_DIR" | head -n1 | awk '{print $1}')"
  [[ -n "$TARGET" ]] || kc_die "$E_FAILED" "no backups in $BACKUP_DIR"
fi
ARCHIVE="$TARGET"
[[ -f "$ARCHIVE" ]] || ARCHIVE="$BACKUP_DIR/$TARGET"
[[ -f "$ARCHIVE" ]] || kc_die "$E_CONFIG" "backup not found: $TARGET"

backup_mc="$(kc_py json-get "$ARCHIVE.json" mc 2>/dev/null || true)"
server_mc="$(kc_mc_version || true)"
if [[ -n "$backup_mc" && -n "$server_mc" ]] &&
  [[ "$(kc_py version-cmp "$backup_mc" "$server_mc")" == 1 ]] && ((!FORCE)); then
  kc_die "$E_CONFIG" "backup is from Minecraft $backup_mc but the server runs $server_mc; use --force to restore anyway"
fi

if ((!YES)) && [[ -t 0 ]]; then
  read -r -p "Restore $(basename "$ARCHIVE") over the live world on $SERVER_NAME? [y/N] " ans
  [[ "$ans" == [yY]* ]] || exit "$E_SKIPPED"
fi

kc_lock restore 0 || kc_die "$E_SKIPPED" "another restore is running"
kc_lock_held backup && kc_die "$E_SKIPPED" "a backup is running; try again shortly"

case "$ARCHIVE" in
  *.zst) compress=(--zstd) ;;
  *.gz) compress=(-z) ;;
  *) compress=() ;;
esac
tar "${compress[@]}" -tf "$ARCHIVE" >/dev/null || kc_die "$E_FAILED" "archive is unreadable: $ARCHIVE"

was_running=0
if kc_running; then
  was_running=1
  KC_STOP_REASON="Restoring a backup" "$KC_LINUX_DIR/stop.sh" --warn 60 || true
fi

ts="$(date +%Y%m%d-%H%M%S)"
mapfile -t tops < <(tar "${compress[@]}" -tf "$ARCHIVE" | cut -d/ -f1 | sort -u)
for w in "${tops[@]}"; do
  [[ -z "$w" || "$w" == . ]] && continue
  if [[ -e "$SERVER_DIR/$w" ]]; then
    mv "$SERVER_DIR/$w" "$SERVER_DIR/$w.pre-restore-$ts"
    kc_info "moved $w -> $w.pre-restore-$ts"
  fi
done

if ! tar -C "$SERVER_DIR" "${compress[@]}" -xf "$ARCHIVE"; then
  kc_err "extract failed; putting the previous world back"
  for w in "${tops[@]}"; do
    [[ -e "$SERVER_DIR/$w.pre-restore-$ts" ]] || continue
    rm -rf "${SERVER_DIR:?}/$w"
    mv "$SERVER_DIR/$w.pre-restore-$ts" "$SERVER_DIR/$w"
  done
  exit "$E_FAILED"
fi
kc_info "restored $(basename "$ARCHIVE")"

if ((was_running)); then
  if kc_service_start; then
    kc_info "server is back up"
  else
    kc_err "server did not come back up after restore"
    exit "$E_FAILED"
  fi
fi
((KC_JSON)) && printf '{"result":"restored","file":"%s","previous":"pre-restore-%s"}\n' "$(basename "$ARCHIVE")" "$ts"
exit 0
