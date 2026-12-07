#!/bin/bash
# ==================================================================
# Process one session: every IABeamData/*.fil (one per scan) is sent to
# COMPUTE_NODE, where ia_scan_steps.sh runs steps 1-9.
#   Usage: ./ia_pipe.sh <config_file> <session_dir>
# Per scan: a SUCCESS/FAILURE row in runs/<config>/scan_log.tsv, and on success
# fft_ia=True in the common STATUS_FILE (failures go to the local log only).
# Scans are skipped when done, or when they failed earlier (retry with ./retry.sh).
# Exit 0 only if every processed scan succeeded.
# ==================================================================
source "$(dirname "$(realpath "$0")")/lib.sh"

[ $# -eq 2 ] || { echo "Usage: $(basename "$0") <config_file> <session_dir>"; exit 1; }
load_config "$1"
SESSION="$2"
DATA_PATH="$DATA_BASE_DIR/$SESSION"

[ -d "$DATA_PATH" ]  || log_error "Session directory does not exist: $DATA_PATH"
[ -f "$STATUS_FILE" ] || log_error "Status file does not exist: $STATUS_FILE"
[ -f "$RUN_LOG" ]     || log_error "Run log does not exist: $RUN_LOG (start through run_ia.sh)"

# Run by hand (not from run_ia.sh): take the driver lock so two writers never interleave scan_log.tsv rows
if [ -z "$IA_DRIVER_RUNNING" ]; then
    exec 8> "$RUN_DIR/driver.lock"
    flock -n 8 || log_error "run_ia.sh is running with this config; run ia_pipe.sh by hand only when it is not."
fi

# set_fft_ia_true <session> <scan>
# Sets column 4 (fft_ia) of the matching row to True, or appends a new row.
# Same lock file as the other pipelines; temp file + mv = atomic replace.
set_fft_ia_true() {
    (
        flock 9 || exit 1
        TMP=$(mktemp "$STATUS_FILE.tmp.XXXXXX") || exit 1
        awk -F'\t' -v OFS='\t' -v s="$1" -v c="$2" '
            $1==s && $2==c { $4="True"; found=1 }
            { print }
            END { if (!found) print s, c, "False", "True", "False", "False" }
        ' "$STATUS_FILE" > "$TMP" || { rm -f "$TMP"; exit 1; }
        chmod --reference="$STATUS_FILE" "$TMP"
        mv "$TMP" "$STATUS_FILE"
    ) 9> "$STATUS_FILE.lock" || log_error "Failed to set fft_ia=True for $1/$2 in $STATUS_FILE"
    log_info "Common status: $1 / $2 -> fft_ia=True"
}

# log_scan_row <scan> <start_str> <end_str> <seconds> <status> <reason>
# session_dir is written on this run's first row only (blank afterwards).
LOG_SESSION_COL="$SESSION"
log_scan_row() {
    printf "%s\t%s\t%s\t%s\t%s\t%s\t%s\n" "$LOG_SESSION_COL" "$1" "$2" "$3" "$(hours "$4")" "$5" "$6" >> "$RUN_LOG"
    LOG_SESSION_COL=""
}

# ---- Current state of every known scan of this session (both files) ----
declare -A STATE
while IFS=$'\t' read -r scan c l; do
    STATE["$scan"]=$(scan_state "$c" "$l")
done < <(status_table "$SESSION")

[ "${STATE[-]:-}" = failed ] && log_error "Session $SESSION is marked failed in $RUN_LOG. Retry with: ./retry.sh $CONFIG_FILE $SESSION"

# ---- Find filterbank files (convert from raw.0 once per session if none) ----
IA_DIR="$DATA_PATH/IABeamData"
find_fil() { find "$IA_DIR" -maxdepth 1 -type f -name "*.fil" ! -name "*.down.fil" | sort; }

mapfile -t FIL_FILES < <(find_fil)
if [ ${#FIL_FILES[@]} -eq 0 ]; then
    log_info "No .fil files found. Checking for .raw.0 files..."
    mapfile -t RAW_FILES < <(find "$IA_DIR" -maxdepth 1 -type f -name "*.raw.0" | sort)
    [ ${#RAW_FILES[@]} -eq 0 ] && log_error "Neither .fil nor .raw.0 files found inside: $IA_DIR/"

    log_info "Found ${#RAW_FILES[@]} raw.0 file(s). Converting to filterbank (xtract2fil)..."
    ( cd "$IA_DIR" && xtract2fil ia "$DATA_PATH" ) || log_error "xtract2fil failed."

    mapfile -t FIL_FILES < <(find_fil)
    [ ${#FIL_FILES[@]} -eq 0 ] && log_error "xtract2fil finished but no .fil file was produced in $IA_DIR"
fi

# Two files for one scan (e.g. X.fil and X.raw.fil) would write the same status row
DUPES=$(for f in "${FIL_FILES[@]}"; do scan_name "$f"; done | sort | uniq -d)
[ -z "$DUPES" ] || log_error "More than one .fil per scan in $IA_DIR: $(echo $DUPES)"

# Any scan whose two status records disagree stops the session before anything runs
for f in "${FIL_FILES[@]}"; do
    st="${STATE[$(scan_name "$f")]:-todo}"
    [[ "$st" == mismatch* ]] && log_error "Status mismatch for $SESSION / $(scan_name "$f"): ${st#mismatch }"
done

TOTAL=${#FIL_FILES[@]}
log_info "Session $SESSION: $TOTAL scan(s). Compute node: $COMPUTE_NODE"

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
    ssh -n -T -o BatchMode=yes -o ServerAliveInterval=60 -o ServerAliveCountMax=10 "$COMPUTE_NODE" \
        "$(printf '%q ' bash "$PIPE_ROOT/ia_scan_steps.sh" "$CONFIG_FILE" "$FIL" "$SCAN_OUT")"
    SSH_STATUS=$?

    SECS=$(( $(date +%s) - START_SEC )); END_STR=$(date '+%Y-%m-%d %H:%M:%S')

    if [ $SSH_STATUS -eq 0 ]; then
        log_scan_row "$SCAN" "$START_STR" "$END_STR" "$SECS" SUCCESS "-"
        set_fft_ia_true "$SESSION" "$SCAN"
        log_success "Scan $SCAN done in $(hours "$SECS") hr"
    else
        # Failed step = first non-zero status in the scan's timing log
        FAILED_STEP=$(awk -F, 'NR>1 && $3!=0 {print $1; exit}' "$SCAN_OUT/output/pipeline_timing.log" 2>/dev/null)
        log_scan_row "$SCAN" "$START_STR" "$END_STR" "$SECS" FAILURE "[exit $SSH_STATUS] ${FAILED_STEP:-ssh/remote setup}"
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
