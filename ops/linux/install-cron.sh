#!/usr/bin/env bash
# Install a server instance with cron + tmux (no root needed).
#
#   ./ops/linux/install-cron.sh --name craft-01 [--dry-run] [--no-start]
#
# Rewrites one fenced block in the current user's crontab (idempotent):
#   @reboot + every-minute watchdog (start.sh --tmux --if-down), backups, restart, log rotation.
# The tmux session is kc-<name>. Remove with uninstall.sh.
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

NAME="" DRY=0 START=1
while (($#)); do
  case "$1" in
    --name) NAME="$2"; shift ;;
    --dry-run) DRY=1 ;;
    --no-start) START=0 ;;
    -h | --help) sed -n '2,8p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "unknown option: $1" >&2; exit 3 ;;
  esac
  shift
done
[[ -n "$NAME" ]] || { echo "--name is required" >&2; exit 3; }
OPS_ENV="$(realpath "${OPS_ENV:-$KC_OPS_DIR/ops.env}")"
export OPS_ENV
KC_SCRIPT=install-cron
kc_load_config
command -v tmux >/dev/null || kc_die "$E_CONFIG" "tmux is required for cron mode (apt install tmux)"
command -v crontab >/dev/null || kc_die "$E_CONFIG" "crontab is not installed"

D="$KC_LINUX_DIR"
env_prefix="OPS_ENV=$(printf '%q' "$OPS_ENV")"
IFS='|' read -r _ backup_cron <<<"$(kc_backup_schedule)"
fire="$(kc_restart_fire_time)"
block="# >>> keepcraft $NAME >>>
@reboot     $env_prefix $D/start.sh --tmux >/dev/null 2>&1
* * * * *   $env_prefix $D/start.sh --tmux --if-down >/dev/null 2>&1
$backup_cron $env_prefix $D/backup.sh --trigger scheduled >/dev/null 2>&1"
if [[ -n "$fire" ]]; then
  block+="
$((10#${fire:3:2})) $((10#${fire:0:2})) * * *  $env_prefix $D/restart.sh >/dev/null 2>&1"
fi
block+="
30 5 * * *  $env_prefix $D/logrotate.sh >/dev/null 2>&1
# <<< keepcraft $NAME <<<"

current="$(crontab -l 2>/dev/null || true)"
stripped="$(awk -v b="# >>> keepcraft $NAME >>>" -v e="# <<< keepcraft $NAME <<<" '
  $0 == b {skip=1; next} $0 == e {skip=0; next} !skip' <<<"$current")"
new="$(printf '%s\n%s\n' "$stripped" "$block" | sed '/./,$!d')"

if ((DRY)); then
  echo "[dry-run] crontab would become:"
  echo "$new" | sed 's/^/    /'
  exit 0
fi
printf '%s\n' "$new" | crontab -
echo tmux >"$MODE_FILE"
kc_enable_rcon
kc_info "crontab updated for $NAME"
if ((START)); then "$D/start.sh" --tmux; fi
echo "Installed $NAME (cron + tmux). Attach: tmux attach -t $TMUX_SESSION"
