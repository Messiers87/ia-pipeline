# IA pulsar search pipeline (ver1)

FFT periodicity search on SPOTLIGHT IA-beam filterbanks. Reads session dirs from the
common `gtac_session_dirs.txt`, writes per-scan `fft_ia` True/False into the common
`pulsar_search_status_file.txt`.

## Layout

```
run_ia.sh            driver: one worker per compute node (runs on the head node, inside screen)
ia_pipe.sh           one session on one node: loops over its scans (head node)
ia_scan_steps.sh     steps 1-9 for one scan             (compute node, called over ssh)
retry.sh             mark failed sessions/scans for retry (failures are never retried automatically)
import_old_log.sh    one-off: record sessions done by the old pipeline (see "Migration")
lib.sh               shared helpers, config loading/validation, skip rules
config/<cycle>.conf  everything that changes between runs (paths, node, cuts, limits)
steps/               the only copy of the step scripts + ubc_AI (PICS library and models)
runs/<cycle>/        run outputs, not in git:
                       scan_log.tsv           one row per scan (duration in hours); columns are
                                              space-padded, so `cat` shows them aligned
                       driver_<time>.log      full screen output of each run
```

Per-scan science products stay where they were: `<session>/Pulsar_IA_PipeData/<scan>/output/`.

## Run

```bash
screen -S ia51
cd /lustre_data/spotlight/data/pulsar_ia_pipe_ver1
./run_ia.sh config/cycle51.conf
```

- `COMPUTE_NODES` in the config lists the nodes (space-separated). Each node takes the next
  session in list order, one session per node at a time. Screen/driver-log lines are
  prefixed with `[node]`. To add a node: edit the config, restart the driver.
- The session list is read once at start (duplicates dropped); sessions appended later are
  picked up by the next run.
- Re-running is safe: done and failed work is skipped (see "Skip rules").
- Only one driver per config can run at a time (lock in `runs/<cycle>/driver.lock`).
  `ia_pipe.sh` (by hand) and `retry.sh` refuse to run while the driver holds it.
- Before any session starts, the driver checks every path, the compute nodes, docker and
  the PulsarX image, and stops with an error if something is missing.
- `xtract2fil` (sessions with `.raw.0` but no `.fil` files) runs on the head node from the
  full path `XTRACT2FIL` in the config, so it does not depend on the shell's PATH.

## Status files and skip rules

- **Common** `pulsar_search_status_file.txt`: shared by the 4 pipelines; tracks *whether* each
  pipeline produced results. This pipeline only ever sets `fft_ia=True`, after a scan succeeds.
- **Local** `runs/<cycle>/scan_log.tsv`: full history of this pipeline; latest row per scan is
  `SUCCESS`, `FAILURE` (with reason) or `RETRY`. Scan `-` = whole-session row (no data,
  missing dir, xtract2fil failed, status mismatch).

Both are read together (`lib.sh`), per scan:

| common fft_ia | latest local | state | action |
|---|---|---|---|
| True | SUCCESS | done | skip |
| False / no row | none or RETRY | todo | process |
| False / no row | FAILURE | failed | skip (**never auto-retried**) |
| True | not SUCCESS | mismatch | skip whole session, log FAILURE "status mismatch" |
| False / no row | SUCCESS | mismatch | skip whole session, log FAILURE "status mismatch" |

Retry failed work by hand (only failed items; done or mismatched ones are refused):

```bash
./retry.sh config/cycle51.conf <session_dir>              # all failed scans + failed session
./retry.sh config/cycle51.conf <session_dir> <scan_dir>   # one scan
```

A mismatch means the two files disagree; fix whichever is wrong by hand, then `retry.sh` the session.

## Test run (before using the real common files)

```bash
mkdir /lustre_data/spotlight/data/ia_test_common
# put a 1-2 session gtac_session_dirs.txt and a copy of pulsar_search_status_file.txt in it
cp config/cycle51.conf config/test51.conf     # set COMMON_DIR to the test dir
./run_ia.sh config/test51.conf                # writes runs/test51/, not runs/cycle51/
```

## Migration from the old pipeline (once, cycle 51)

Stop the old driver, then:

```bash
./import_old_log.sh config/cycle51.conf /path/to/script_ver1/IA_cycle51_log.tsv
```

Per scan of each old session, the result comes from its `pipeline_timing.log`: finished -> SUCCESS
row + `fft_ia=True`; failed or stopped part way -> FAILURE row (`retry.sh` to redo); no timing
log -> nothing written, `run_ia.sh` processes it. Old failed sessions without any scan results
get a session-level FAILURE row with the old reason. Safe to run twice (imported sessions are left alone).

## New cycle

```bash
cp config/cycle51.conf config/cycle52.conf    # edit SESSION_PREFIX (and anything else)
git add config/cycle52.conf && git commit -m "Add cycle52 config"
./run_ia.sh config/cycle52.conf
```

## One session by hand (only while the driver is not running)

```bash
./ia_pipe.sh config/cycle51.conf <session_dir> <compute_node>
```

## Debug one scan by hand (on the compute node)

```bash
bash ia_scan_steps.sh config/cycle51.conf <path/to/scan.fil> <path/to/output_dir>
```

## Steps

| # | Step | Script |
|---|------|--------|
| 1 | Astro-Accelerate FFT search (GPU) | `$AA_PATH/scripts/astro-accelerate.sh` |
| 2-3 | S/N, DM, frequency cuts; split by DM | `steps/process_data.py` |
| 4 | Harmonic filter within each DM | `steps/parallel_harmonic_filter_new.py` |
| 5 | Harmonic grouping across DMs | `steps/process_harmonics_new.py` |
| 6 | RFI rejection: **not enabled** (`steps/rfi_dm_curve_new.py` ready, needs validation) | — |
| 7 | PulsarX folding (docker) | `steps/run_pulsarx_folding_new.py` |
| 8 | PICS classification (Python 2) | `steps/pics_classifier_new.sh` + `.py` |
| 9 | PDF of positive candidates | `steps/convert_to_pdf.py` |

The driver log shows each step's start, a `done in X min | <counts>` line, and progress
every 10% for folding (`Folded N/M ... ETA`) and PICS (`Scoring i/total`). The full output of
every step of a scan is in `<scan>/output/steps.log`; when a step fails, its last lines are
also shown in the driver log. Step scripts mark lines for the driver log with `PROGRESS ` or
`SUMMARY ` at the start of the line; everything else stays in `steps.log`.
Failed folds are listed in
`pulsarx_folded_profiles/failed_candidates.txt` with PulsarX output in `failed_logs/`.
Step 8 writes all scores to `pics_classification/pics_scores.csv`.

## Versioning

The driver refuses to run outside a git checkout and writes the commit id
(`git describe --always --dirty`) at the top of every driver log. Commit before deploying;
tag what you run, e.g. `git tag v1.0-cycle51`.
