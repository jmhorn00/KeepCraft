#!/usr/bin/env bash
# Daily log housekeeping.
#
# - logs/*.log.gz older than LOG_KEEP_DAYS -> logs/archive/YYYY-MM.tar.gz
# - keep the newest CRASH_KEEP files in crash-reports/
# - rotate .keepcraft/*.log (keep 7)
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
kc_common_args "$@"
kc_load_config

logs="$SERVER_DIR/logs"
archived=0
if [[ -d "$logs" ]]; then
  mkdir -p "$logs/archive"
  declare -A by_month=()
  while IFS= read -r -d '' f; do
    m="$(date -r "$f" +%Y-%m)"
    by_month[$m]+="$(basename "$f")"$'\n'
  done < <(find "$logs" -maxdepth 1 -name '*.log.gz' -mtime +"$LOG_KEEP_DAYS" -print0)
  for m in "${!by_month[@]}"; do
    mapfile -t files < <(printf '%s' "${by_month[$m]}")
    arch="$logs/archive/$m.tar.gz"
    work="$(mktemp -d)"
    [[ -f "$arch" ]] && tar -C "$work" -xzf "$arch"
    for f in "${files[@]}"; do cp -p "$logs/$f" "$work/"; done
    tar -C "$work" -czf "$arch.tmp" . && mv "$arch.tmp" "$arch"
    rm -rf "$work"
    for f in "${files[@]}"; do rm -f "$logs/$f"; done
    archived=$((archived + ${#files[@]}))
  done
fi

pruned=0
if [[ -d "$SERVER_DIR/crash-reports" ]]; then
  while IFS= read -r f; do
    rm -f "$f"
    pruned=$((pruned + 1))
  done < <(ls -1t "$SERVER_DIR"/crash-reports/* 2>/dev/null | tail -n +"$((CRASH_KEEP + 1))")
fi

for f in "$STATE_DIR"/*.log; do
  [[ -f "$f" && -s "$f" ]] || continue
  [[ "$f" == "$CONSOLE_LOG" ]] && kc_running && continue # in use by the server
  for i in 6 5 4 3 2 1; do [[ -f "$f.$i" ]] && mv "$f.$i" "$f.$((i + 1))"; done
  mv "$f" "$f.1"
  : >"$f"
done

kc_info "archived $archived log(s), pruned $pruned crash report(s)"
((KC_JSON)) && printf '{"archived":%d,"crash_reports_pruned":%d}\n' "$archived" "$pruned"
exit 0
