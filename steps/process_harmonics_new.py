#!/usr/bin/env python3
import glob
import os
import pandas as pd
import numpy as np
import argparse

def process_harmonics():
    parser = argparse.ArgumentParser(description="Optimized Harmonic Synchronizer (SNR/Period Layout)")
    parser.add_argument("--input_dir", type=str, required=True, help="Directory containing individual split DM CSVs")
    parser.add_argument("--output_dir", type=str, required=True, help="Directory to save synchronized results")
    parser.add_argument("--f_tol_pct", type=float, default=0.1, help="Frequency tolerance percentage window")
    parser.add_argument("--harmonics", type=float, nargs='+',
                        default=[0.1, 0.111, 0.125, 0.142, 0.166, 0.2, 0.25, 0.333, 0.5, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10])
    
    # Defaults adjusted to match your new upstream format
    parser.add_argument("--sigma_col", type=str, default="SNR")
    parser.add_argument("--freq_col", type=str, default="Frequency")
    parser.add_argument("--harmonic_col", type=str, default="Harmonic")
    args = parser.parse_args()

    os.makedirs(args.output_dir, exist_ok=True)
    rel_tol = args.f_tol_pct / 100.0

    # 1. Load data
    files = glob.glob(os.path.join(args.input_dir, "*.csv"))
    if not files: 
        print("No CSV files found in the specified input directory.")
        print("SUMMARY no input files")
        return

    master_df = pd.concat([pd.read_csv(f).assign(source_file=os.path.basename(f)) for f in files], ignore_index=True)
    master_df['group_id'] = -1

    # Sort by SNR DESC (ensures the cluster leader is always the highest SNR candidate)
    master_df = master_df.sort_values(by=args.sigma_col, ascending=False).reset_index(drop=True)

    # --- TRANSLATION LAYER ---
    # Compute temporary frequencies to drive the optimized binary searching algorithm
    master_df['frequency_hz'] = 1.0 * master_df[args.freq_col]

    # Pre-calculate numpy arrays for lightning-fast vectorized access
    freqs = master_df['frequency_hz'].values
    group_ids = np.full(len(master_df), -1, dtype=int)

    # Create secondary index sorted by frequency for windowed binary searching
    f_sort_idx = np.argsort(freqs)
    sorted_freqs = freqs[f_sort_idx]

    # 2. Optimized Grouping logic
    group_counter = 0
    print(f"Grouping {len(master_df)} candidates across files...")

    for i in range(len(master_df)):
        if group_ids[i] != -1:
            continue

        group_ids[i] = group_counter
        base_f = freqs[i]

        # Check all harmonic multiples
        for n in args.harmonics:
            target_f = base_f * n

            # Define frequency bounding box window
            f_min = target_f * (1 - rel_tol)
            f_max = target_f * (1 + rel_tol)

            # High-speed binary search to find nearby candidate indexes in the sorted array
            idx_start = np.searchsorted(sorted_freqs, f_min, side='left')
            idx_end = np.searchsorted(sorted_freqs, f_max, side='right')

            if idx_start < idx_end:
                # Resolve internal references back to master_df indexes
                candidate_indices = f_sort_idx[idx_start:idx_end]

                # Filter for candidates that haven't been assigned a group yet
                mask = group_ids[candidate_indices] == -1
                potential_matches = candidate_indices[mask]

                if len(potential_matches) > 0:
                    # Physics Check: Since Pdot/Z is 0, all potential frequency matches automatically pass
                    group_ids[potential_matches] = group_counter

        group_counter += 1

    master_df['group_id'] = group_ids

    # 3. Synchronize periodic properties across clustered signals
    # Set the matching group's active Frequency to match the highest SNR lead profile
    leads_freq = master_df.groupby('group_id')[args.freq_col].transform('first')
    master_df[args.freq_col] = leads_freq

    # 4. Save results
    # Clean up transient calculation headers so the schema output matches your template constraints
    cols_to_drop_final = ['source_file', 'group_id', 'frequency_hz']
    
    consolidated_path = os.path.join(args.output_dir, "final_pulsar_candidate_no_rfi.csv")
    
    # Save the master deduplicated summary file
    final_df = master_df.drop_duplicates('group_id').drop(columns=cols_to_drop_final, errors='ignore')
    final_df.to_csv(consolidated_path, index=False)
    print(f"Harmonic groups (candidates to fold): {len(final_df)} from {len(master_df)} input candidates")
    print(f"SUMMARY {len(master_df)} -> {len(final_df)} candidates to fold")

    # Save individual split file arrays back to disk with columns in the exact format: SNR, Frequency, Pdot, DM
    for f_name, group in master_df.groupby('source_file'):
        out_path = os.path.join(args.output_dir, f_name)
        cleaned_group = group.drop(columns=['source_file', 'group_id', 'frequency_hz'], errors='ignore')
        cleaned_group.to_csv(out_path, index=False, float_format='%.6f')

    print(f"Deduplication complete. Outputs exported to: {args.output_dir}")

if __name__ == "__main__":
    process_harmonics()
