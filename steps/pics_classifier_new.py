#!/usr/bin/env /lustre_archive/apps/tdsoft/conda/envs/py2_env/bin/python
# -*- coding: utf-8 -*-

import os
import sys

# ==================================================================
# STEP 1: FORCE CLUSTER ENVIRONMENT PATHS (Jyotirmoy's Environment)
# ==================================================================
os.environ["PYTHONNOUSERSITE"] = "1"

# Load the exact PYTHONPATH paths supplied by Jyotirmoy
current_pythonpath = os.environ.get("PYTHONPATH", "")
os.environ["PYTHONPATH"] = (
    "/lustre_archive/apps/tdsoft/psrchive_shared/site-packages:"
    "/lustre_archive/apps/tdsoft/usr/src/presto_old/lib/python"
    + (":" + current_pythonpath if current_pythonpath else "")
)

# Load the exact LD_LIBRARY_PATH dependencies supplied by Jyotirmoy
current_ldpath = os.environ.get("LD_LIBRARY_PATH", "")
os.environ["LD_LIBRARY_PATH"] = (
    "/lustre_archive/apps/miniconda3/envs/rutvik-anuga/lib:"
    "/lustre_archive/apps/tdsoft/psrchive_shared/lib"
    + (":" + current_ldpath if current_ldpath else "")
)

# Explicitly set the compiler flags from the py2_env
os.environ["CC"] = "/lustre_archive/apps/tdsoft/conda/envs/py2_env/bin/x86_64-conda-linux-gnu-gcc"
os.environ["CXX"] = "/lustre_archive/apps/tdsoft/conda/envs/py2_env/bin/x86_64-conda-linux-gnu-g++"

# Enforce these path inclusions inside the running Python 2 process execution stack
sys.path.insert(0, "/lustre_archive/apps/tdsoft/psrchive_shared/site-packages")
sys.path.insert(1, "/lustre_archive/apps/tdsoft/usr/src/presto_old/lib/python")

# ==================================================================
# STEP 2: INJECT THE ubc_AI DIRECTORY PATH
# ==================================================================
# ubc_AI/ sits next to this script (pipeline steps/ directory)
AI_LIB_PARENT = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(2, AI_LIB_PARENT)

# ==================================================================
# STEP 3: IMPORTS (Safe from path collision issues)
# ==================================================================
import glob
import time
import shutil
import argparse
import cPickle

# Import the custom pulsar packages now that paths are guaranteed
import ubc_AI
from ubc_AI.data import pfdreader

def main():
    parser = argparse.ArgumentParser(description="PICS Classifier (Simplified & Pipeline Ready)")
    parser.add_argument("input_dir", help="Directory containing .ar files")
    parser.add_argument("output_dir", help="Directory to save sorted candidates")
    parser.add_argument("threshold", type=float, help="AI probability threshold")
    parser.add_argument("max_fail_frac", type=float, help="Exit non-zero if more than this fraction of scorings fail")
    args = parser.parse_args()

    # 1. Setup sandbox directories
    pos_dir = os.path.join(args.output_dir, "positive_candidates")
    neg_dir = os.path.join(args.output_dir, "negative_candidates")
    for d in [pos_dir, neg_dir]:
        if not os.path.exists(d):
            os.makedirs(d)

    # 2. Load the PICS machine learning model safely
    model_path = os.path.join(os.path.dirname(ubc_AI.__file__), "trained_AI", "clfl2_HTRU_2.pkl")
    with open(model_path, "rb") as f:
        clf = cPickle.load(f)

    # 3. Discover target data files
    ar_files = sorted(glob.glob(os.path.join(args.input_dir, "*.ar")))

    if not ar_files:
        print "Warning: No .ar files found inside %s" % args.input_dir
        print "SUMMARY no folded candidates to score"
        return

    total = len(ar_files)
    report_every = max(1, total // 10)   # "PROGRESS" every 10% (reaches the driver log)
    t0 = time.time()
    n_failed = 0
    n_pos = 0
    print "--- PICS | %d folded candidates | threshold %.2f ---" % (total, args.threshold)
    sys.stdout.flush()
    scores_path = os.path.join(args.output_dir, "pics_scores.csv")
    scores_file = open(scores_path, "w")
    scores_file.write("candidate,score\n")

    # 4. Process and sort files robustly
    for i, ar_file in enumerate(ar_files, 1):
        if i % report_every == 0 or i == total:
            elapsed = time.time() - t0
            eta = elapsed / i * (total - i)
            print "PROGRESS Scoring %d/%d (%.0f%%) | positive %d | failed %d | elapsed %.1f min | ETA %.1f min" % (
                i, total, 100.0 * i / total, n_pos, n_failed, elapsed / 60, eta / 60)
            sys.stdout.flush()
        try:
            ar_data = pfdreader(ar_file)
            score = clf.report_score([ar_data])[0]
        except Exception as e:
            sys.stderr.write("CRITICAL: Scoring failed for %s (%s)\n" % (os.path.basename(ar_file), str(e)))
            n_failed += 1
            continue

        scores_file.write("%s,%.6f\n" % (os.path.basename(ar_file), score))

        # Determine destination folder
        if score >= args.threshold:
            target_dir = pos_dir
            n_pos += 1
        else:
            target_dir = neg_dir

        # Copy the original .ar file
        shutil.copy2(ar_file, os.path.join(target_dir, os.path.basename(ar_file)))

        # Dynamically search and copy corresponding diagnostic PNG if it exists
        base_name = os.path.splitext(ar_file)[0]
        png_file = base_name + ".png"

        if os.path.exists(png_file):
            shutil.copy2(png_file, os.path.join(target_dir, os.path.basename(png_file)))
        else:
            print "Warning: Matching image not found for candidate %s" % os.path.basename(ar_file)


    scores_file.close()
    print "Scores written to %s" % scores_path
    print "--- PICS finished: %d scored, %d positive, %d failed ---" % (total - n_failed, n_pos, n_failed)
    print "SUMMARY %d scored, %d positive (score >= %.2f), %d failed" % (total - n_failed, n_pos, args.threshold, n_failed)
    if n_failed > args.max_fail_frac * total:
        sys.stderr.write("ERROR: %d/%d scorings failed (> %.2f%% allowed)\n" % (n_failed, total, 100 * args.max_fail_frac))
        sys.exit(1)

if __name__ == "__main__":
    main()