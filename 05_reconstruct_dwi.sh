#!/bin/bash
set -e -u -o pipefail
source config/config.sh
source scripts/local_disk.sh

# ==============================================================================
# STEP 6: RECONSTRUCT HIGH-RESOLUTION DWI SIGNAL (OPTION B: FORCED TRANSFORMS)
# ==============================================================================
#
# - Uses `mirtk reconstructDWI` to reconstruct the signal in T2 space.
# - Implements "Option B": Explicitly feeds a transformation file for EVERY
#   single 3D volume to the -dofin flag to bypass the parser behavior.
#
# ==============================================================================

# --- Where to work ---
# mirtk reconstructDWI writes several GB in its working folder (the reconstruction, the
# simulated signal, recon4D.nii.gz, one shCoeff file per iteration). On the shared storage it
# has stalled between two iterations (#29). The step therefore copies its inputs to a folder on
# the node's local disk (scripts/local_disk.sh), binds that folder as /shared in the container
# (the paths inside the container do not change), and copies its outputs back at the end.
SHARED_OUTPUT_DIR="${OUTPUT_DIR}"
T2_DIR=$(dirname "${T2W_RECONSTRUCTED}")
STEP5_INPUTS=()
local_disk_start 5 || exit 1
if [ -n "${LOCAL_STEP_DIR}" ]; then
    # the files this step reads from the working folder
    shared_stacks=( $(ls "${SHARED_OUTPUT_DIR}"/${SUBJECT_ID}_${SESSION_ID}_*run-*_dwi_eddycorr.nii.gz 2>/dev/null | sort || true) )
    if [ "${#shared_stacks[@]}" -eq 0 ]; then
        echo "ERROR: no eddy-corrected stack ${SUBJECT_ID}_${SESSION_ID}_*run-*_dwi_eddycorr.nii.gz in ${SHARED_OUTPUT_DIR}" >&2
        exit 1
    fi
    reference=$(cat "${SHARED_OUTPUT_DIR}/reference_stack.txt")
    STEP5_INPUTS=(reference_stack.txt "${reference}_brain_mask_eddycorr_dilated.nii.gz")
    for stack_path in "${shared_stacks[@]}"; do
        stack=$(basename "${stack_path}" _dwi_eddycorr.nii.gz)
        STEP5_INPUTS+=("${stack}_dwi_eddycorr.nii.gz" "${stack}_gradients.b" "${stack}_to_T2.dof")
    done
    if [[ " ${STEP5_INPUTS[*]} " != *" ${reference}_to_T2.dof "* ]]; then
        STEP5_INPUTS+=("${reference}_to_T2.dof")
    fi
    need_kb=$(python3 scripts/local_space.py reconstruction --t2 "${T2W_RECONSTRUCTED}" \
                  --resolution "${SVR_DWI_RESOLUTION}" "${shared_stacks[@]}")
    local_disk_check "$(( need_kb * LOCAL_SPACE_FACTOR_STEP5 ))" "Step 5" || exit 1
    mkdir "${LOCAL_STEP_DIR}/work" "${LOCAL_STEP_DIR}/t2"
    for f in "${STEP5_INPUTS[@]}"; do
        if [ ! -f "${SHARED_OUTPUT_DIR}/${f}" ]; then
            echo "ERROR: no ${f} in ${SHARED_OUTPUT_DIR}" >&2
            exit 1
        fi
        cp "${SHARED_OUTPUT_DIR}/${f}" "${LOCAL_STEP_DIR}/work/"
    done
    # the T2, bound as /t2_ref as before
    cp "${T2W_RECONSTRUCTED}" "${LOCAL_STEP_DIR}/t2/"
    T2_DIR="${LOCAL_STEP_DIR}/t2"
    OUTPUT_DIR="${LOCAL_STEP_DIR}/work"
fi

# --- Configuration ---
PAD_SCRIPT_PATH="scripts/pad_stacks.py"
PAD_MODE="zero" 

REF_STACK_FILE="${OUTPUT_DIR}/reference_stack.txt"
REFERENCE_STACK=$(cat "$REF_STACK_FILE")

# --- Input Files ---
DOF_REF_TO_T2="${OUTPUT_DIR}/${REFERENCE_STACK}_to_T2.dof"
REF_STACK_MASK="${OUTPUT_DIR}/${REFERENCE_STACK}_brain_mask_eddycorr_dilated.nii.gz"

# --- Output Files ---
OUTPUT_DWI_PATH="${OUTPUT_DIR}/${SESSION_BASENAME}_DWI_SVR_in_T2_space.nii.gz"
PADDED_TEMPLATE_MASK="${OUTPUT_DIR}/${REFERENCE_STACK}_mask_padded.nii.gz" 
SLICE_INFO_PATH="${OUTPUT_DIR}/${SESSION_BASENAME}_slice_info.csv"

echo "--- Preparing for final DWI signal reconstruction ---"

# ==============================================================================
# --- STEP: Pad all DWI stacks to have a uniform slice count ---
# ==============================================================================

echo "--- Padding DWI stacks and preparing lists ---"
detected_stacks=( $(ls "${OUTPUT_DIR}"/${SUBJECT_ID}_${SESSION_ID}_*run-*_dwi_eddycorr.nii.gz 2>/dev/null | sort || true) )
if [ "${#detected_stacks[@]}" -eq 0 ]; then
    echo "ERROR: no eddy-corrected stack ${SUBJECT_ID}_${SESSION_ID}_*run-*_dwi_eddycorr.nii.gz in ${OUTPUT_DIR}" >&2
    exit 1
fi

max_slices=0
STACK_PATHS_TO_PROCESS=()
for file_path in "${detected_stacks[@]}"; do
    filename=$(basename "$file_path" .nii.gz)
    basename=${filename%_dwi_eddycorr}

    stack_path="${OUTPUT_DIR}/${basename}_dwi_eddycorr.nii.gz"
    if [ -f "$stack_path" ]; then
        STACK_PATHS_TO_PROCESS+=("${stack_path}")
        num_slices=$(fslval "${stack_path}" dim3)
        if (( num_slices > max_slices )); then
            max_slices=$num_slices
        fi
    fi
done
echo "Maximum slice count: ${max_slices}. Padding all data to this size."

# --- Pad the T2-space mask ---
python3 "${PAD_SCRIPT_PATH}" "${REF_STACK_MASK}" "${PADDED_TEMPLATE_MASK}" "${max_slices}" "${PAD_MODE}"


# --- Prepare Arrays (Using Local Paths for Readability) ---
PADDED_STACK_FILES=()
GRADIENT_FILES=()
EXPLODED_DOF_ARGS=() # This will hold the long list of transforms

current_index=0
REFERENCE_STACK_INDEX=-1 

for stack_path in "${STACK_PATHS_TO_PROCESS[@]}"; do

    filename=$(basename "${stack_path}") # sub-01_ses-01_dir-AP_run-01_dwi_eddycorr.nii.gz
    basename=${filename%%_dwi_eddycorr.nii.gz}  # e.g., sub-01_ses-01_dir-AP_run-01

    if [[ "${basename}" == "${REFERENCE_STACK}" ]]; then
        REFERENCE_STACK_INDEX=$current_index
    fi
    
    # 1. Pad the DWI stack
    padded_output_path="${OUTPUT_DIR}/${basename}_padded_dwi.nii.gz"
    python3 "${PAD_SCRIPT_PATH}" "${stack_path}" "${padded_output_path}" "${max_slices}" "${PAD_MODE}"
    PADDED_STACK_FILES+=("${padded_output_path}")

    # 2. Clean the gradient file
    original_gradient_path="${OUTPUT_DIR}/${basename}_gradients.b"
    cleaned_gradient_path="${OUTPUT_DIR}/${basename}_gradients_cleaned.b"
    tail -n +2 "${original_gradient_path}" > "${cleaned_gradient_path}"
    GRADIENT_FILES+=("${cleaned_gradient_path}")

    # 3. [NEW] Build the repeated transform list for this stack
    local_dof="${OUTPUT_DIR}/${basename}_to_T2.dof"
    
    # Count volumes (lines) in the cleaned gradient file (e.g., 30)
    num_volumes=$(wc -l < "${cleaned_gradient_path}")
    
    # Append the transform file to the array 'num_volumes' times
    for (( i=0; i<30; i++ )); do
        EXPLODED_DOF_ARGS+=("${local_dof}")
    done

    # (not ((current_index++)): its status is 1 when the index is 0, which stops set -e)
    current_index=$((current_index + 1))
done

NUM_STACKS=${#PADDED_STACK_FILES[@]}


# ==============================================================================
# --- Convert Paths for Singularity ---
# ==============================================================================

SINGULARITY_STACK_ARGS=()
for file in "${PADDED_STACK_FILES[@]}"; do
    SINGULARITY_STACK_ARGS+=("/shared/$(realpath --relative-to="${OUTPUT_DIR}" "${file}")")
done

SINGULARITY_GRADIENT_ARGS=()
for file in "${GRADIENT_FILES[@]}"; do
    SINGULARITY_GRADIENT_ARGS+=("/shared/$(realpath --relative-to="${OUTPUT_DIR}" "${file}")")
done

SINGULARITY_DOF_ARGS=()
for file in "${EXPLODED_DOF_ARGS[@]}"; do
    SINGULARITY_DOF_ARGS+=("/shared/$(realpath --relative-to="${OUTPUT_DIR}" "${file}")")
done


# --- Run DWI Reconstruction ---
echo "--- Assembling and executing mirtk reconstructDWI ---"

T2_NAME=$(basename "${T2W_RECONSTRUCTED}")


singularity run \
    --pwd "/shared" \
    --bind "${OUTPUT_DIR}":/shared \
    --bind "${T2_DIR}":/t2_ref \
    "${svrtk_path}" mirtk reconstructDWI \
    "/shared/$(realpath --relative-to="${OUTPUT_DIR}" "${OUTPUT_DWI_PATH}")" \
    "${NUM_STACKS}" \
    "${SINGULARITY_STACK_ARGS[@]}" \
    "${SINGULARITY_GRADIENT_ARGS[@]}" \
    "${SVR_DWI_BVAL}" \
    "/t2_ref/${T2_NAME}" \
    "/shared/$(realpath --relative-to="${OUTPUT_DIR}" "${DOF_REF_TO_T2}")" \
    -mask "/shared/$(realpath --relative-to="${OUTPUT_DIR}" "${PADDED_TEMPLATE_MASK}")" \
    -dofin "${SINGULARITY_DOF_ARGS[@]}" \
    -template "${REFERENCE_STACK_INDEX}" \
    -resolution "${SVR_DWI_RESOLUTION}" \
    -iterations "${SVR_DWI_ITERATIONS}" \
    -order "${SVR_DWI_SH_ORDER}" \
    -motion_model_hs \
    -smooth_mask 5 \
    -motion_sigma 15 \
    -sigma 20 \
    -no_robust_statistics \
    -info "/shared/$(realpath --relative-to="${OUTPUT_DIR}" "${SLICE_INFO_PATH}")" \
    

echo
echo "--- DWI Reconstruction complete! ---"

cp "${OUTPUT_DIR}/shCoeff9.nii.gz" "${DERIVATIVES_OUTPUT_DIR_SVRTK}/${SESSION_BASENAME}_rec-svrtk_SH.nii.gz"

# (-f: a pattern that matches no file is not an error)
rm -f "${OUTPUT_DIR}"/{corrected,orig,simulated,stack}*.nii.gz

# --- Copy the outputs back to the working folder ---
if [ -n "${LOCAL_STEP_DIR}" ]; then
    # as above, in the working folder too (files of earlier steps or runs), as before
    rm -f "${SHARED_OUTPUT_DIR}"/{corrected,orig,simulated,stack}*.nii.gz
    if [ "${BABOFET_KEEP_TEMPORARIES}" = "0" ]; then
        # the temporaries (scripts/temporaries.py) are deleted here rather than copied back
        python3 scripts/temporaries.py clean --dir "${OUTPUT_DIR}" \
            --session-basename "${SESSION_BASENAME}" --file "${PROVENANCE_FILE:-}" \
            --where "node local disk of step 5, not copied back" \
            || echo "WARNING: some temporaries of ${OUTPUT_DIR} are copied back" >&2
    fi
    echo "Copying the outputs back to ${SHARED_OUTPUT_DIR} ($(du -sk "${OUTPUT_DIR}" | awk '{printf "%.1f", $1 / 1048576}') GB in ${OUTPUT_DIR}, inputs included)"
    # (the inputs are already there)
    local_disk_copy_back "${OUTPUT_DIR}" "${SHARED_OUTPUT_DIR}" "${STEP5_INPUTS[@]}"
fi

echo "High-resolution DWI signal saved to: ${SHARED_OUTPUT_DIR}/$(basename "${OUTPUT_DWI_PATH}")"
