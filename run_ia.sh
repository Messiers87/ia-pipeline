#!/bin/bash
# ==================================================================
# IA pipeline driver.
#   Usage: ./run_ia.sh config/cycle51.conf
# Reads session dirs from the common SESSION_LIST and runs ia_pipe.sh on every
# session matching SESSION_PREFIX that still has scans to do. Whether a session/scan
# is done, failed or to do comes from the common STATUS_FILE and the local
# scan_log.tsv together (see lib.sh). Failures are never retried automatically.
# Output (screen + file): runs/<config>/driver_<timestamp>.log
# Per-scan rows:          runs/<config>/scan_log.tsv
# ==================================================================
source "$(dirname "$(realpath "$0")")/lib.sh"

[ $# -eq 1 ] || { echo "Usage: $(basename "$0") <config_file>"; exit 1; }
load_config "$1"

mkdir -p "$RUN_DIR"

# ---- One driver per config at a time ----
exec 8> "$RUN_DIR/driver.lock"
flock -n 8 || log_error "Another run_ia.sh is already running with $CONFIG_FILE."

# ---- Everything below is shown on screen AND saved to the driver log ----
DRIVER_LOG="$RUN_DIR/driver_$(date '+%Y%m%d_%H%M%S').log"
exec > >(tee -a "$DRIVER_LOG") 2>&1

# ---- Code version (must be a git checkout with at least one commit) ----
CODE_VERSION="$(git -C "$PIPE_ROOT" describe --always --dirty 2>/dev/null)" \
    || log_error "$PIPE_ROOT is not a git repository with a commit. Run: git init && git add -A && git commit -m 'initial'"

# ---- Preflight: everything the run needs must exist before any session starts ----
preflight() {
    local f
    for f in "$SESSION_LIST" "$STATUS_FILE" "$ENV_SCRIPT" \
             "$AA_PATH/scripts/astro-accelerate.sh" "$AA_PATH/scripts/environment.sh" \
             "$AA_PATH/input_files/aa_master.txt" "$FOLD_TEMPLATES_DIR/default.ar" \
             "$STEPS_DIR/process_data.py" "$STEPS_DIR/parallel_harmonic_filter_new.py" \
             "$STEPS_DIR/process_harmonics_new.py" "$STEPS_DIR/run_pulsarx_folding_new.py" \
             "$STEPS_DIR/pics_classifier_new.py" "$STEPS_DIR/convert_to_pdf.py" \
             "$STEPS_DIR/ubc_AI/trained_AI/clfl2_HTRU_2.pkl"; do
        [ -f "$f" ] || log_error "Preflight: file not found: $f"
    done
    [ -x "$STEPS_DIR/pics_classifier_new.sh" ] || log_error "Preflight: not executable: $STEPS_DIR/pics_classifier_new.sh"
    [ -d "$DATA_BASE_DIR" ] || log_error "Preflight: DATA_BASE_DIR not found: $DATA_BASE_DIR"
    [ -w "$COMMON_DIR" ]    || log_error "Preflight: no write permission on $COMMON_DIR (needed for status updates)"
    command -v xtract2fil > /dev/null || log_error "Preflight: xtract2fil not found in PATH on $(hostname)"
    ssh -n -T -o BatchMode=yes -o ConnectTimeout=20 "$COMPUTE_NODE" \
        "$(printf '%q ' bash -c 'command -v python3 >/dev/null && command -v docker >/dev/null && docker image inspect "$1" >/dev/null && test -r "$2"' _ "$PULSARX_IMAGE" "$PIPE_ROOT/ia_scan_steps.sh")" \
        || log_error "Preflight: $COMPUTE_NODE unreachable, or missing python3/docker/image '$PULSARX_IMAGE', or cannot read $PIPE_ROOT"
}

# Session-level row (scan_dir "-"): only when a session fails before any scan row was written
log_session_row() {   # session start end seconds status reason
    printf "%s\t-\t%s\t%s\t%s\t%s\t%s\n" "$1" "$2" "$3" "$(hours "$4")" "$5" "$6" >> "$RUN_LOG"
}

echo "============================================================"
echo "IA pipeline run: $(date) | host: $(hostname) | node: $COMPUTE_NODE"
echo "Code version:    $CODE_VERSION ($PIPE_ROOT)"
echo "Config:          $CONFIG_FILE"
echo "------------------------------------------------------------"
grep -vE '^\s*(#|$)' "$CONFIG_FILE"
echo "============================================================"

preflight
log_info "Preflight checks passed."

[ -s "$RUN_LOG" ] || printf "session_dir\tscan_dir\tstart_time\tend_time\tduration_hr\tstatus\treason\n" > "$RUN_LOG"

N_RUN=0; N_OK=0; N_FAIL=0; N_SKIP_FINISHED=0; N_SKIP_FAILED=0; N_MISMATCH=0
SKIPPED_FAILED=()

# ia_pipe.sh started from here runs under this driver's lock
export IA_DRIVER_RUNNING=1

# Read the session list on FD 3 so nothing inside the loop can consume it
while IFS= read -r line <&3 || [ -n "$line" ]; do
    SESSION=$(echo "$line" | tr -d '\r' | sed 's/#.*//' | xargs)
    [[ "$SESSION" == "$SESSION_PREFIX"* ]] || continue

    # Decision from BOTH the common status file and the local scan_log.tsv (see lib.sh)
    DECISION=$(session_decision "$SESSION")
    NOW_STR=$(date '+%Y-%m-%d %H:%M:%S')
    case "$DECISION" in
        skip-finished)
            N_SKIP_FINISHED=$((N_SKIP_FINISHED+1)); continue ;;
        skip-failed)
            N_SKIP_FAILED=$((N_SKIP_FAILED+1)); SKIPPED_FAILED+=("$SESSION"); continue ;;
        mismatch*)
            log_warn "STATUS MISMATCH in $SESSION -> session skipped: ${DECISION#mismatch }"
            log_session_row "$SESSION" "$NOW_STR" "$NOW_STR" 0 FAILURE "status mismatch: ${DECISION#mismatch }"
            N_MISMATCH=$((N_MISMATCH+1)); continue ;;
        process) ;;
        *) log_error "Internal error: unknown session decision '$DECISION' for $SESSION" ;;
    esac

    DATA_PATH="$DATA_BASE_DIR/$SESSION"
    N_RUN=$((N_RUN+1))
    echo ""
    echo "============================================================"
    echo "Session: $SESSION   ($(date '+%Y-%m-%d %H:%M:%S'))"
    echo "============================================================"

    START_SEC=$(date +%s); START_STR=$(date '+%Y-%m-%d %H:%M:%S')

    if [ ! -d "$DATA_PATH" ]; then
        log_warn "Directory does not exist: $DATA_PATH"
        log_session_row "$SESSION" "$START_STR" "$START_STR" 0 FAILURE "Directory not found"
        N_FAIL=$((N_FAIL+1))
        continue
    fi

    PIPE_OUT=$(mktemp)
    LOG_LINES_BEFORE=$(wc -l < "$RUN_LOG")

    "$PIPE_ROOT/ia_pipe.sh" "$CONFIG_FILE" "$SESSION" < /dev/null 2>&1 | tee "$PIPE_OUT"
    EXIT_CODE=${PIPESTATUS[0]}

    END_SEC=$(date +%s); END_STR=$(date '+%Y-%m-%d %H:%M:%S')
    ELAPSED=$((END_SEC - START_SEC))

    if [ "$EXIT_CODE" -eq 0 ]; then
        N_OK=$((N_OK+1))
        log_success "$SESSION done in $(hours "$ELAPSED") hr"
    else
        N_FAIL=$((N_FAIL+1))
        # No scan rows written -> the session failed before its first scan (no data, xtract2fil, ...)
        if [ "$(wc -l < "$RUN_LOG")" -eq "$LOG_LINES_BEFORE" ]; then
            REASON=$(grep -Ei 'error|failed|failure|fatal' "$PIPE_OUT" | tail -n 1 | sed 's/\x1b\[[0-9;]*m//g' | tr -d '\r\t')
            [ -z "$REASON" ] && REASON="Exit code $EXIT_CODE"
            log_session_row "$SESSION" "$START_STR" "$END_STR" "$ELAPSED" FAILURE "[exit $EXIT_CODE] $REASON"
        fi
        log_warn "$SESSION finished with failures after $(hours "$ELAPSED") hr"
    fi
    rm -f "$PIPE_OUT"

done 3< "$SESSION_LIST"

echo ""
echo "============================================================"
echo "Run finished: $(date)"
echo "Sessions processed:             $N_RUN (ok: $N_OK, with failures: $N_FAIL)"
echo "Skipped, nothing left to do:    $N_SKIP_FINISHED (every scan done or failed earlier)"
echo "Skipped, session failed before: $N_SKIP_FAILED (not auto-retried)"
echo "Skipped, status mismatch:       $N_MISMATCH (fix by hand, then ./retry.sh)"
[ ${#SKIPPED_FAILED[@]} -gt 0 ] && echo "  failed sessions: ${SKIPPED_FAILED[*]}"
echo "Retry a failed session/scan:    ./retry.sh $CONFIG_FILE <session_dir> [scan_dir]"
echo "Per-scan log:  $RUN_LOG"
echo "Driver log:    $DRIVER_LOG"
echo "Status file:   $STATUS_FILE (column fft_ia)"
echo "============================================================"
