import pandas as pd
import os
import sys
import time
import subprocess
import multiprocessing
import argparse
from functools import partial


def process_candidate(row_tuple, args):
    """Fold one candidate with psrfold_fil in docker. Returns (idx, ok, message)."""
    idx, row = row_tuple

    # Periodicity search: F0 = candidate frequency, F1 = 0, acc = 0.
    # S/N in the .cand file is a fixed placeholder (psrfold_fil recomputes it).
    f0_val = row['Frequency']
    dm = row['DM']
    f_dot_val = 0.0
    acc_val = 0.0
    snr = 100.0

    temp_cand = os.path.join(args.outdir, f"temp_{idx}.cand")
    with open(temp_cand, 'w') as f:
        f.write("#id dm acc F0 F1 S/N\n")
        f.write(f"1 {dm} {acc_val:.6f} {f0_val:.6f} {f_dot_val:.6e} {snr}\n")

    fil_dir = os.path.dirname(os.path.abspath(args.fil))
    fil_name = os.path.basename(args.fil)
    # Unique name so a timed-out container can be killed (killing the docker client does not stop it)
    container = f"iafold_{os.uname().nodename}_{os.getpid()}_{idx}_{int(time.time())}"

    cmd = [
        "docker", "run", "--rm", "--name", container,
        "-u", f"{os.getuid()}:{os.getgid()}",
        "-v", f"{args.outdir}:/work",
        "-v", f"{fil_dir}:/data",
        "-v", f"{args.templates}:/templates",
        "-w", "/work",
        args.image,
        "psrfold_fil", "-v",
        "--template", "/templates/default.ar",
        "--candfile", f"/work/temp_{idx}.cand",
        "--plotx", "-n", "64", "-b", "64", "--clfd", "2",
        "-f", f"/data/{fil_name}",
        "-o", f"folded_cand_{idx}"
    ]

    try:
        res = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                             timeout=args.timeout)
    except subprocess.TimeoutExpired as e:
        subprocess.run(["docker", "kill", container], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        write_fail_log(args, idx, cmd, e.output or b"", f"TIMEOUT after {args.timeout} s")
        return idx, False, "timeout"

    if res.returncode != 0:
        # Keep temp .cand and the full PulsarX output for inspection
        write_fail_log(args, idx, cmd, res.stdout, f"exit code {res.returncode}")
        return idx, False, f"exit {res.returncode}"

    os.remove(temp_cand)
    return idx, True, ""


def write_fail_log(args, idx, cmd, output, reason):
    log_dir = os.path.join(args.outdir, "failed_logs")
    os.makedirs(log_dir, exist_ok=True)
    with open(os.path.join(log_dir, f"fold_{idx}.log"), "wb") as f:
        f.write(f"REASON: {reason}\nCMD: {' '.join(cmd)}\n\n".encode())
        f.write(output if isinstance(output, bytes) else output.encode())


def fmt_min(seconds):
    return f"{seconds / 60:.1f} min"


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--csv", required=True)
    parser.add_argument("--fil", required=True)
    parser.add_argument("--outdir", required=True)
    parser.add_argument("--templates", required=True)
    parser.add_argument("--image", required=True, help="PulsarX docker image")
    parser.add_argument("--cores", type=int, required=True)
    parser.add_argument("--timeout", type=int, required=True, help="Seconds before one fold is killed")
    parser.add_argument("--max_fail_frac", type=float, required=True,
                        help="Exit non-zero if more than this fraction of folds fail")
    args = parser.parse_args()

    os.makedirs(args.outdir, exist_ok=True)

    df = pd.read_csv(args.csv)
    tasks = [(idx, row) for idx, row in df.iterrows()]
    total = len(tasks)

    print(f"--- Parallel Folding | candidates: {total} | cores: {args.cores} | "
          f"timeout/fold: {args.timeout} s ---", flush=True)
    if total == 0:
        print("No candidates to fold.", flush=True)
        print("SUMMARY no candidates to fold", flush=True)
        return

    # Progress every 10% and at least every 10 minutes ("PROGRESS" lines reach the driver log)
    report_every = max(1, total // 10)
    t0 = time.time()
    last_print = t0
    done = 0
    failed = []

    with multiprocessing.Pool(processes=args.cores) as pool:
        worker = partial(process_candidate, args=args)
        for idx, ok, msg in pool.imap_unordered(worker, tasks):
            done += 1
            if not ok:
                failed.append((idx, msg))
                print(f"  fold FAILED: candidate {idx} ({msg})", flush=True)
            now = time.time()
            if done % report_every == 0 or done == total or now - last_print > 600:
                elapsed = now - t0
                rate = done / elapsed if elapsed > 0 else 0.0
                eta = (total - done) / rate if rate > 0 else 0.0
                print(f"PROGRESS Folded {done}/{total} ({100 * done / total:.0f}%) | failed {len(failed)} | "
                      f"{rate:.2f} cand/s | elapsed {fmt_min(elapsed)} | ETA {fmt_min(eta)}", flush=True)
                last_print = now

    print(f"--- Folding finished: {total - len(failed)}/{total} ok, {len(failed)} failed, "
          f"{fmt_min(time.time() - t0)} ---", flush=True)
    print(f"SUMMARY {total - len(failed)}/{total} folded, {len(failed)} failed", flush=True)

    if failed:
        with open(os.path.join(args.outdir, "failed_candidates.txt"), "w") as f:
            for idx, msg in sorted(failed):
                f.write(f"{idx}\t{msg}\n")
        print(f"Failed candidates listed in {args.outdir}/failed_candidates.txt "
              f"(PulsarX output in failed_logs/)", flush=True)

    if len(failed) > args.max_fail_frac * total:
        print(f"ERROR: {len(failed)}/{total} folds failed "
              f"(> {args.max_fail_frac:.2%} allowed)", flush=True)
        sys.exit(1)


if __name__ == "__main__":
    main()
