#!/bin/bash
# ==================================================================
# Process one session on one compute node: every IABeamData/*.fil (one per scan) is
# sent to <compute_node>, where ia_scan_steps.sh runs steps 1-9.
#   Usage: ./ia_pipe.sh <config_file> <session_dir> <compute_node>
# Per scan: a SUCCESS/FAILURE row in runs/<config>/scan_log.tsv, and on success
# fft_ia=True in the common STATUS_FILE (failures go to the local log only).
# A session that cannot be processed at all (missing dir, no data, xtract2fil failed,
# status mismatch) gets one session-level FAILURE row (scan "-").
# Scans are skipped when done, or when they failed earlier (retry with ./retry.sh).
# Exit 0 only if every processed scan succeeded.
# ==================================================================
source "$(dirname "$(realpath "$0")")/lib.sh"

[ $# -eq 3 ] || { echo "Usage: $(basename "$0") <config_file> <session_dir> <compute_node>"; exit 1; }
load_config "$1"
SESSION="$2"
NODE="$3"
DATA_PATH="$DATA_BASE_DIR/$SESSION"

[ -f "$STATUS_FILE" ] || log_error "Status file does not exist: $STATUS_FILE"
[ -f "$RUN_LOG" ]     || log_error "Run log does not exist: $RUN_LOG (start through run_ia.sh)"

# Run by hand (not from run_ia.sh): take the driver lock so nothing else processes sessions meanwhile
if [ -z "$IA_DRIVER_RUNNING" ]; then
    exec 8> "$RUN_DIR/driver.lock"
    flock -n 8 || log_error "run_ia.sh is running with this config; run ia_pipe.sh by hand only when it is not."
fi

SESSION_START_SEC=$(date +%s); SESSION_START_STR=$(date '+%Y-%m-%d %H:%M:%S')

# session_fail <reason>: the session cannot be processed -> session-level FAILURE row, exit 1
session_fail() {
    log_row "$SESSION" - "$SESSION_START_STR" "$(date '+%Y-%m-%d %H:%M:%S')" \
        "$(( $(date +%s) - SESSION_START_SEC ))" FAILURE "$1"
    log_error "$SESSION: $1"
}

[ -d "$DATA_PATH" ] || session_fail "Directory not found: $DATA_PATH"

# ---- Current state of every known scan of this session (both files) ----
declare -A STATE
while IFS=$'\t' read -r scan c l; do
    STATE["$scan"]=$(scan_state "$c" "$l")
done < <(status_table "$SESSION")

[ "${STATE[-]:-}" = failed ] && log_error "Session $SESSION is marked failed in $RUN_LOG. Retry with: ./retry.sh $CONFIG_FILE $SESSION"

# ---- Find filterbank files (convert from raw.0 once per session if none) ----
IA_DIR="$DATA_PATH/IABeamData"
[ -d "$IA_DIR" ] || session_fail "No IABeamData directory: $IA_DIR"

mapfile -t FIL_FILES < <(list_fil "$IA_DIR")
if [ ${#FIL_FILES[@]} -eq 0 ]; then
    log_info "No .fil files found. Checking for .raw.0 files..."
    mapfile -t RAW_FILES < <(find "$IA_DIR" -maxdepth 1 -type f -name "*.raw.0" | sort)
    [ ${#RAW_FILES[@]} -eq 0 ] && session_fail "Neither .fil nor .raw.0 files found inside: $IA_DIR/"

    # xtract2fil runs here on the head node, only for sessions without .fil files
    command -v xtract2fil > /dev/null || session_fail "xtract2fil not found in PATH on $(hostname) (needed to convert .raw.0)"
    log_info "Found ${#RAW_FILES[@]} raw.0 file(s). Converting to filterbank (xtract2fil)..."
    ( cd "$IA_DIR" && xtract2fil ia "$DATA_PATH" ) || session_fail "xtract2fil failed."

    mapfile -t FIL_FILES < <(list_fil "$IA_DIR")
    [ ${#FIL_FILES[@]} -eq 0 ] && session_fail "xtract2fil finished but no .fil file was produced in $IA_DIR"
fi

# Two files for one scan (e.g. X.fil and X.raw.fil) would write the same status row
DUPES=$(for f in "${FIL_FILES[@]}"; do scan_name "$f"; done | sort | uniq -d)
[ -z "$DUPES" ] || session_fail "More than one .fil per scan in $IA_DIR: $(echo $DUPES)"

# Any scan whose two status records disagree stops the session before anything runs
for f in "${FIL_FILES[@]}"; do
    st="${STATE[$(scan_name "$f")]:-todo}"
    [[ "$st" == mismatch* ]] && session_fail "status mismatch: $(scan_name "$f") ${st#mismatch }"
done

TOTAL=${#FIL_FILES[@]}
log_info "Session $SESSION: $TOTAL scan(s). Compute node: $NODE"

COUNT=0
FAILED=()

for FIL in "${FIL_FILES[@]}"; do
    COUNT=$((COUNT+1))
    SCAN="$(scan_name "$FIL")"
    SCAN_OUT="$DATA_PATH/Pulsar_IA_PipeData/$SCAN"

    echo "=========================================================================="
    log_info "Scan [$COUNT/$TOTAL]: $SCAN"
    echo "=========================================================================="

    case "${STATE[$SCAN]:-todo}" in
        done)   log_info "Already done (fft_ia=True, local SUCCESS) -> skipping."; continue ;;
        failed) log_warn "Failed in an earlier run -> skipping (retry: ./retry.sh $CONFIG_FILE $SESSION $SCAN)"; continue ;;
        todo)   ;;
    esac

    START_SEC=$(date +%s); START_STR=$(date '+%Y-%m-%d %H:%M:%S')

    # ServerAlive: a dead node/connection ends ssh after ~10 min instead of hanging forever
    ssh -n -T -o BatchMode=yes -o ServerAliveInterval=60 -o ServerAliveCountMax=10 "$NODE" \
        "$(printf '%q ' bash "$PIPE_ROOT/ia_scan_steps.sh" "$CONFIG_FILE" "$FIL" "$SCAN_OUT")"
    SSH_STATUS=$?

    SECS=$(( $(date +%s) - START_SEC )); END_STR=$(date '+%Y-%m-%d %H:%M:%S')

    if [ $SSH_STATUS -eq 0 ]; then
        log_row "$SESSION" "$SCAN" "$START_STR" "$END_STR" "$SECS" SUCCESS "-"
        set_fft_ia_true "$SESSION" "$SCAN"
        log_success "Scan $SCAN done in $(hours "$SECS") hr"
    else
        # Failed step = first non-zero status in the scan's timing log
        FAILED_STEP=$(awk -F, 'NR>1 && $3!=0 {print $1; exit}' "$SCAN_OUT/output/pipeline_timing.log" 2>/dev/null)
        log_row "$SESSION" "$SCAN" "$START_STR" "$END_STR" "$SECS" FAILURE "[exit $SSH_STATUS] ${FAILED_STEP:-ssh/remote setup} on $NODE"
        log_warn "Scan $SCAN failed (exit $SSH_STATUS, ${FAILED_STEP:-ssh/remote setup}). Recorded in $RUN_LOG; moving to next scan."
        FAILED+=("$SCAN")
    fi
    echo ""
done

if [ ${#FAILED[@]} -gt 0 ]; then
    log_warn "${#FAILED[@]} of $TOTAL scan(s) failed: ${FAILED[*]}"
    exit 1
fi
log_success "Session $SESSION: nothing left to process."
