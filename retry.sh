#!/bin/bash
# ==================================================================
# Mark failed work for retry. Failures are never retried automatically;
# this appends RETRY rows to runs/<config>/scan_log.tsv so the next
# run_ia.sh processes them again. The common status file is not touched.
#
#   ./retry.sh <config_file> <session_dir>             all failed scans + a failed session
#   ./retry.sh <config_file> <session_dir> <scan_dir>  one failed scan
#
# Only FAILED items can be retried (not done ones, not mismatches: fix those by hand first).
# ==================================================================
source "$(dirname "$(realpath "$0")")/lib.sh"

[ $# -eq 2 ] || [ $# -eq 3 ] || { echo "Usage: $(basename "$0") <config_file> <session_dir> [scan_dir]"; exit 1; }
load_config "$1"
SESSION="$2"
SCAN="${3:-}"

[ -f "$RUN_LOG" ]     || log_error "Run log does not exist: $RUN_LOG"
[ -f "$STATUS_FILE" ] || log_error "Status file does not exist: $STATUS_FILE"

# Same lock as the driver: never append rows while run_ia.sh is writing to the log
exec 8> "$RUN_DIR/driver.lock"
flock -n 8 || log_error "run_ia.sh is running with this config; retry after it finishes."

declare -A STATE
while IFS=$'\t' read -r scan c l; do
    STATE["$scan"]=$(scan_state "$c" "$l")
done < <(status_table "$SESSION")
[ ${#STATE[@]} -gt 0 ] || log_error "No record of session $SESSION in $RUN_LOG or $STATUS_FILE"

TO_RETRY=()
if [ -n "$SCAN" ]; then
    [ -n "${STATE[$SCAN]:-}" ] || log_error "No record of $SESSION / $SCAN"
    [ "${STATE[$SCAN]}" = failed ] || log_error "$SESSION / $SCAN is '${STATE[$SCAN]}'; only failed scans can be retried."
    TO_RETRY=("$SCAN")
else
    for k in "${!STATE[@]}"; do
        [ "${STATE[$k]}" = failed ] && TO_RETRY+=("$k")
    done
    [ ${#TO_RETRY[@]} -gt 0 ] || log_error "Nothing failed for $SESSION (states: $(for k in "${!STATE[@]}"; do printf '%s=%s ' "$k" "${STATE[$k]}"; done))"
fi

NOW=$(date '+%Y-%m-%d %H:%M:%S')
SESSION_COL="$SESSION"
while IFS= read -r k; do
    printf "%s\t%s\t%s\t%s\t0.00\tRETRY\tmanual retry by %s\n" "$SESSION_COL" "$k" "$NOW" "$NOW" "$USER" >> "$RUN_LOG"
    SESSION_COL=""
    log_info "Marked for retry: $SESSION / $k"
done < <(printf '%s\n' "${TO_RETRY[@]}" | sort)

log_success "Next ./run_ia.sh $CONFIG_FILE will process them again."
