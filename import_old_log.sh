#!/bin/bash
# ==================================================================
# One-off migration: record sessions already processed by the OLD pipeline
# (script_ver1, log IA_cycle51_log.tsv: one row per session) in runs/<config>/scan_log.tsv
# and the common STATUS_FILE, so run_ia.sh does not process them again.
#   ./import_old_log.sh <config_file> <old_log.tsv>
# Stop the old driver first. The old log only has one row per session, so each scan's
# result is read from its <session>/Pulsar_IA_PipeData/<scan>/output/pipeline_timing.log:
#   SUCCESS  no step failed and the scan finished (Step 9 recorded, or no candidates
#            survived the cuts) -> SUCCESS row + fft_ia=True
#   FAILURE  a step failed or the scan stopped part way -> FAILURE row (./retry.sh to redo)
#   no timing log -> nothing written; run_ia.sh will process that scan
# The old log has times per session only: the session's start time goes on its first scan
# row, its end time on its last scan row, "-" in between. Per-scan duration_hr comes from
# the timing log. An old FAILURE session without any scan results (no data, xtract2fil
# failed) gets a session-level FAILURE row with the old reason, times and duration.
# Sessions already in scan_log.tsv are left alone.
# ==================================================================
source "$(dirname "$(realpath "$0")")/lib.sh"

[ $# -eq 2 ] || { echo "Usage: $(basename "$0") <config_file> <old_log.tsv>"; exit 1; }
load_config "$1"
OLD_LOG="$2"

[ -f "$OLD_LOG" ]     || log_error "Old log not found: $OLD_LOG"
[ -f "$STATUS_FILE" ] || log_error "Status file does not exist: $STATUS_FILE"
[ "$(head -n 1 "$OLD_LOG" | tr -d '\r')" = "$(printf 'obs_dir\tstart_time\tend_time\tduration_s\tstatus\treason')" ] \
    || log_error "Unexpected header in $OLD_LOG (expected: obs_dir start_time end_time duration_s status reason)"

mkdir -p "$RUN_DIR"
exec 8> "$RUN_DIR/driver.lock"
flock -n 8 || log_error "run_ia.sh is running with this config; import before starting it."
init_run_log

# in_run_log <session>: true if the session already has a row in RUN_LOG
in_run_log() {
    awk -F'\t' -v s="$1" 'NR>1 { sub(/ +$/, "", $1); if ($1!="") cur=$1; if (cur==s) { found=1; exit } } END { exit !found }' "$RUN_LOG"
}

# scan_result <timing_log> <no_candidates 0|1>: "SUCCESS <secs> -" or "FAILURE <secs> <reason>"
scan_result() {
    awk -F, -v nocand="$2" '
        NR>1 { secs+=$2; last=$1; if ($3!=0 && bad=="") bad=$1 }
        END {
            if (bad!="") print "FAILURE", secs+0, "imported: " bad " failed"
            else if (last=="Step_9_Convert_To_PDF" || (last=="Step_2_and_3_Sifting_and_DM_Split" && nocand))
                print "SUCCESS", secs+0, "imported from old log"
            else print "FAILURE", secs+0, "imported: stopped after " (last=="" ? "no step" : last)
        }' "$1"
}

N_SESSIONS=0; N_SKIP=0; N_OK=0; N_FAIL=0; N_LEFT=0

# Latest row per session of the old log, in first-seen order, colour codes removed
while IFS=$'\t' read -r S OLD_START OLD_END OLD_SECS OLD_STATUS OLD_REASON; do
    N_SESSIONS=$((N_SESSIONS+1))
    if in_run_log "$S"; then
        log_info "$S: already in $RUN_LOG -> left alone"
        N_SKIP=$((N_SKIP+1)); continue
    fi

    # Judge every scan first: the old log only has the session's start and end time,
    # which go on the first and the last scan row (scans ran in this sorted order).
    SCANS=(); RESULTS=()
    IA_DIR="$DATA_BASE_DIR/$S/IABeamData"
    if [ -d "$IA_DIR" ]; then
        while IFS= read -r FIL; do
            SCAN="$(scan_name "$FIL")"
            # The old pipeline named the output dir after the .fil without ".fil" (X.raw.fil -> X.raw)
            OUT="$DATA_BASE_DIR/$S/Pulsar_IA_PipeData/$(basename "$FIL" .fil)/output"
            if [ ! -f "$OUT/pipeline_timing.log" ]; then
                log_warn "$S / $SCAN: no pipeline_timing.log -> not imported, run_ia.sh will process it"
                N_LEFT=$((N_LEFT+1)); continue
            fi
            NOCAND=1; ls "$OUT/dm_split_results/"*.csv > /dev/null 2>&1 && NOCAND=0
            SCANS+=("$SCAN")
            RESULTS+=("$(scan_result "$OUT/pipeline_timing.log" "$NOCAND")")
        done < <(list_fil "$IA_DIR")
    fi

    LAST=$(( ${#SCANS[@]} - 1 ))
    for i in "${!SCANS[@]}"; do
        read -r RES SECS REASON <<< "${RESULTS[$i]}"
        T_START=-; T_END=-
        [ "$i" -eq 0 ]       && T_START="$OLD_START"
        [ "$i" -eq "$LAST" ] && T_END="$OLD_END"
        log_row "$S" "${SCANS[$i]}" "$T_START" "$T_END" "$SECS" "$RES" "$REASON"
        if [ "$RES" = SUCCESS ]; then
            set_fft_ia_true "$S" "${SCANS[$i]}"
            N_OK=$((N_OK+1))
        else
            log_warn "$S / ${SCANS[$i]}: $REASON"
            N_FAIL=$((N_FAIL+1))
        fi
    done

    if [ ${#SCANS[@]} -eq 0 ]; then
        if [ "$OLD_STATUS" = FAILURE ]; then
            log_row "$S" - "$OLD_START" "$OLD_END" "$OLD_SECS" FAILURE "imported: $OLD_REASON"
            log_warn "$S: session failed in the old pipeline: $OLD_REASON"
        else
            log_warn "$S: old log says $OLD_STATUS but no scan results found -> run_ia.sh will process it"
        fi
    fi
done < <(awk -F'\t' -v OFS='\t' -v p="$SESSION_PREFIX" '
    NR>1 && index($1, p)==1 {
        r=$6; gsub(/\033\[[0-9;]*m/, "", r)
        if (!($1 in row)) order[++n]=$1
        row[$1]=$2 OFS $3 OFS $4 OFS $5 OFS r
    }
    END { for (i=1; i<=n; i++) print order[i], row[order[i]] }' "$OLD_LOG")

echo "============================================================"
echo "Old sessions read: $N_SESSIONS (already imported, left alone: $N_SKIP)"
echo "Scans imported:    SUCCESS $N_OK (fft_ia=True), FAILURE $N_FAIL"
echo "Scans left for run_ia.sh (no timing log): $N_LEFT"
echo "Run log: $RUN_LOG"
echo "============================================================"
