# IA pulsar search pipeline (ver1)

FFT periodicity search on SPOTLIGHT IA-beam filterbanks. Reads session dirs from the
common `gtac_session_dirs.txt`, writes per-scan `fft_ia` True/False into the common
`pulsar_search_status_file.txt`.

## Layout

```
run_ia.sh            driver: loops over sessions        (runs on the head node, inside screen)
ia_pipe.sh           one session: loops over its scans  (head node)
ia_scan_steps.sh     steps 1-9 for one scan             (compute node, called over ssh)
retry.sh             mark failed sessions/scans for retry (failures are never retried automatically)
lib.sh               shared helpers, config loading/validation, skip rules
config/<cycle>.conf  everything that changes between runs (paths, node, cuts, limits)
steps/               the only copy of the step scripts + ubc_AI (PICS library and models)
runs/<cycle>/        run outputs, not in git:
                       scan_log.tsv           one row per scan (duration in hours)
                       driver_<time>.log      full screen output of each run
```

Per-scan science products stay where they were: `<session>/Pulsar_IA_PipeData/<scan>/output/`.

## Run

```bash
screen -S ia51
cd /lustre_data/spotlight/data/pulsar_ia_pipe_ver1
./run_ia.sh config/cycle51.conf
```

- Re-running is safe: done and failed work is skipped (see "Skip rules").
- Only one driver per config can run at a time (lock in `runs/<cycle>/driver.lock`).
  `ia_pipe.sh` (by hand) and `retry.sh` refuse to run while the driver holds it.
- Before any session starts, the driver checks every path, the compute node, docker and
  the PulsarX image, and stops with an error if something is missing.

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

## New cycle

```bash
cp config/cycle51.conf config/cycle52.conf    # edit SESSION_PREFIX (and anything else)
git add config/cycle52.conf && git commit -m "Add cycle52 config"
./run_ia.sh config/cycle52.conf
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

Step 7 prints `Folded N/M (...) | ETA ...` lines; failed folds are listed in
`pulsarx_folded_profiles/failed_candidates.txt` with PulsarX output in `failed_logs/`.
Step 8 writes all scores to `pics_classification/pics_scores.csv`.

## Versioning

The driver refuses to run outside a git checkout and writes the commit id
(`git describe --always --dirty`) at the top of every driver log. Commit before deploying;
tag what you run, e.g. `git tag v1.0-cycle51`.
