#!/bin/bash
set -e -u -o pipefail
source config/config.sh

# ==============================================================================
# STEP 7: FIT TENSOR AND COMPUTE METRICS
# ==============================================================================
#
# This script takes the final high-resolution reconstructed DWI volume and:
# 1. Computes a mean diffusion-weighted image to serve as a stable target.
# 2. Registers the high-resolution b0 volume to this mean DWI.
# 3. Concatenates the registered b0 and the DWI volume into a final 4D image.
# 4. Creates a corresponding gradient file with the b0 information.
# 5. Fits a diffusion tensor model using `dwi2tensor`.
# 6. Extracts key tensor metrics (FA, ADC, V1) using `tensor2metric`.
# 7. Estimates the fiber orientation distribution (FOD) using CSD.
#
# ==============================================================================

# --- Where to work ---
# This step reads and writes multi-GB files. On the shared storage, such accesses have stalled
# for days (a process waiting on the filesystem). When the node's local disk has room, the step
# therefore copies its inputs there, works there, and copies its outputs back at the end.
SHARED_OUTPUT_DIR="${OUTPUT_DIR}"
STEP6_INPUTS=(
    reference_stack.txt
    "${SESSION_BASENAME}_DWI_SVR_in_T2_space.nii.gz"
    "${SESSION_BASENAME}_b0_SVR.nii.gz"
    "${SESSION_BASENAME}_b0_SVR_to_T2.mat"
    final-b-file.b
)
LOCAL_WORK_DIR=""
if [ -z "${BABOFET_LOCAL_DIR}" ]; then
    echo "BABOFET_LOCAL_DIR is empty: working in ${SHARED_OUTPUT_DIR}"
elif [ ! -d "${BABOFET_LOCAL_DIR}" ] || [ ! -w "${BABOFET_LOCAL_DIR}" ]; then
    echo "WARNING: ${BABOFET_LOCAL_DIR} is not a writable folder: working in ${SHARED_OUTPUT_DIR}" >&2
else
    dwi_kb=$(du -k "${SHARED_OUTPUT_DIR}/${SESSION_BASENAME}_DWI_SVR_in_T2_space.nii.gz" | cut -f1)
    need_kb=$(( dwi_kb * LOCAL_SPACE_FACTOR ))
    free_kb=$(df -Pk "${BABOFET_LOCAL_DIR}" | awk 'NR == 2 {print $4}')
    if [ "${free_kb}" -ge "${need_kb}" ]; then
        LOCAL_WORK_DIR=$(mktemp -d "${BABOFET_LOCAL_DIR}/babofet-step6-${SESSION_BASENAME_NODIR}-XXXXXX")
        # removed on exit, success or failure (a stopped job exits through the TERM trap)
        trap 'rm -rf "${LOCAL_WORK_DIR}"' EXIT
        trap 'exit 143' TERM
        echo "Working in ${LOCAL_WORK_DIR} (local disk: $(( free_kb / 1048576 )) GB free, $(( need_kb / 1048576 )) GB needed)"
        for f in "${STEP6_INPUTS[@]}"; do
            cp "${SHARED_OUTPUT_DIR}/${f}" "${LOCAL_WORK_DIR}/"
        done
        OUTPUT_DIR="${LOCAL_WORK_DIR}"
    else
        echo "WARNING: ${BABOFET_LOCAL_DIR} has $(( free_kb / 1048576 )) GB free, $(( need_kb / 1048576 )) GB needed: working in ${SHARED_OUTPUT_DIR}" >&2
    fi
fi

# --- Configuration ---
REF_STACK_FILE="${OUTPUT_DIR}/reference_stack.txt"
REFERENCE_STACK=$(cat "$REF_STACK_FILE")

# --- Input Files from Previous Steps ---
RECON_DWI="${OUTPUT_DIR}/${SESSION_BASENAME}_DWI_SVR_in_T2_space.nii.gz"
RECON_B0="${OUTPUT_DIR}/${SESSION_BASENAME}_b0_SVR.nii.gz"

# Use the cleaned gradient file for the reference acquisition as the base for our new one
BASE_GRAD_FILE="${OUTPUT_DIR}/final-b-file.b"

# --- Output Files for This Step ---
MEAN_DWI="${OUTPUT_DIR}/${SESSION_BASENAME}_mean_dwi_target.nii.gz"
REG_B0="${OUTPUT_DIR}/${SESSION_BASENAME}_b0_SVR_registered_to_dwi.nii.gz"
B0_TO_DWI_MAT="${OUTPUT_DIR}/${SESSION_BASENAME}_b0_to_dwi.mat"
CONCAT_DWI="${OUTPUT_DIR}/${SESSION_BASENAME}_dwi_final_with_b0.nii.gz"
FINAL_GRAD_FILE="${OUTPUT_DIR}/${SESSION_BASENAME}_gradient_table_with_b0.b"


TENSOR_MIF="${OUTPUT_DIR}/${SESSION_BASENAME}_tensor.mif"
TENSOR_NII="${OUTPUT_DIR}/${SESSION_BASENAME}_tensor.nii.gz"


CSD_LMAX=6
RESPONSE_TXT="${OUTPUT_DIR}/${SESSION_BASENAME}_response_tournier.txt"
FOD_NII="${OUTPUT_DIR}/${SESSION_BASENAME}_fod_csd.nii.gz"
# Derivatives (names of BIDS BEP016, diffusion derivatives): the FOD, its JSON sidecar, and
# the response in MRtrix text format
CSD_DERIVATIVE="${DERIVATIVES_OUTPUT_DIR_CSD}/${SESSION_BASENAME_NODIR}_model-csd_param-fod"

echo "--- Starting tensor fitting and metric extraction ---"

# --- Step 1: Compute Average of Reconstructed DWI for Stable Registration Target ---
echo "STEP 7.1: Computing mean of the reconstructed DWI volume..."
mrmath "${RECON_DWI}" mean -axis 3 "${MEAN_DWI}" -force

# can we improve the alignemt of the t2 in the dwi space?
flirt -in "${T2W_RECONSTRUCTED}" \
      -ref "${MEAN_DWI}" \
      -out "${OUTPUT_DIR}/${SESSION_BASENAME}_T2_in_DWI.nii.gz" \
      -omat "${OUTPUT_DIR}/${SESSION_BASENAME}_T2_in_DWI.mat" \
      -interp spline \
      -searchrx -20 20 -searchry -20 20 -searchrz -20 20 \
      -cost normmi \
      -dof 6

cp "${OUTPUT_DIR}/${SESSION_BASENAME}_T2_in_DWI.mat" "${DERIVATIVES_OUTPUT_DIR_SVRTK}/${SESSION_BASENAME}_from-T2w_to-dwi_mode-image_xfm.txt"

# B0 -> B0 in T2 space -> T2 to DWI
echo "STEP 7.2: Concatenating b0->T2 and T2->DWI transforms..."
convert_xfm \
    -omat "${OUTPUT_DIR}/${SESSION_BASENAME}_b0_to_dwi.mat" \
    -concat "${OUTPUT_DIR}/${SESSION_BASENAME}_T2_in_DWI.mat" "${OUTPUT_DIR}/${SESSION_BASENAME}_b0_SVR_to_T2.mat"

flirt \
    -in "${RECON_B0}" \
    -ref "${MEAN_DWI}" \
    -out "${OUTPUT_DIR}/${SESSION_BASENAME}_b0_SVR_registered_to_DWI.nii.gz" \
    -init "${OUTPUT_DIR}/${SESSION_BASENAME}_b0_to_dwi.mat" \
    -applyxfm -interp spline


# ok terrible, we have the mask, lets use it and dilate it a bit
fslmaths "${OUTPUT_DIR}/${SESSION_BASENAME}_T2_in_DWI.nii.gz" -thr 20 -bin "${OUTPUT_DIR}/${SESSION_BASENAME}_T2_mask.nii.gz"



# --- Step 3: Concatenate Registered b0 and Reconstructed DWI ---
echo "STEP 7.3: Concatenating b0 and DWI volumes..."
mrcat "${OUTPUT_DIR}/${SESSION_BASENAME}_b0_SVR_registered_to_DWI.nii.gz" "${RECON_DWI}" "${CONCAT_DWI}" -nthreads "${NTHR}" -force

# --- Step 4: Create Final Gradient File with b0 Entry ---
echo "STEP 7.4: Creating final gradient table..."
# Add the b=0 line at the beginning of the file
echo "0 0 0 0" > "${FINAL_GRAD_FILE}"
# Append the original diffusion gradient information
cat "${BASE_GRAD_FILE}" >> "${FINAL_GRAD_FILE}"
echo "Final gradient table created at ${FINAL_GRAD_FILE}"

mrconvert \
    $CONCAT_DWI \
    "${OUTPUT_DIR}/${SESSION_BASENAME}_dwi_final_with_b0.mif" \
    -grad "${FINAL_GRAD_FILE}" \
    -export_grad_fsl "${OUTPUT_DIR}/${SESSION_BASENAME}_dwi_final_with_b0.bvec" "${OUTPUT_DIR}/${SESSION_BASENAME}_dwi_final_with_b0.bval" \
    -force

cp "${OUTPUT_DIR}/${SESSION_BASENAME}_dwi_final_with_b0.nii.gz" "${DERIVATIVES_OUTPUT_DIR_SVRTK}/${SESSION_BASENAME_NODIR}_rec-svrtk_dwi.nii.gz"
cp "${OUTPUT_DIR}/${SESSION_BASENAME}_dwi_final_with_b0.bvec" "${DERIVATIVES_OUTPUT_DIR_SVRTK}/${SESSION_BASENAME_NODIR}_rec-svrtk_dwi.bvec"
cp "${OUTPUT_DIR}/${SESSION_BASENAME}_dwi_final_with_b0.bval" "${DERIVATIVES_OUTPUT_DIR_SVRTK}/${SESSION_BASENAME_NODIR}_rec-svrtk_dwi.bval"

# BIDS sidecar: says the DWI is not skull stripped, and which code version made it
# (the previous `touch` + `jq` left an empty file: jq printed to the terminal)
python3 scripts/provenance.py sidecar --file "${PROVENANCE_FILE:-}" \
    --out "${DERIVATIVES_OUTPUT_DIR_SVRTK}/${SESSION_BASENAME_NODIR}_rec-svrtk_dwi.json" \
    --set SkullStripped=false \
    --provenance-ref "../${SESSION_BASENAME_NODIR}_desc-babofetdwi_provenance.json"


# --- Step 5: Fit Diffusion Tensor ---
echo "STEP 7.5: Fitting the diffusion tensor model..."
dwi2tensor \
    "${CONCAT_DWI}" "${TENSOR_MIF}" \
    -grad "${FINAL_GRAD_FILE}" \
    -mask "${OUTPUT_DIR}/${SESSION_BASENAME}_T2_mask.nii.gz" \
    -force

mrconvert \
    "${TENSOR_MIF}" \
    "${TENSOR_NII}" \
    -force

# --- Step 6: Extract Tensor Metrics ---
echo "STEP 7.6: Extracting tensor metrics ..."
tensor2metric "${TENSOR_MIF}" \
    -adc "${OUTPUT_DIR}/${SESSION_BASENAME}_tensor_adc.nii.gz" \
    -fa "${OUTPUT_DIR}/${SESSION_BASENAME}_tensor_fa.nii.gz" \
    -ad "${OUTPUT_DIR}/${SESSION_BASENAME}_tensor_ad.nii.gz" \
    -rd "${OUTPUT_DIR}/${SESSION_BASENAME}_tensor_rd.nii.gz" \
    -cl "${OUTPUT_DIR}/${SESSION_BASENAME}_tensor_cl.nii.gz" \
    -cp "${OUTPUT_DIR}/${SESSION_BASENAME}_tensor_cp.nii.gz" \
    -cs "${OUTPUT_DIR}/${SESSION_BASENAME}_tensor_cs.nii.gz" \
    -vec "${OUTPUT_DIR}/${SESSION_BASENAME}_tensor_v1.nii.gz" \
    -force

cp "${OUTPUT_DIR}/${SESSION_BASENAME}_tensor_fa.nii.gz" "${DERIVATIVES_OUTPUT_DIR_MRTRIX}/${SESSION_BASENAME_NODIR}_FA.nii.gz"
cp "${OUTPUT_DIR}/${SESSION_BASENAME}_tensor_adc.nii.gz" "${DERIVATIVES_OUTPUT_DIR_MRTRIX}/${SESSION_BASENAME_NODIR}_MD.nii.gz"
cp "${OUTPUT_DIR}/${SESSION_BASENAME}_tensor_v1.nii.gz" "${DERIVATIVES_OUTPUT_DIR_MRTRIX}/${SESSION_BASENAME_NODIR}_colFA.nii.gz"
cp "${OUTPUT_DIR}/${SESSION_BASENAME}_tensor_ad.nii.gz" "${DERIVATIVES_OUTPUT_DIR_MRTRIX}/${SESSION_BASENAME_NODIR}_AD.nii.gz"
cp "${OUTPUT_DIR}/${SESSION_BASENAME}_tensor_rd.nii.gz" "${DERIVATIVES_OUTPUT_DIR_MRTRIX}/${SESSION_BASENAME_NODIR}_RD.nii.gz"
cp "${OUTPUT_DIR}/${SESSION_BASENAME}_tensor.nii.gz" "${DERIVATIVES_OUTPUT_DIR_MRTRIX}/${SESSION_BASENAME_NODIR}_tensor.nii.gz"




# --- Step 7: Estimate Response Function and Fiber Orientation Distribution (FOD) ---
echo "STEP 7.7: Estimating response function and FODs via CSD..."
# Estimate response function
# (-scratch: its scratch folder, removed on success, goes in the folder of this step rather
# than in the folder the run was started from; MRtrix also puts there the temporary files of
# the pipes it runs, an uncompressed copy of the DWI)
dwi2response tournier \
    "${RECON_DWI}" "${RESPONSE_TXT}" \
    -lmax "${CSD_LMAX}" \
    -grad "${BASE_GRAD_FILE}" \
    -mask "${OUTPUT_DIR}/${SESSION_BASENAME}_T2_mask.nii.gz" \
    -scratch "${OUTPUT_DIR}" \
    -nthreads "${NTHR}" -force

# Estimate Fiber Orientation Distributions using CSD (written as NIfTI only: MRtrix reads it)
dwi2fod csd \
    "${RECON_DWI}" \
    "${RESPONSE_TXT}" \
    "${FOD_NII}" \
    -lmax "${CSD_LMAX}" \
    -grad "${BASE_GRAD_FILE}" \
    -mask "${OUTPUT_DIR}/${SESSION_BASENAME}_T2_mask.nii.gz" \
    -nthreads "${NTHR}" -force

# Derivatives: the FOD and the response, and a JSON sidecar following BIDS BEP016 (diffusion
# derivatives): SH basis and degree, non-negativity, response coefficients (one list per shell,
# the rows of the MRtrix file), the mask, and the versions of this code and of MRtrix
cp "${FOD_NII}" "${CSD_DERIVATIVE}_dwimap.nii.gz"
cp "${RESPONSE_TXT}" "${CSD_DERIVATIVE}_response.txt"
RESPONSE_COEFFICIENTS=$(awk '!/^#/ && NF {
        row = ""; for (i = 1; i <= NF; i++) row = row (i > 1 ? ", " : "") $i
        rows = rows (n++ ? ", " : "") "[" row "]"
    } END { print "[" rows "]" }' "${RESPONSE_TXT}")
MRTRIX_VERSION=$(dwi2fod -version | awk 'NR == 1 {print $3}')
FOD_DESCRIPTION="Fibre orientation distribution (FOD): spherical-harmonic coefficients, on the"
FOD_DESCRIPTION+=" grid of ${SESSION_BASENAME_NODIR}_rec-svrtk_dwi.nii.gz (derivatives/svrtk)."
FOD_MODEL='{"Description": "Single-shell constrained spherical deconvolution (MRtrix3 dwi2fod'
FOD_MODEL+=' csd) of the b=1000 volumes of the reconstructed DWI; response estimated on the same'
FOD_MODEL+=" session with dwi2response tournier, lmax ${CSD_LMAX}.\"}"
FOD_ENCODING='{"Type": "sh", "EncodingAxis": 3, "Reference": "xyz",'
FOD_ENCODING+=" \"SphericalHarmonicBasis\": \"mrtrix3\", \"SphericalHarmonicDegree\": ${CSD_LMAX}}"
FOD_MASK="Fit inside the T2 reconstruction registered to the mean DWI (FLIRT, 6 degrees of"
FOD_MASK+=" freedom) and thresholded at 20; the FOD is zero outside."
python3 scripts/provenance.py sidecar --file "${PROVENANCE_FILE:-}" \
    --out "${CSD_DERIVATIVE}_dwimap.json" \
    --set "Description=${FOD_DESCRIPTION}" \
          "Model=${FOD_MODEL}" \
          "OrientationEncoding=${FOD_ENCODING}" \
          "NonNegativity=constrained" \
          "ResponseFunction={\"Type\": \"zsh\", \"Coefficients\": ${RESPONSE_COEFFICIENTS}}" \
          "Mask=${FOD_MASK}" \
    --generated-by "MRtrix3=${MRTRIX_VERSION}" \
    --provenance-ref "../${SESSION_BASENAME_NODIR}_desc-babofetdwi_provenance.json"
echo "FOD estimation complete. Output saved to ${CSD_DERIVATIVE}_dwimap.nii.gz"

# --- Copy the outputs back to the working folder ---
if [ -n "${LOCAL_WORK_DIR}" ]; then
    if [ "${BABOFET_KEEP_TEMPORARIES}" = "0" ]; then
        # the temporaries (scripts/temporaries.py) are deleted here rather than copied back
        python3 scripts/temporaries.py clean --dir "${LOCAL_WORK_DIR}" \
            --session-basename "${SESSION_BASENAME}" --file "${PROVENANCE_FILE:-}" \
            --where "node local disk of step 6, not copied back" \
            || echo "WARNING: some temporaries of ${LOCAL_WORK_DIR} are copied back" >&2
    fi
    echo "Copying the outputs back to ${SHARED_OUTPUT_DIR} ($(du -sk "${LOCAL_WORK_DIR}" | awk '{printf "%.1f", $1 / 1048576}') GB in ${LOCAL_WORK_DIR})"
    for path in "${LOCAL_WORK_DIR}"/*; do
        name=$(basename "${path}")
        case " ${STEP6_INPUTS[*]} " in
            *" ${name} "*) continue ;;  # inputs are already there
        esac
        if [ -f "${path}" ]; then
            cp "${path}" "${SHARED_OUTPUT_DIR}/"
        else
            echo "WARNING: ${name} is not a file and is not copied back" >&2
        fi
    done
fi

echo
echo "--- Tensor fitting and metric extraction complete! ---"