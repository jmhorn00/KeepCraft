#!/usr/bin/env bash
# Remove what install-systemd.sh or install-cron.sh set up. Never touches worlds or backups.
#
#   [sudo] ./ops/linux/uninstall.sh --name craft-01 [--keep-running] [--remove-user] [--dry-run]
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

NAME="" DRY=0 KEEP=0 RMUSER=0
while (($#)); do
  case "$1" in
    --name) NAME="$2"; shift ;;
    --dry-run) DRY=1 ;;
    --keep-running) KEEP=1 ;;
    --remove-user) RMUSER=1 ;;
    -h | --help) sed -n '2,5p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "unknown option: $1" >&2; exit 3 ;;
  esac
  shift
done
[[ -n "$NAME" ]] || { echo "--name is required" >&2; exit 3; }
KC_SCRIPT=uninstall
kc_load_config
run() { if ((DRY)); then printf '[dry-run] %s\n' "$*"; else "$@"; fi; }

UNIT_DST="${KC_SYSTEMD_DIR:-/etc/systemd/system}"
ETC="${KC_ETC_DIR:-/etc/keepcraft}"
mode="$(kc_mode)"

if [[ "$mode" == systemd || -f "$ETC/$NAME.env" ]]; then
  ((DRY || EUID == 0)) || { echo "systemd mode: run as root" >&2; exit 3; }
  user="$(stat -c %U "$SERVER_DIR" 2>/dev/null || true)"
  for t in backup restart health logrotate; do run systemctl disable --now "keepcraft-$t@$NAME.timer" 2>/dev/null || true; done
  if ((KEEP)); then run systemctl disable "keepcraft@$NAME.service" || true
  else run systemctl disable --now "keepcraft@$NAME.service" || true; fi
  run rm -rf "$UNIT_DST"/keepcraft*@"$NAME".service.d "$UNIT_DST"/keepcraft*@"$NAME".timer.d
  run rm -f "$ETC/$NAME.env" "${KC_SUDOERS_DIR:-/etc/sudoers.d}/keepcraft-$NAME"
  if ! ls "$ETC"/*.env >/dev/null 2>&1; then
    run rm -f "$UNIT_DST"/keepcraft@.service "$UNIT_DST"/keepcraft-*@.service "$UNIT_DST"/keepcraft-*@.timer
    run rm -rf /usr/local/lib/keepcraft
  fi
  run systemctl daemon-reload
  if ((RMUSER)) && [[ -n "$user" && "$user" != root ]]; then run userdel "$user" || true; fi
else
  ((KEEP)) || run "$KC_LINUX_DIR/stop.sh" || true
  current="$(crontab -l 2>/dev/null || true)"
  new="$(awk -v b="# >>> keepcraft $NAME >>>" -v e="# <<< keepcraft $NAME <<<" '
    $0 == b {skip=1; next} $0 == e {skip=0; next} !skip' <<<"$current")"
  if ((DRY)); then echo "[dry-run] remove crontab block for $NAME"; else printf '%s\n' "$new" | crontab -; fi
  ((KEEP)) || run tmux kill-session -t "$TMUX_SESSION" 2>/dev/null || true
fi
run rm -f "$MODE_FILE"
echo "Uninstalled $NAME. World and backups left in place: $SERVER_DIR, $BACKUP_DIR"
