#!/usr/bin/env bash
# OnFailure helper: keepcraft-notify@<failed-unit>.service -> the instance's notify.sh.
# Installed to /usr/local/lib/keepcraft/notify-unit.sh.
set -euo pipefail
unit="$1"                         # e.g. keepcraft-backup@craft-01.service
inst="${unit#*@}"
inst="${inst%.service}"
env_file="/etc/keepcraft/$inst.env"
[[ -f "$env_file" ]] || exit 0
set -a
# shellcheck disable=SC1090
source "$env_file"
set +a
user="$(stat -c %U "$SERVER_DIR")"
exec runuser -u "$user" -- env OPS_ENV="$OPS_ENV" "$KC_OPS/notify.sh" --unit-failed "$unit"
