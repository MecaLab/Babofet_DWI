#!/bin/bash
set -e -u -o pipefail

# ==============================================================================
# STEP 7: PROPAGATE MASKS
# ==============================================================================
source config/config.sh

# The segmentation chosen by TISSUE_SEGMENTATION_SOURCE (config/config.sh), found by
# 00_run_pipeline.sh at the start of the run.
if [ -z "${T2W_RECONSTRUCTED_TISSUES}" ]; then
    echo "ERROR: ${TISSUE_SEGMENTATION_PROBLEM}" >&2
    exit 1
fi
echo "Tissue segmentation (${TISSUE_SEGMENTATION_SOURCE}): ${T2W_RECONSTRUCTED_TISSUES}"

REFERENCE="${OUTPUT_DIR}/${SESSION_BASENAME}_mean_dwi_target.nii.gz"
DOF="${OUTPUT_DIR}/${SESSION_BASENAME}_T2_in_DWI.mat"
TISSUE_SEGMENTATION_IN_DWI="${OUTPUT_DIR}/${SESSION_BASENAME}_tissue_segmentation_in_dwi.nii.gz"

# convert .mat to .txt for antsApplyTransforms
$C3D_TOOL_PATH \
    -ref "${REFERENCE}" \
    -src "${T2W_RECONSTRUCTED}" \
    "${DOF}" \
    -fsl2ras \
    -oitk "${OUTPUT_DIR}/${SESSION_BASENAME}_T2_in_DWI.txt"

antsApplyTransforms \
    -d 3 \
    -i "${T2W_RECONSTRUCTED_TISSUES}" \
    -r "${REFERENCE}" \
    -t "${OUTPUT_DIR}/${SESSION_BASENAME}_T2_in_DWI.txt" \
    -o "${TISSUE_SEGMENTATION_IN_DWI}" \
    --interpolation GenericLabel \


cp "${TISSUE_SEGMENTATION_IN_DWI}" "${DERIVATIVES_OUTPUT_DIR_SVRTK}/${SESSION_BASENAME_NODIR}_desc-tissue_segmentation.nii.gz"

# Sidecar: which segmentation was brought into DWI space
SEG_DESCRIPTION="Tissue segmentation of the T2 reconstruction brought into DWI space"
SEG_DESCRIPTION+=" (rigid T2 to DWI transform, antsApplyTransforms with GenericLabel"
SEG_DESCRIPTION+=" interpolation), on the grid of ${SESSION_BASENAME_NODIR}_rec-svrtk_dwi.nii.gz."
python3 scripts/provenance.py sidecar --file "${PROVENANCE_FILE:-}" \
    --out "${DERIVATIVES_OUTPUT_DIR_SVRTK}/${SESSION_BASENAME_NODIR}_desc-tissue_segmentation.json" \
    --set "Description=${SEG_DESCRIPTION}" \
          "TissueSegmentationSource=${TISSUE_SEGMENTATION_SOURCE}" \
          "TissueSegmentationFile=${T2W_RECONSTRUCTED_TISSUES#"${BABOFET_BIDS_DIR}"/}" \
    --provenance-ref "../${SESSION_BASENAME_NODIR}_desc-babofetdwi_provenance.json"

