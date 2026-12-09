#!/bin/bash
# ==================================================================
# Steps 1-9 for ONE scan. Runs on the compute node (called by ia_pipe.sh over ssh),
# and can also be run by hand on the node for debugging:
#   bash ia_scan_steps.sh <config_file> <fil_file> <scan_out_dir>
# Exit 0 = scan done (including "no candidates survived the cuts").
# Per-step timings: <scan_out_dir>/output/pipeline_timing.log
# Full output of every step: <scan_out_dir>/output/steps.log. Only step start/done lines,
# "PROGRESS" and "SUMMARY" lines (printed by the step scripts) go to the screen/driver log.
# ==================================================================
source "$(dirname "$(realpath "$0")")/lib.sh"

[ $# -eq 3 ] || { echo "Usage: $(basename "$0") <config_file> <fil_file> <scan_out_dir>"; exit 1; }
load_config "$1"
FIL="$2"
SCAN_OUT="$3"
[ -f "$FIL" ] || log_error "Filterbank not found on $(hostname): $FIL"

# shellcheck disable=SC1090
source "$ENV_SCRIPT"
# shellcheck disable=SC1091
source "$AA_PATH/scripts/environment.sh"

FIL_BASE_NAME="$(basename "$FIL")"
OUT="$SCAN_OUT/output"
AA_OUT="$OUT/aa_ia_beam"
DM_SPLIT_OUT="$OUT/dm_split_results"
DM_FILT_OUT="$OUT/dm_filtered_results"
DM_SYNC_OUT="$OUT/dm_synchronized_results"
FOLD_OUT="$OUT/pulsarx_folded_profiles"
AI_OUT="$OUT/pics_classification"
POS_DIR="$AI_OUT/positive_candidates"
PDF_OUTPUT="$AI_OUT/positive_candidates_summary_report.pdf"
TIMING_LOG="$OUT/pipeline_timing.log"
STEPS_LOG="$OUT/steps.log"
WORKING_FILE="$OUT/aa_ia_beam.txt"

mkdir -p "$OUT"
# Wipe downstream products of any previous run (stale per-DM CSVs / .ar files would be picked up by globs)
rm -rf "$DM_SPLIT_OUT" "$DM_FILT_OUT" "$DM_SYNC_OUT" "$FOLD_OUT" "$AI_OUT"
echo "Step,Duration_Seconds,Status" > "$TIMING_LOG"
: > "$STEPS_LOG"

# AA input file: master template without its last line + this filterbank
head -n -1 "$AA_PATH/input_files/aa_master.txt" > "$WORKING_FILE"
printf "file %s\n" "$(realpath "$FIL")" >> "$WORKING_FILE"

# run_step <name> <command...>: time it, record it, stop the scan on failure.
# All output goes to STEPS_LOG; the screen gets "PROGRESS" lines live and the
# step's "SUMMARY" line on the done line. On failure: the last lines of its output.
run_step() {
    local name="$1"; shift
    local t0=$SECONDS st mins summary_file summary first_line
    summary_file=$(mktemp)
    echo "  $(date '+%H:%M:%S')  $name"
    echo "===== $(date '+%Y-%m-%d %H:%M:%S') $name" >> "$STEPS_LOG"
    first_line=$(( $(wc -l < "$STEPS_LOG") + 1 ))
    "$@" 2>&1 | tee -a "$STEPS_LOG" | awk -v sf="$summary_file" '
        /^PROGRESS / { sub(/^PROGRESS /, "              "); print; fflush(); next }
        /^SUMMARY /  { sub(/^SUMMARY /, ""); print > sf }'
    st=${PIPESTATUS[0]}
    echo "$name,$((SECONDS - t0)),$st" >> "$TIMING_LOG"
    mins=$(awk -v s=$((SECONDS - t0)) 'BEGIN{printf "%.1f", s/60}')
    summary=$(cat "$summary_file"); rm -f "$summary_file"
    if [ $st -ne 0 ]; then
        echo -e "${RED}[REMOTE ERROR]${NC} $name failed (exit $st) after $mins min on $(hostname). Its last output (full: $STEPS_LOG):"
        tail -n +"$first_line" "$STEPS_LOG" | tail -n 15 | sed 's/^/      /'
        exit 1
    fi
    echo "  $(date '+%H:%M:%S')  $name done in $mins min${summary:+ | $summary}"
}

# python3 -u: unbuffered, so progress lines appear live in screen and in the driver log
run_step Step_1_AA "$AA_PATH/scripts/astro-accelerate.sh" "$WORKING_FILE" "$SCAN_OUT"

run_step Step_2_and_3_Sifting_and_DM_Split python3 -u "$STEPS_DIR/process_data.py" \
    "$AA_OUT/global_periods.dat" "$DM_SPLIT_OUT" "$FIL_BASE_NAME" \
    "$LOW_TH" "$LOW_DM" "$LOW_FREQ" "$HIGH_FREQ" "$SORT_COL" "$ORDER_FLAG"

if ! ls "$DM_SPLIT_OUT"/*.csv > /dev/null 2>&1; then
    log_info "No candidates survived the cuts - nothing to filter/fold. Scan finished."
    exit 0
fi

# shellcheck disable=SC2086  # H_LIST is a space-separated list on purpose
run_step Step_4_IntraDM_Harmonic python3 -u "$STEPS_DIR/parallel_harmonic_filter_new.py" \
    --input_dir "$DM_SPLIT_OUT" --output_dir "$DM_FILT_OUT" \
    --f_tol_pct "$FREQ_TOL" --harmonics $H_LIST --threads "$H_THREADS" --debug

# shellcheck disable=SC2086
run_step Step_5_CrossDM_Harmonic python3 -u "$STEPS_DIR/process_harmonics_new.py" \
    --input_dir "$DM_FILT_OUT" --output_dir "$DM_SYNC_OUT" \
    --f_tol_pct "$FREQ_TOL" --harmonics $H_LIST

# Step 6: RFI mitigation not enabled yet (steps/rfi_dm_curve_new.py is ready, needs validation first)
echo "Step_6_RFI_Mitigation,0,0" >> "$TIMING_LOG"

run_step Step_7_PulsarX_Fold python3 -u "$STEPS_DIR/run_pulsarx_folding_new.py" \
    --csv "$DM_SYNC_OUT/final_pulsar_candidate_no_rfi.csv" --fil "$FIL" --outdir "$FOLD_OUT" \
    --templates "$FOLD_TEMPLATES_DIR" --image "$PULSARX_IMAGE" --cores "$FOLD_CORES" \
    --timeout "$FOLD_TIMEOUT_S" --max_fail_frac "$FOLD_MAX_FAIL_FRAC"

run_step Step_8_PICS_AI_Classification "$STEPS_DIR/pics_classifier_new.sh" -u "$STEPS_DIR/pics_classifier_new.py" \
    "$FOLD_OUT" "$AI_OUT" "$AI_THRESHOLD" "$PICS_MAX_FAIL_FRAC"

if ls "$POS_DIR"/*.png > /dev/null 2>&1; then
    run_step Step_9_Convert_To_PDF python3 -u "$STEPS_DIR/convert_to_pdf.py" "$POS_DIR" "$PDF_OUTPUT"
else
    log_info "No positive candidates. Skipping PDF."
    echo "Step_9_Convert_To_PDF,0,0" >> "$TIMING_LOG"
fi

log_success "Scan steps finished: $SCAN_OUT"
