#!/bin/bash
# ==================================================================
# IA pipeline driver.
#   Usage: ./run_ia.sh config/cycle51.conf
# Reads the session dirs in the common SESSION_LIST (sessions matching SESSION_PREFIX),
# decides for each whether it still has scans to do (common STATUS_FILE + local
# scan_log.tsv together, see lib.sh), then runs ia_pipe.sh on those sessions with one
# worker per node in COMPUTE_NODES: each node takes the next session in list order.
# Failures are never retried automatically.
# Output (screen + file): runs/<config>/driver_<timestamp>.log  (lines prefixed with [node])
# Per-scan rows:          runs/<config>/scan_log.tsv
# ==================================================================
source "$(dirname "$(realpath "$0")")/lib.sh"

[ $# -eq 1 ] || { echo "Usage: $(basename "$0") <config_file>"; exit 1; }
load_config "$1"
read -ra NODES <<< "$COMPUTE_NODES"

mkdir -p "$RUN_DIR"

# ---- One driver per config at a time ----
exec 8> "$RUN_DIR/driver.lock"
flock -n 8 || log_error "Another run_ia.sh is already running with $CONFIG_FILE."

# ---- Everything below is shown on screen AND saved to the driver log ----
DRIVER_LOG="$RUN_DIR/driver_$(date '+%Y%m%d_%H%M%S').log"
exec > >(tee -a "$DRIVER_LOG") 2>&1

# ---- Code version (must be a git checkout with at least one commit) ----
# cd instead of "git -C": the cluster's git (1.8.x) has no -C option
CODE_VERSION="$(cd "$PIPE_ROOT" && git describe --always --dirty 2>&1)" \
    || log_error "Cannot read the code version of $PIPE_ROOT with git: $CODE_VERSION"

# ---- Preflight: everything the run needs must exist before any session starts ----
preflight() {
    local f node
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
    [ -x "$XTRACT2FIL" ]    || log_error "Preflight: XTRACT2FIL is not an executable file: $XTRACT2FIL"
    for node in "${NODES[@]}"; do
        ssh -n -T -o BatchMode=yes -o ConnectTimeout=20 "$node" \
            "$(printf '%q ' bash -c 'command -v python3 >/dev/null && command -v docker >/dev/null && docker image inspect "$1" >/dev/null && test -r "$2"' _ "$PULSARX_IMAGE" "$PIPE_ROOT/ia_scan_steps.sh")" \
            || log_error "Preflight: $node unreachable, or missing python3/docker/image '$PULSARX_IMAGE', or cannot read $PIPE_ROOT"
    done
}

echo "============================================================"
echo "IA pipeline run: $(date) | host: $(hostname) | nodes: ${NODES[*]}"
echo "Code version:    $CODE_VERSION ($PIPE_ROOT)"
echo "Config:          $CONFIG_FILE"
echo "------------------------------------------------------------"
grep -vE '^\s*(#|$)' "$CONFIG_FILE"
echo "============================================================"

preflight
log_info "Preflight checks passed."
init_run_log

# ---- Decide every session of the list (snapshot taken now; duplicates removed) ----
mapfile -t SESSIONS < <(tr -d '\r' < "$SESSION_LIST" | sed 's/#.*//' \
    | awk -v p="$SESSION_PREFIX" '{$1=$1} index($0, p)==1 && !seen[$0]++')

QUEUE=$(mktemp "$RUN_DIR/queue.XXXXXX")
RESULTS=$(mktemp "$RUN_DIR/results.XXXXXX")
trap 'rm -f "$QUEUE" "$QUEUE.lock" "$RESULTS"' EXIT

N_SKIP_FINISHED=0; N_MISMATCH=0; SKIPPED_FAILED=()
for SESSION in "${SESSIONS[@]}"; do
    DECISION=$(session_decision "$SESSION")
    case "$DECISION" in
        process)       echo "$SESSION" >> "$QUEUE" ;;
        skip-finished) N_SKIP_FINISHED=$((N_SKIP_FINISHED+1)) ;;
        skip-failed)   SKIPPED_FAILED+=("$SESSION") ;;
        mismatch*)
            NOW_STR=$(date '+%Y-%m-%d %H:%M:%S')
            log_warn "STATUS MISMATCH in $SESSION -> session skipped: ${DECISION#mismatch }"
            log_row "$SESSION" - "$NOW_STR" "$NOW_STR" 0 FAILURE "status mismatch: ${DECISION#mismatch }"
            N_MISMATCH=$((N_MISMATCH+1)) ;;
        *) log_error "Internal error: unknown session decision '$DECISION' for $SESSION" ;;
    esac
done
N_QUEUED=$(wc -l < "$QUEUE")
log_info "Sessions '$SESSION_PREFIX*' in list: ${#SESSIONS[@]} | to process: $N_QUEUED | finished: $N_SKIP_FINISHED | failed earlier: ${#SKIPPED_FAILED[@]} | mismatch: $N_MISMATCH"

# claim_next: take the first session off the queue (one node at a time)
claim_next() {
    (
        flock 6 || exit 1
        head -n 1 "$QUEUE"
        sed -i 1d "$QUEUE"
    ) 6> "$QUEUE.lock"
}

# worker <node>: process queued sessions on <node> until the queue is empty
worker() {
    local node="$1" s t0 rc secs
    while s=$(claim_next) && [ -n "$s" ]; do
        echo ""
        echo "============================================================"
        echo "[$node] Session: $s   ($(date '+%Y-%m-%d %H:%M:%S'))"
        echo "============================================================"
        t0=$(date +%s)
        "$PIPE_ROOT/ia_pipe.sh" "$CONFIG_FILE" "$s" "$node" < /dev/null 2>&1 | sed -u "s/^/[$node] /"
        rc=${PIPESTATUS[0]}
        secs=$(( $(date +%s) - t0 ))
        printf "%s\t%s\t%s\t%s\n" "$s" "$node" "$rc" "$(hours "$secs")" >> "$RESULTS"
        if [ "$rc" -eq 0 ]; then
            log_success "[$node] $s done in $(hours "$secs") hr"
        else
            log_warn "[$node] $s finished with failures (exit $rc) after $(hours "$secs") hr; see $RUN_LOG"
        fi
    done
}

# ia_pipe.sh started from here runs under this driver's lock
export IA_DRIVER_RUNNING=1

# Ctrl-C / kill: background workers ignore Ctrl-C (bash does that for "&" jobs in scripts),
# so end the whole process group: driver, workers, ia_pipe.sh and their ssh sessions.
trap 'trap - INT TERM; log_warn "Stopped: ending all workers and their ssh sessions."; kill 0' INT TERM
for node in "${NODES[@]}"; do
    worker "$node" &
done
wait

N_OK=$(awk -F'\t' '$3==0' "$RESULTS" | wc -l)
FAILED_SESSIONS=$(awk -F'\t' '$3!=0 {printf "%s ", $1}' "$RESULTS")

echo ""
echo "============================================================"
echo "Run finished: $(date)"
echo "Sessions processed:             $(wc -l < "$RESULTS") of $N_QUEUED queued (ok: $N_OK, with failures: $(( $(wc -l < "$RESULTS") - N_OK )))"
[ -n "$FAILED_SESSIONS" ] && echo "  with failures: $FAILED_SESSIONS"
echo "Skipped, nothing left to do:    $N_SKIP_FINISHED (every scan done or failed earlier)"
echo "Skipped, session failed before: ${#SKIPPED_FAILED[@]} (not auto-retried)"
[ ${#SKIPPED_FAILED[@]} -gt 0 ] && echo "  failed sessions: ${SKIPPED_FAILED[*]}"
echo "Skipped, status mismatch:       $N_MISMATCH (fix by hand, then ./retry.sh)"
echo "Retry a failed session/scan:    ./retry.sh $CONFIG_FILE <session_dir> [scan_dir]"
echo "Per-scan log:  $RUN_LOG"
echo "Driver log:    $DRIVER_LOG"
echo "Status file:   $STATUS_FILE (column fft_ia)"
echo "============================================================"
