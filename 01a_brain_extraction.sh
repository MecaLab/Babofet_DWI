#!/bin/bash
set -e -u -o pipefail
# ==============================================================================
# STEP 1a: BRAIN MASKS OF THE PREPROCESSED STACKS
# ==============================================================================
#
# For each stack preprocessed by step 1, this script:
#   1. extracts a brain mask from the corrected mean b=0 (nnU-Net);
#   2. dilates it (3D, then 2D);
#   3. writes the mean b=0 and b=1000 masked with the 3D-dilated mask.
#
# ==============================================================================
source config/config.sh

# Look in OUTPUT_DIR for the stacks preprocessed by step 1
detected_stacks=( $(ls "${OUTPUT_DIR}"/${SUBJECT_ID}_${SESSION_ID}_*run-*_final_b1000.nii.gz 2>/dev/null | sort || true) )
if [ "${#detected_stacks[@]}" -eq 0 ]; then
    echo "ERROR: no preprocessed stack ${SUBJECT_ID}_${SESSION_ID}_*run-*_final_b1000.nii.gz in ${OUTPUT_DIR}" >&2
    exit 1
fi

for file_path in "${detected_stacks[@]}"; do
    filename=$(basename "$file_path" .nii.gz)          # e.g., sub-01_ses-01_dir-AP_run-01_final_b1000
    basename=${filename%_final_b1000}                  # e.g., sub-01_ses-01_dir-AP_run-01

    echo "Processing Acquisition: ${basename}"

    # extract new mask on the motion corrected data (conda env activated by 00_run_pipeline.sh)

    BRAIN_MASK="$OUTPUT_DIR/${basename}_brain_mask_eddycorr.nii.gz"

    python3 scripts/nnunet_brainmask.py \
        -i "$OUTPUT_DIR/${basename}_final_b0.nii.gz" \
        -o "$BRAIN_MASK" \
        --device "cpu"

    # cp $BRAIN_MASK "${DERIVATIVES_DIR}/svrtk/${SUBJECT_ID}/${SESSION_ID}/dwi/${basename}_desc-brain_mask.nii.gz"

    DILATED_BRAIN_MASK="$OUTPUT_DIR/${basename}_brain_mask_eddycorr_dilated.nii.gz"
    DILATED2_BRAIN_MASK="$OUTPUT_DIR/${basename}_brain_mask_eddycorr_dilated2.nii.gz"
    fslmaths "${BRAIN_MASK}" -kernel 3D -dilM "${DILATED_BRAIN_MASK}"
    fslmaths "${DILATED_BRAIN_MASK}" -kernel 2D -dilM "${DILATED2_BRAIN_MASK}"


    fslmaths "$OUTPUT_DIR/${basename}_final_b0.nii.gz" -mul "${DILATED_BRAIN_MASK}" "$OUTPUT_DIR/${basename}_final_b0_masked.nii.gz"
    fslmaths "$OUTPUT_DIR/${basename}_final_b1000.nii.gz" -mul "${DILATED_BRAIN_MASK}" "$OUTPUT_DIR/${basename}_final_b1000_masked.nii.gz"

    echo "✅ Finished preprocessing: ${basename}"

done