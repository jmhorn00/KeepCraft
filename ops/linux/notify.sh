#!/usr/bin/env bash
# Send a notification by hand or from systemd OnFailure:
#   notify.sh EVENT MESSAGE
#   notify.sh --unit-failed UNIT     (keepcraft-notify@.service)
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
kc_load_config
if [[ "${1:-}" == --unit-failed ]]; then
  unit="${2:-unknown}"
  case "$unit" in
    keepcraft-backup@*) ev=backup_failed ;;
    keepcraft-restoretest@*) ev=restore_test_failed ;;
    *) ev=crash ;;
  esac
  kc_notify "$ev" "systemd unit $unit failed; see: journalctl -u $unit"
  exit 0
fi
[[ $# -ge 2 ]] || { echo "usage: notify.sh EVENT MESSAGE" >&2; exit 3; }
kc_notify "$1" "$2"
