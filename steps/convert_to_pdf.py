import matplotlib.pyplot as plt
from matplotlib.backends.backend_pdf import PdfPages
import glob
import os
import re

def natural_sort_key(s):
    return [int(text) if text.isdigit() else text.lower() for text in re.split('([0-9]+)', s)]

def generate_pdf(input_dir, output_pdf):
    # Find all png files
    png_files = sorted(glob.glob(os.path.join(input_dir, "*.png")), key=natural_sort_key)
    
    if not png_files:
        print(f"No PNG files found in {input_dir}")
        return

    # Use PdfPages to create a multi-page PDF
    n_ok = 0
    with PdfPages(output_pdf) as pdf:
        for f in png_files:
            try:
                # Create a blank figure
                fig = plt.figure(figsize=(8.5, 11))
                # Read the image
                img = plt.imread(f)
                # Plot the image (suppress axes)
                plt.imshow(img)
                plt.axis('off')
                # Save as page
                pdf.savefig(fig)
                plt.close(fig)
                print(f"Added {os.path.basename(f)} to PDF")
                n_ok += 1
            except Exception as e:
                print(f"Could not add {f}: {e}")
    print(f"SUMMARY {n_ok}/{len(png_files)} positive candidates in {os.path.basename(output_pdf)}")

if __name__ == "__main__":
    import sys
    # Usage: python create_pdf.py <directory> <output_file>
    generate_pdf(sys.argv[1], sys.argv[2])
