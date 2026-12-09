#!/usr/bin/env python3
import os
import sys
import struct
import argparse
import numpy as np
import pandas as pd

def process_binary_data(input_file, output_dir, file_base_name, lower_snr, low_dm, low_freq, high_freq, sort_col, order_flag):
    """
    Reads Astro-Accelerate binary output files, filters/sorts data, 
    reorders columns to (DM, Frequency, SNR, Harmonic), and splits by DM.
    Defaults to sorting by SNR if an invalid sort column is provided.
    """
    if not os.path.exists(input_file):
        print(f"Error: Input file '{input_file}' does not exist.")
        sys.exit(1)

    if os.path.getsize(input_file) == 0:
        os.makedirs(output_dir, exist_ok=True)
        with open(os.path.join(output_dir, "information.txt"), "w") as f:
            f.write("No valid data found in the input directory.")
        print("Warning: Input file is empty. Information note saved.")
        print("SUMMARY AA produced no candidates")
        return

    # Astro-Accelerate native binary layout: 4 floats per row
    data_format = "4f"

    print(f"Reading binary data from: {input_file}...")
    with open(input_file, "rb") as f:
        binary = f.read()

    # Unpack binary data natively into a NumPy matrix
    try:
        all_data = np.array(list(struct.iter_unpack(data_format, binary)), dtype=float)
        all_reshaped_data = all_data.reshape(-1, 4)
    except struct.error as e:
        print(f"Error parsing binary file: {e}.")
        sys.exit(1)

    # Load using Astro-Accelerate's native column order
    df = pd.DataFrame(all_reshaped_data, columns=['DM', 'Frequency', 'SNR', 'Harmonic'])
    n_all = len(df)

    # Filter rows based on native SNR column >= lower_snr threshold
    df = df[df['SNR'] >= lower_snr].reset_index(drop=True)
    df = df[df['Frequency'] >= low_freq].reset_index(drop=True)
    df = df[df['Frequency'] <= high_freq].reset_index(drop=True)
    df = df[df['DM'] >= low_dm].reset_index(drop=True)

    if df.empty:
        print(f"No candidates found matching the SNR threshold of >= {lower_snr}")
        print(f"SUMMARY {n_all} -> 0 candidates after the cuts")
        return

    # --- SORTING ROUTINE ---
    # Map sorting integer index safely to native columns
    sort_mapping = {
        1: 'DM',
        2: 'Frequency',
        3: 'SNR',
        4: 'Harmonic'
    }
    # Default to 'SNR' if the input index is missing or out of bounds
    target_sort_col = sort_mapping.get(sort_col, 'SNR')

    # Sort dataset (order_flag: 0 for Ascending, 1 for Descending)
    ascending_flag = True if order_flag == 0 else False
    df = df.sort_values(by=target_sort_col, ascending=ascending_flag).reset_index(drop=True)

    # --- REORDER SCHEMA LAYER ---
    # Rearrange columns into your desired layout for the final output files
    #desired_output_order = ['SNR', 'Frequency', 'Harmonic', 'DM']

    #df = df[desired_output_order]

    # --- COMPARTMENTALIZE BY DISTINCT DM VALUES ---
    # Rounding DM to 2 decimal places to cluster files together
    df['DM_round'] = np.round(df['DM'], 2)
    unique_dms = df['DM_round'].unique()
    os.makedirs(output_dir, exist_ok=True)

    for dm in unique_dms:
        dm_mask = df['DM_round'] == dm
        # Drop the rounding helper column before saving
        dm_isolated_df = df[dm_mask].drop(columns=['DM_round'])

        # Establish file naming conventions
        clean_name = file_base_name.replace(".fil", "")
        new_file_name = f"{clean_name}_DM{dm:.2f}.csv"
        new_file_path = os.path.join(output_dir, new_file_name)

        # Save to CSV with the exact requested order: SNR, Frequency, Pdot, DM
        dm_isolated_df.to_csv(new_file_path, index=False, float_format="%.6f")
        print(f"Saved {dm_isolated_df.shape[0]} rows to {new_file_path}")

    print("Data processing and custom schema reordering complete.")
    print(f"SUMMARY {n_all} -> {len(df)} candidates after the cuts, in {len(unique_dms)} DM files")

if __name__ == "__main__":
    parser = argparse.ArgumentParser(description="Process and reorder Astro-Accelerate binary results.")
    parser.add_argument("input_file", help="Path to the binary file")
    parser.add_argument("output_dir", help="Directory where DM split outputs should go")
    parser.add_argument("file_base_name", help="Base name of processing file")
    parser.add_argument("lower_snr", type=float, help="Lower SNR limit threshold filter")
    parser.add_argument("low_dm", type=float, help="Lower DM limit threshold filter")
    parser.add_argument("low_freq", type=float, help="Lower Frequency limit threshold filter")
    parser.add_argument("high_freq", type=float, help="Higher Frequency limit threshold filter")
    parser.add_argument("sort_col", type=int, help="Column index to sort (1:DM, 2:Frequency, 3:SNR, 4:Harmonic [Default])")
    parser.add_argument("order_flag", type=int, help="Order mapping (0: asc, 1: desc)")

    args = parser.parse_args()

    process_binary_data(
        args.input_file,
        args.output_dir,
        args.file_base_name,
        args.lower_snr,
        args.low_dm, 
        args.low_freq, 
        args.high_freq,
        args.sort_col,
        args.order_flag
    )
