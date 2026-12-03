#!/usr/bin/env bash
# Install a server instance as systemd units (recommended).
#
#   sudo ./ops/linux/install-systemd.sh --name craft-01 [--user minecraft] [--dry-run]
#        [--no-restart-timer] [--no-backup-timer] [--no-start]
#
# Idempotent. Creates the service user, fixes ownership of SERVER_DIR and BACKUP_DIR,
# writes /etc/keepcraft/<name>.env, installs template units + per-instance drop-ins,
# a sudoers rule so the service user can start/stop/restart its own unit, then enables
# keepcraft@<name> and its timers. Remove with uninstall.sh.
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

NAME="" SVC_USER=minecraft DRY=0 RESTART_TIMER=1 BACKUP_TIMER=1 START=1
while (($#)); do
  case "$1" in
    --name) NAME="$2"; shift ;;
    --user) SVC_USER="$2"; shift ;;
    --dry-run) DRY=1 ;;
    --no-restart-timer) RESTART_TIMER=0 ;;
    --no-backup-timer) BACKUP_TIMER=0 ;;
    --no-start) START=0 ;;
    -h | --help) sed -n '2,11p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "unknown option: $1" >&2; exit 3 ;;
  esac
  shift
done
[[ -n "$NAME" ]] || { echo "--name is required" >&2; exit 3; }
[[ "$NAME" =~ ^[A-Za-z0-9_.-]+$ ]] || { echo "bad --name: $NAME" >&2; exit 3; }
((DRY || EUID == 0)) || { echo "run as root (sudo), or use --dry-run" >&2; exit 3; }

OPS_ENV="$(realpath "${OPS_ENV:-$KC_OPS_DIR/ops.env}")"
export OPS_ENV
KC_SCRIPT=install-systemd
kc_load_config
[[ "$SERVER_NAME" == "$NAME" ]] || kc_warn "SERVER_NAME in ops.env is $SERVER_NAME but --name is $NAME"

UNIT_SRC="$KC_LINUX_DIR/systemd"
UNIT_DST="${KC_SYSTEMD_DIR:-/etc/systemd/system}"
ETC="${KC_ETC_DIR:-/etc/keepcraft}"
SUDOERS="${KC_SUDOERS_DIR:-/etc/sudoers.d}/keepcraft-$NAME"
SYSTEMCTL="$(command -v systemctl || echo /usr/bin/systemctl)"

run() {
  if ((DRY)); then printf '[dry-run] %s\n' "$*"; else "$@"; fi
}
write() { # path content
  if ((DRY)); then
    printf '[dry-run] write %s:\n%s\n' "$1" "$2" | sed 's/^/    /'
  else
    mkdir -p "$(dirname "$1")"
    printf '%s\n' "$2" >"$1.tmp" && mv "$1.tmp" "$1"
  fi
}

# 1. user + ownership
if ! id "$SVC_USER" >/dev/null 2>&1; then
  run useradd --system --home-dir "$SERVER_DIR" --no-create-home --shell /usr/sbin/nologin "$SVC_USER"
fi
run mkdir -p "$SERVER_DIR" "$BACKUP_DIR" "$STATE_DIR"
run chown -R "$SVC_USER:" "$SERVER_DIR" "$BACKUP_DIR"

# 2. RCON
if ((DRY)); then echo "[dry-run] enable RCON in $PROPS if off"; else
  kc_enable_rcon
  chown "$SVC_USER:" "$PROPS"
fi

# 3. instance env + mode
write "$ETC/$NAME.env" "# written by keepcraft install-systemd.sh
SERVER_DIR=$SERVER_DIR
BACKUP_DIR=$BACKUP_DIR
OPS_ENV=$OPS_ENV
KC_OPS=$KC_LINUX_DIR"
write "$MODE_FILE" systemd
((DRY)) || chown "$SVC_USER:" "$MODE_FILE"

# 4. units: templates + per-instance drop-ins
for f in "$UNIT_SRC"/*.service "$UNIT_SRC"/*.timer; do
  run install -m 0644 "$f" "$UNIT_DST/$(basename "$f")"
done
run install -D -m 0755 "$UNIT_SRC/notify-unit.sh" /usr/local/lib/keepcraft/notify-unit.sh

dropin="[Service]
User=$SVC_USER
ReadWritePaths=
ReadWritePaths=$SERVER_DIR $BACKUP_DIR"
for svc in keepcraft keepcraft-backup keepcraft-restart keepcraft-health keepcraft-logrotate; do
  write "$UNIT_DST/$svc@$NAME.service.d/keepcraft.conf" "$dropin"
done

IFS='|' read -r backup_cal _ <<<"$(kc_backup_schedule)"
write "$UNIT_DST/keepcraft-backup@$NAME.timer.d/schedule.conf" "[Timer]
OnCalendar=
OnCalendar=$backup_cal"
fire="$(kc_restart_fire_time)"
[[ -z "$fire" ]] && RESTART_TIMER=0
if ((RESTART_TIMER)); then
  write "$UNIT_DST/keepcraft-restart@$NAME.timer.d/schedule.conf" "[Timer]
OnCalendar=
OnCalendar=*-*-* $fire"
fi

# 5. sudoers: let the service user manage only its own unit
rule="$SVC_USER ALL=(root) NOPASSWD: $SYSTEMCTL start keepcraft@$NAME, $SYSTEMCTL stop keepcraft@$NAME, $SYSTEMCTL restart keepcraft@$NAME"
if ((DRY)); then echo "[dry-run] write $SUDOERS: $rule"; else
  printf '%s\n' "$rule" >"$SUDOERS.tmp"
  chmod 0440 "$SUDOERS.tmp"
  if command -v visudo >/dev/null && ! visudo -cf "$SUDOERS.tmp" >/dev/null; then
    rm -f "$SUDOERS.tmp"
    kc_die "$E_CONFIG" "generated sudoers rule failed validation"
  fi
  mv "$SUDOERS.tmp" "$SUDOERS"
fi

# 6. enable
run "$SYSTEMCTL" daemon-reload
timers=(health logrotate)
((BACKUP_TIMER)) && timers+=(backup)
((RESTART_TIMER)) && timers+=(restart)
for t in "${timers[@]}"; do run "$SYSTEMCTL" enable --now "keepcraft-$t@$NAME.timer"; done
for t in backup restart; do
  if [[ " ${timers[*]} " != *" $t "* ]]; then run "$SYSTEMCTL" disable --now "keepcraft-$t@$NAME.timer" 2>/dev/null || true; fi
done
if ((START)); then
  run "$SYSTEMCTL" enable --now "keepcraft@$NAME.service"
else
  run "$SYSTEMCTL" enable "keepcraft@$NAME.service"
fi

cat <<MSG

Installed keepcraft@$NAME (user $SVC_USER).
  status:   systemctl status keepcraft@$NAME
  logs:     journalctl -u keepcraft@$NAME -f
  timers:   systemctl list-timers 'keepcraft-*@$NAME*'
  backups:  $BACKUP_DIR (every $BACKUP_EVERY)
  restart:  ${fire:-off}${fire:+ (warnings start; RESTART_AT=$RESTART_AT)}
MSG
