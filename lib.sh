#!/bin/bash
# Shared helpers, sourced by run_ia.sh, ia_pipe.sh and ia_scan_steps.sh.

PIPE_ROOT="$(dirname "$(realpath "${BASH_SOURCE[0]}")")"
STEPS_DIR="$PIPE_ROOT/steps"

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[0;33m'; BLUE='\033[0;34m'; NC='\033[0m'
log_info()    { echo -e "${BLUE}[INFO]${NC} $1"; }
log_success() { echo -e "${GREEN}[SUCCESS]${NC} $1"; }
log_warn()    { echo -e "${YELLOW}[WARN]${NC} $1"; }
log_error()   { echo -e "${RED}[ERROR]${NC} $1" >&2; exit 1; }

REQUIRED_CONFIG_VARS=(
    SESSION_PREFIX DATA_BASE_DIR COMMON_DIR SESSION_LIST STATUS_FILE COMPUTE_NODES
    ENV_SCRIPT AA_PATH FOLD_TEMPLATES_DIR PULSARX_IMAGE XTRACT2FIL
    LOW_TH LOW_DM LOW_FREQ HIGH_FREQ SORT_COL ORDER_FLAG
    H_THREADS FREQ_TOL H_LIST
    FOLD_CORES FOLD_TIMEOUT_S FOLD_MAX_FAIL_FRAC
    AI_THRESHOLD PICS_MAX_FAIL_FRAC
)

# load_config <config_file>: source it, check every required variable and the numeric cuts.
load_config() {
    [ -f "$1" ] || log_error "Config file not found: $1"
    CONFIG_FILE="$(realpath "$1")"
    CONFIG_NAME="$(basename "$CONFIG_FILE" .conf)"
    # shellcheck disable=SC1090
    source "$CONFIG_FILE"
    local v
    for v in "${REQUIRED_CONFIG_VARS[@]}"; do
        [ -n "${!v}" ] || log_error "Config $CONFIG_FILE: $v is not set."
    done
    local is_num='^[0-9]*\.?[0-9]+([eE][-+]?[0-9]+)?$'
    for v in LOW_TH LOW_DM LOW_FREQ HIGH_FREQ AI_THRESHOLD FOLD_MAX_FAIL_FRAC PICS_MAX_FAIL_FRAC FREQ_TOL; do
        [[ "${!v}" =~ $is_num ]] || log_error "Config: $v must be a non-negative number (got '${!v}')."
    done
    for v in SORT_COL ORDER_FLAG H_THREADS FOLD_CORES FOLD_TIMEOUT_S; do
        [[ "${!v}" =~ ^[0-9]+$ ]] || log_error "Config: $v must be a non-negative integer (got '${!v}')."
    done
    awk -v a="$LOW_FREQ" -v b="$HIGH_FREQ" 'BEGIN{exit !(a>0 && a<b)}' \
        || log_error "Config: need 0 < LOW_FREQ ($LOW_FREQ) < HIGH_FREQ ($HIGH_FREQ)."
    [ -z "$(tr ' ' '\n' <<< "$COMPUTE_NODES" | sed '/^$/d' | sort | uniq -d)" ] \
        || log_error "Config: COMPUTE_NODES lists a node twice ('$COMPUTE_NODES')."
    RUN_DIR="$PIPE_ROOT/runs/$CONFIG_NAME"
    RUN_LOG="$RUN_DIR/scan_log.tsv"
}

# scan_name <fil_path>: X.fil -> X, X.raw.fil -> X (scan_dir as written in the status file)
scan_name() {
    local n
    n="$(basename "$1" .fil)"
    echo "${n%.raw}"
}

hours() { awk -v s="$1" 'BEGIN{printf "%.2f", s/3600}'; }

# list_fil <IABeamData dir>: the scan filterbanks (one per scan), sorted
list_fil() { find "$1" -maxdepth 1 -type f -name "*.fil" ! -name "*.down.fil" | sort; }

# scan_log.tsv row format: tab-separated, and every column except the last is padded with
# spaces to a fixed width so that `cat` shows aligned columns. Readers strip the padding
# (awk: sub(/ +$/, "", field)). A longer value only shifts its own row.
LOG_FMT='%-25s\t%-31s\t%-19s\t%-19s\t%-11s\t%-7s\t%s\n'

# init_run_log: create RUN_DIR and the scan_log.tsv header (once)
init_run_log() {
    mkdir -p "$RUN_DIR"
    # shellcheck disable=SC2059
    [ -s "$RUN_LOG" ] || printf "$LOG_FMT" session_dir scan_dir start_time end_time duration_hr status reason > "$RUN_LOG"
}

# log_row <session> <scan> <start> <end> <seconds> <status> <reason>
# Appends one row to RUN_LOG. Several nodes write at the same time, so: under a lock, and
# session_dir is written only when it differs from the session of the row above
# (blank = same session as above). Scan "-" = session-level row.
log_row() {
    (
        flock 7 || exit 1
        local above col
        above=$(awk -F'\t' '{ sub(/ +$/, "", $1) } NR>1 && $1!="" {s=$1} END {print s}' "$RUN_LOG")
        col="$1"; [ "$1" = "$above" ] && col=""
        # shellcheck disable=SC2059
        printf "$LOG_FMT" "$col" "$2" "$3" "$4" "$(hours "$5")" "$6" "${7//$'\t'/ }" >> "$RUN_LOG"
    ) 7> "$RUN_LOG.lock" || log_error "Failed to write a row to $RUN_LOG"
}

# set_fft_ia_true <session> <scan>
# Sets column 4 (fft_ia) of the matching row of the common STATUS_FILE to True, or appends a row.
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

# ------------------------------------------------------------------
# Skip decisions use BOTH files and they must agree:
#   common STATUS_FILE, column 4 fft_ia: True only after a successful IA run
#   local RUN_LOG (scan_log.tsv):         latest status per scan: SUCCESS | FAILURE | RETRY
# ------------------------------------------------------------------

# status_table <session>: one line per scan known for the session in either file:
#   <scan> TAB <common fft_ia: True|False|none> TAB <latest local status: SUCCESS|FAILURE|RETRY|none>
# Local rows with a blank session_dir belong to the session written above them.
# Scan "-" is the session-level row (session failed before any scan, or status mismatch).
status_table() {
    awk -F'\t' -v s="$1" '
        FNR==NR { if ($1==s && NF==6) c[$2]=$4; next }
        FNR==1  { next }
        { sub(/ +$/, "", $1); sub(/ +$/, "", $2); sub(/ +$/, "", $6)   # strip column padding
          if ($1!="") cur=$1; if (cur==s) l[$2]=$6 }
        END {
            for (k in c) seen[k]=1
            for (k in l) seen[k]=1
            for (k in seen) print k "\t" ((k in c) ? c[k] : "none") "\t" ((k in l) ? l[k] : "none")
        }
    ' "$STATUS_FILE" "$RUN_LOG"
}

# scan_state <common> <local>: done | todo | failed | mismatch (<details>)
scan_state() {
    if [ "$1" = True ]; then
        if [ "$2" = SUCCESS ]; then echo done; else echo "mismatch (common fft_ia=True, local=$2)"; fi
    else
        case "$2" in
            SUCCESS) echo "mismatch (local=SUCCESS, common fft_ia=$1)" ;;
            FAILURE) echo failed ;;
            RETRY|none) echo todo ;;
            *) echo "mismatch (unknown local status '$2')" ;;
        esac
    fi
}

# session_decision <session>: process | skip-finished | skip-failed | mismatch <details>
#   skip-failed:   the session itself failed earlier (no data, missing dir, mismatch, ...): no auto retry
#   mismatch:      at least one scan disagrees between the two files
#   process:       new session, or at least one scan still to do
#   skip-finished: every known scan is done or failed earlier
session_decision() {
    local scan c l st n=0 n_todo=0 session_failed=0 mism=()
    while IFS=$'\t' read -r scan c l; do
        st=$(scan_state "$c" "$l")
        if [ "$scan" = "-" ]; then
            [ "$st" = failed ] && session_failed=1
            continue
        fi
        n=$((n+1))
        case "$st" in
            todo)      n_todo=$((n_todo+1)) ;;
            mismatch*) mism+=("$scan ${st#mismatch }") ;;
        esac
    done < <(status_table "$1")

    if [ $session_failed -eq 1 ]; then echo skip-failed
    elif [ ${#mism[@]} -gt 0 ]; then echo "mismatch $(IFS=';'; echo "${mism[*]}")"
    elif [ $n -eq 0 ] || [ $n_todo -gt 0 ]; then echo process
    else echo skip-finished
    fi
}
