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
    SESSION_PREFIX DATA_BASE_DIR COMMON_DIR SESSION_LIST STATUS_FILE COMPUTE_NODE
    ENV_SCRIPT AA_PATH FOLD_TEMPLATES_DIR PULSARX_IMAGE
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
        { if ($1!="") cur=$1; if (cur==s) l[$2]=$6 }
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
