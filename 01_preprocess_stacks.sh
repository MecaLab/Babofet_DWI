#!/bin/bash
# ==============================================================================
# STEP 1: PREPROCESS INDIVIDUAL DWI STACKS
# ==============================================================================
#
# For each DWI stack, this script performs:
#   1. Denoising (dwidenoise)
#   3. Field Map Estimation using TOPUP (if opposite PE fmap exists)
#   4. N4 Bias Field Correction
#   5. Eddy Current, Motion, and Distortion Correction (FSL Eddy with TOPUP)
#   6. Extraction of mean b0 and b1000 images for registration/reconstruction.
#
# Distortion correction, per stack: topup with the reverse phase-encoding fieldmap of the same
# run when scripts/check_fieldmap.py finds it usable (same grid, opposite polarity); otherwise
# (no fieldmap, same polarity, other grid) a field estimated by registering the b0 to the T2.
# The choice is printed and recorded per run in the provenance record ("Runs").
#
# The step stops at the first failing command: a stack that fails must not go on with
# files left in the working folder by an earlier run.
#
# Where it works: on the node's local disk, one stack at a time (scripts/local_disk.sh). Each
# stack gets a folder under BABOFET_LOCAL_DIR with a copy of its raw files; every command runs
# there; at the end of the stack, its outputs are copied back to the working folder and its
# brain mask to the derivatives, and the folder is removed. With BABOFET_LOCAL_DIR empty, the
# step works in the working folder.
# ==============================================================================
set -e -o pipefail
source config/config.sh
source scripts/local_disk.sh

# note_run <run> KEY=VALUE...: record per-run facts in the session's provenance record
# (only when the step runs from 00_run_pipeline.sh, which creates the record)
note_run() {
    local run="$1"
    shift
    if [ -n "${PROVENANCE_FILE:-}" ] && [ -f "${PROVENANCE_FILE}" ]; then
        python3 scripts/provenance.py note --file "${PROVENANCE_FILE}" --run "${run}" --set "$@" \
            || echo "WARNING: could not write to the provenance record ${PROVENANCE_FILE}" >&2
    fi
}

detected_stacks=( $(ls "${SESSION_RAW_DATA_DIR}"/${SUBJECT_ID}_${SESSION_ID}_*run-*_dwi.nii.gz 2>/dev/null | sort || true) )
if [ "${#detected_stacks[@]}" -eq 0 ]; then
    echo "ERROR: no DWI stack ${SUBJECT_ID}_${SESSION_ID}_*run-*_dwi.nii.gz in ${SESSION_RAW_DATA_DIR}" >&2
    exit 1
fi

# --- Where to work ---
# On the shared storage, eddy has stalled for a day while writing its outputs (#29). Each stack
# is therefore processed in its own folder on the node's local disk, inside LOCAL_STEP_DIR
# (removed on exit, success or failure, and when the job is stopped): the local space needed
# is that of one stack.
SHARED_OUTPUT_DIR="${OUTPUT_DIR}"
SHARED_BRAIN_MASK_DIR="${DERIVATIVES_DIR}/svrtk/${SUBJECT_ID}/${SESSION_ID}/dwi"
local_disk_start 1 || exit 1

for file_path in "${detected_stacks[@]}"; do

    filename=$(basename "$file_path" .nii.gz)  # e.g., sub-01_ses-01_dir-AP_run-01_dwi
    basename=${filename%_dwi}                  # e.g., sub-01_ses-01_dir-AP_run-01
    basename_fmap=${basename//dir-AP/dir-PA}   # e.g., sub-01_ses-01_dir-PA_run-01

    # EXCLUDED_RUNS: the runs of the session in the table EXCLUDE_RUNS_FILE (00_run_pipeline.sh)
    if [[ " ${EXCLUDED_RUNS} " == *" ${basename} "* ]]; then
        echo "Skipping excluded run: ${basename}"
        continue
    fi

    echo "Processing Acquisition: ${basename}"

    RAW_NII="${SESSION_RAW_DATA_DIR}/${basename}_dwi.nii.gz"
    RAW_BVEC="${SESSION_RAW_DATA_DIR}/${basename}_dwi.bvec"
    RAW_BVAL="${SESSION_RAW_DATA_DIR}/${basename}_dwi.bval"
    RAW_JSON="${SESSION_RAW_DATA_DIR}/${basename}_dwi.json"

    RAW_FMAP_NII="${SESSION_FMAP_DATA_DIR}/${basename_fmap}_epi.nii.gz"
    RAW_FMAP_JSON="${SESSION_FMAP_DATA_DIR}/${basename_fmap}_epi.json"
    # the fieldmap check reads the raw files where they are: its message, recorded in the
    # provenance record, is then the same wherever the step works
    FMAP_CHECK_FILES=("$RAW_NII" "$RAW_JSON" "$RAW_FMAP_NII" "$RAW_FMAP_JSON")

    # --- Where this stack is processed (see "Where to work" above) ---
    OUTPUT_DIR="${SHARED_OUTPUT_DIR}"
    BRAIN_MASK_DIR="${SHARED_BRAIN_MASK_DIR}"
    T2_IMAGE="${T2W_RECONSTRUCTED}"
    T2_MASK="${T2W_RECONSTRUCTED_MASK}"
    if [ -n "${LOCAL_STEP_DIR}" ]; then
        STACK_LOCAL_DIR="${LOCAL_STEP_DIR}/${basename}"
        STACK_KB=$(python3 scripts/local_space.py stack "$RAW_NII")
        local_disk_check "$(( STACK_KB * LOCAL_SPACE_FACTOR_STEP1 ))" "Step 1, ${basename}" || exit 1
        mkdir -p "${STACK_LOCAL_DIR}/work" "${STACK_LOCAL_DIR}/inputs" "${STACK_LOCAL_DIR}/derivatives"
        # the raw files of the stack, and its fieldmap if any (a missing file keeps its path:
        # the command that needs it fails as it would in the working folder)
        for var in RAW_NII RAW_BVEC RAW_BVAL RAW_JSON RAW_FMAP_NII RAW_FMAP_JSON; do
            if [ -f "${!var}" ]; then
                cp "${!var}" "${STACK_LOCAL_DIR}/inputs/"
                printf -v "${var}" '%s' "${STACK_LOCAL_DIR}/inputs/$(basename "${!var}")"
            fi
        done
        OUTPUT_DIR="${STACK_LOCAL_DIR}/work"
        BRAIN_MASK_DIR="${STACK_LOCAL_DIR}/derivatives"
    fi

    # --- JSON SIDECAR FOR MRTRIX, EDDY AND EDDY QC ---
    # mrconvert -json_import rejects arrays that are not all numbers or all strings, such as
    # DeidentificationMethodCodeSequence (a list of objects) in some raw sidecars. A copy without
    # such entries (and without objects or nulls) is used from here on; the raw sidecar is not
    # modified.
    SIDECAR="$OUTPUT_DIR/${basename}_sidecar.json"
    jq 'with_entries(select(.value | if type == "array"
            then (all(type == "number") or all(type == "string"))
            else (type != "object" and type != "null") end))' "$RAW_JSON" > "$SIDECAR"
    LEFT_OUT=$(jq -r --slurpfile kept "$SIDECAR" \
        '[keys[] | select(. as $k | $kept[0] | has($k) | not)] | join(",")' "$RAW_JSON")
    if [ -n "$LEFT_OUT" ]; then
        echo "Sidecar: entries MRtrix cannot import, left out of ${SIDECAR}: ${LEFT_OUT}"
        note_run "${basename}" "SidecarEntriesLeftOut=${LEFT_OUT}"
    fi

    DWI_AP_DIR=$(jq -r '.PhaseEncodingDirection' "$RAW_JSON")
    DWI_AP_READOUT=$(jq -r '.TotalReadoutTime' "$RAW_JSON")

    # phase-encoding vector of the DWI in its own voxel axes ("i-" -> "-1 0 0"), for the
    # acqp files of topup and eddy; both values are checked before any processing
    case "$DWI_AP_DIR" in
        i) DWI_PE_VECTOR="1 0 0" ;;
        i-) DWI_PE_VECTOR="-1 0 0" ;;
        j) DWI_PE_VECTOR="0 1 0" ;;
        j-) DWI_PE_VECTOR="0 -1 0" ;;
        k) DWI_PE_VECTOR="0 0 1" ;;
        k-) DWI_PE_VECTOR="0 0 -1" ;;
        *)
            echo "ERROR: PhaseEncodingDirection of ${basename} is '${DWI_AP_DIR}', not i, j or k (optionally with -)" >&2
            exit 1 ;;
    esac
    if ! [[ "$DWI_AP_READOUT" =~ ^[0-9]*\.?[0-9]+([eE][-+]?[0-9]+)?$ ]]; then
        echo "ERROR: TotalReadoutTime of ${basename} is '${DWI_AP_READOUT}', not a number" >&2
        exit 1
    fi

    SLICES=$(python3 -c "import nibabel as nib; print(nib.load('$RAW_NII').shape[2])")
    EVEN=1
    if (( SLICES % 2 != 0 )); then
        EVEN=0
    fi

    mrconvert \
        "$RAW_NII" \
        "$OUTPUT_DIR/${basename}.mif" \
        -fslgrad "$RAW_BVEC" "$RAW_BVAL" \
        -json_import "$SIDECAR" \
        -export_pe_eddy "$OUTPUT_DIR/${basename}_eddy_acqp.txt" "$OUTPUT_DIR/${basename}_eddy_index.txt" \
        -force

    # --- DENOISING AND DEGIBBSING AP ---
    dwidenoise \
        "$OUTPUT_DIR/${basename}.mif" \
        "$OUTPUT_DIR/${basename}_denoised.mif" \
        -noise "$OUTPUT_DIR/${basename}_noise.nii.gz" \
        -force

    mrconvert \
        "$OUTPUT_DIR/${basename}_denoised.mif" \
        "$OUTPUT_DIR/${basename}_denoised.nii.gz" \
        -force

    mrdegibbs \
        "$OUTPUT_DIR/${basename}_denoised.mif" \
        "$OUTPUT_DIR/${basename}_degibbsed.mif" \
        -force

    mrconvert \
        "$OUTPUT_DIR/${basename}_degibbsed.mif" \
        "$OUTPUT_DIR/${basename}_degibbsed.nii.gz" \
        -force


    # --- EXTRACT B0 and B1000 MEAN IMAGES ---
    dwiextract \
        "$OUTPUT_DIR/${basename}_degibbsed.mif"  -bzero - | \
        mrmath - mean -axis 3 "$OUTPUT_DIR/${basename}_b0_denoised.nii.gz" -force


    dwiextract \
        "$OUTPUT_DIR/${basename}_degibbsed.mif" -no_bzero - | \
        mrmath - mean -axis 3 "$OUTPUT_DIR/${basename}_b1000_denoised.nii.gz" -force


    # extract brain mask with nnunet (conda env activated by 00_run_pipeline.sh)
    # (in the derivatives; on the local disk, copied there at the end of the stack)
    BRAIN_MASK="${BRAIN_MASK_DIR}/${basename}_desc-brain_mask.nii.gz"

    python3 scripts/nnunet_brainmask.py \
        -i "$OUTPUT_DIR/${basename}_b0_denoised.nii.gz" \
        -o "$BRAIN_MASK" \
        --device "cpu"
    

    # --- DILATE BRAIN MASK ---
    DILATED_BRAIN_MASK="$OUTPUT_DIR/${basename}_dilated_brain_mask.nii.gz"
    DILATED2_BRAIN_MASK="$OUTPUT_DIR/${basename}_dilated2_brain_mask.nii.gz"
    fslmaths "${BRAIN_MASK}" -kernel 3D -dilM "${DILATED_BRAIN_MASK}"
    fslmaths "${DILATED_BRAIN_MASK}" -kernel 2D -dilM "${DILATED2_BRAIN_MASK}"


    # --- TOPUP (if a usable reverse phase-encoding fieldmap exists) ---
    TOPUP_OUTPUT_BASENAME="$OUTPUT_DIR/${basename}_topup_results"

    # topup needs the fieldmap on the DWI grid with the opposite phase-encoding polarity. Some
    # raw "PA" fieldmaps were acquired with the same polarity as the DWI: those stacks, like the
    # ones without fieldmap, get their distortion field from the T2 (eddy section below).
    TOPUP_ENABLED=false
    if [[ -f "$RAW_FMAP_NII" && -f "$RAW_FMAP_JSON" ]]; then
        FMAP_CHECK=$(python3 scripts/check_fieldmap.py "${FMAP_CHECK_FILES[@]}")
        IFS='|' read -r FMAP_STATUS _ FMAP_PE_VECTOR FMAP_DETAIL <<< "$FMAP_CHECK"
        echo "Fieldmap check: ${FMAP_STATUS} (${FMAP_DETAIL})"
        if [ "$FMAP_STATUS" = "reversed" ]; then
            TOPUP_ENABLED=true
        else
            echo "WARNING: fieldmap ${basename_fmap} not usable with topup (${FMAP_STATUS}); distortion correction from the T2."
        fi
    else
        FMAP_STATUS="absent"
        FMAP_DETAIL="no ${basename_fmap}_epi.nii.gz/.json"
        echo "WARNING: No corresponding fmap found for ${basename}. Distortion correction from the T2."
    fi
    if [ "$TOPUP_ENABLED" = true ]; then
        DISTORTION_CORRECTION="topup"
    else
        DISTORTION_CORRECTION="t2-registration"
    fi
    note_run "${basename}" "FieldmapCheck=${FMAP_STATUS}" "FieldmapCheckDetail=${FMAP_DETAIL}" \
        "DistortionCorrection=${DISTORTION_CORRECTION}"

    if [ "$TOPUP_ENABLED" = true ]; then

        # extact original b0 from both AP and PA (no preprocessing)
        dwiextract \
            "$OUTPUT_DIR/${basename}.mif" -bzero - | \
             mrmath - mean -axis 3 "$OUTPUT_DIR/${basename}_b0_original.nii.gz" -force

        # merge AP b0 and PA b0; mrcat puts the fieldmap on the voxel axes of the AP b0, even
        # when the two files store their voxels in a different order
        mrcat \
            "$OUTPUT_DIR/${basename}_b0_original.nii.gz" \
            "$RAW_FMAP_NII" \
            "$OUTPUT_DIR/${basename}_b0_pair.nii.gz" \
            -force

        # acqp file for topup: phase-encoding vectors in the voxel axes of the pair (those of
        # the DWI; the fieldmap's as given by check_fieldmap.py) and the readout time of each
        # image. eddy reads it too (EDDY_ACQP below): its row 1 is the DWI.
        DWI_PA_READOUT=$(jq -r '.TotalReadoutTime' "$RAW_FMAP_JSON")
        echo "${DWI_PE_VECTOR} ${DWI_AP_READOUT}" > "$OUTPUT_DIR/${basename}_topup_acqp.txt"
        echo "${FMAP_PE_VECTOR} ${DWI_PA_READOUT}" >> "$OUTPUT_DIR/${basename}_topup_acqp.txt"
        EDDY_ACQP="$OUTPUT_DIR/${basename}_topup_acqp.txt"

        if [ "$EVEN" -eq 0 ]; then
            config_file="b02b0_1.cnf"
        else
            config_file="b02b0.cnf"
        fi

        # run topup
        echo "Running topup..."
        topup \
            --imain="$OUTPUT_DIR/${basename}_b0_pair.nii.gz" \
            --datain="$OUTPUT_DIR/${basename}_topup_acqp.txt" \
            --config="$config_file" \
            --out="${TOPUP_OUTPUT_BASENAME}" \
            --iout="$OUTPUT_DIR/${basename}_b0_pair_unwarped.nii.gz" \
            --fout="$OUTPUT_DIR/${basename}_topup_field.nii.gz" \
            --nthr=64
    else
        # acqp file for eddy without topup: one row, the DWI's vector and readout time (the
        # index file from mrconvert points every volume at row 1). eddy reads the T2-based
        # field (--field, below) with it.
        EDDY_ACQP="$OUTPUT_DIR/${basename}_dwi_acqp.txt"
        echo "${DWI_PE_VECTOR} ${DWI_AP_READOUT}" > "$EDDY_ACQP"
    fi

    # --- BIAS FIELD CORRECTION ---

    N4_CORRECTED_B0="$OUTPUT_DIR/${basename}_b0_n4corrected.nii.gz"
    N4_INITIAL_BIAS_FIELD="$OUTPUT_DIR/${basename}_b0_initial_bias_field.nii.gz"
    N4_FINAL_BIAS_FIELD="$OUTPUT_DIR/${basename}_b0_final_bias_field.nii.gz"

    N4BiasFieldCorrection \
        -d 3 \
        -i "$OUTPUT_DIR/${basename}_b0_denoised.nii.gz" \
        -w "$BRAIN_MASK" \
        -o "[$N4_CORRECTED_B0,$N4_INITIAL_BIAS_FIELD]" \
        -s 2 -b [100,3] -c [1000,0.0]

     # Compute the sum of intensities inside the mask before and after N4
    S_ORIG=$(mrcalc "$OUTPUT_DIR/${basename}_b0_denoised.nii.gz" "$BRAIN_MASK" -mult - | mrmath - sum - -axis 0 | mrmath - sum - -axis 1 | mrmath - sum - -axis 2 | mrdump - | awk '{print $1}')
    S_CORR=$(mrcalc "$N4_CORRECTED_B0" "$BRAIN_MASK" -mult - | mrmath - sum - -axis 0 | mrmath - sum - -axis 1 | mrmath - sum - -axis 2 | mrdump - | awk '{print $1}')

    # Calculate the global intensity scaling factor
    # (parentheses: BSD awk rejects an unparenthesised comparison in a printf list)
    SCALE=$(LC_NUMERIC=C awk "BEGIN {printf \"%.6f\", ($S_ORIG == 0 ? 1.0 : $S_CORR / $S_ORIG)}")

    echo "Original intensity sum: $S_ORIG"
    echo "Corrected intensity sum: $S_CORR"
    echo "Global intensity scale factor: $SCALE"

    # Scale the initial bias field to create the final, intensity-preserving field
    mrcalc "$N4_INITIAL_BIAS_FIELD" "$SCALE" -mult "$N4_FINAL_BIAS_FIELD" -force
    
    # Apply the final scaled bias field to the full denoised DWI series
    mrcalc "$OUTPUT_DIR/${basename}_degibbsed.mif" "$N4_FINAL_BIAS_FIELD" -div "$OUTPUT_DIR/${basename}_biascorr.mif" -force

    mrconvert \
        "$OUTPUT_DIR/${basename}_biascorr.mif" \
        "$OUTPUT_DIR/${basename}_biascorr.nii.gz" \
        -force


    # --- EDDY CORRECTION ---
    MPORDER=$(python3 -c "import nibabel as nib; print(nib.load('$OUTPUT_DIR/${basename}_biascorr.nii.gz').shape[2] - 1)")
    echo "Using mporder = $MPORDER"

    # --initrand=1 seeds the random choice of the voxels (--nvoxhp) on which eddy estimates its
    # hyperparameters; without it, two runs on the same inputs differ from the first estimate on.
    # eddy is still not bit-reproducible with several threads (see the README, Known limitations).
    EDDY_CMD="eddy diffusion \
                --imain=\"$OUTPUT_DIR/${basename}_biascorr.nii.gz\" \
                --mask=\"$DILATED2_BRAIN_MASK\" \
                --index=\"$OUTPUT_DIR/${basename}_eddy_index.txt\" \
                --acqp=\"$EDDY_ACQP\" \
                --bvecs=\"$RAW_BVEC\" \
                --bvals=\"$RAW_BVAL\" \
                --json=\"$SIDECAR\" \
                --out=\"$OUTPUT_DIR/${basename}_dwi_eddycorr\" \
                --repol \
                --ol_nstd=4 \
                --nvoxhp=5000 \
                --initrand=1 \
                --niter=8 \
                --fwhm=10,8,4,2,0,0,0,0 \
                --ol_type=sw \
                --mporder=${MPORDER} \
                --s2v_niter=8 \
                --s2v_lambda=1 \
                --s2v_interp=spline \
                --data_is_shelled \
                --nthr=64 \
                --cnr_maps \
                --residuals \
                --verbose"

    if [[ "$TOPUP_ENABLED" == true ]]; then
        echo "Running eddy with topup correction..."
        EDDY_CMD+=" --topup=\"${TOPUP_OUTPUT_BASENAME}\" \
                    --estimate_move_by_susceptibility \
                    --mbs_niter=20 \
                    --mbs_ksp=10 \
                    --mbs_lambda=10"
    else          
   
        echo "Estimating distortion field with T2..."

        # the T2 and its mask, copied next to the raw files on the local disk
        if [ -n "${LOCAL_STEP_DIR}" ]; then
            for var in T2_IMAGE T2_MASK; do
                if [ -f "${!var}" ]; then
                    cp "${!var}" "${STACK_LOCAL_DIR}/inputs/"
                    printf -v "${var}" '%s' "${STACK_LOCAL_DIR}/inputs/$(basename "${!var}")"
                fi
            done
        fi

        # extract the b0
        dwiextract \
            "$OUTPUT_DIR/${basename}_biascorr.mif" -bzero - | \
             mrmath - mean -axis 3 "$OUTPUT_DIR/${basename}_b0_for_T2.nii.gz" -force

        fslmaths "$OUTPUT_DIR/${basename}_b0_for_T2.nii.gz" -mul "${BRAIN_MASK}" "$OUTPUT_DIR/${basename}_b0_for_T2_masked.nii.gz"

        # flirt T2 to b0
        flirt \
            -in "$T2_IMAGE" \
            -ref "$OUTPUT_DIR/${basename}_b0_for_T2_masked.nii.gz" \
            -out "$OUTPUT_DIR/${basename}_T2_to_b0_flirt.nii.gz" \
            -omat "$OUTPUT_DIR/${basename}_T2_to_b0_flirt.mat" \
            -dof 6 \
            -bins 64 \
            -interp spline \
            -searchrx -180 180 -searchry -180 180 -searchrz -180 180 \

        flirt \
            -in "$T2_MASK" \
            -ref "$OUTPUT_DIR/${basename}_b0_for_T2_masked.nii.gz" \
            -out "$OUTPUT_DIR/${basename}_T2_in_b0_mask.nii.gz" \
            -init "$OUTPUT_DIR/${basename}_T2_to_b0_flirt.mat" \
            -applyxfm \
            -interp nearestneighbour

        # fnirt b0 to registered T2
        fnirt \
            --ref="$OUTPUT_DIR/${basename}_T2_to_b0_flirt.nii.gz" \
            --in="$OUTPUT_DIR/${basename}_b0_for_T2_masked.nii.gz" \
            --refmask="$OUTPUT_DIR/${basename}_T2_in_b0_mask.nii.gz" \
            --inmask="${BRAIN_MASK}" \
            --iout="$OUTPUT_DIR/${basename}_fnirt_non_linear_Image.nii.gz" \
            --cout="$OUTPUT_DIR/${basename}_fnirt_non_linear_warpcoef.nii.gz" \
            --fout="$OUTPUT_DIR/${basename}_fnirt_non_linear_field.nii.gz" \
            --subsamp=4,2,2,1 \
            --miter=5,5,5,10 \
            --infwhm=2,1,0,0 \
            --reffwhm=2,1,0,0 \
            --warpres=10,10,10 \
            --splineorder=3 \
            --intmod=global_linear \
            --regmod=bending_energy \
            --lambda=100,80,70,50 \
            --verbose

        # extact warp field in the PE direction

        fslsplit "$OUTPUT_DIR/${basename}_fnirt_non_linear_field.nii.gz" "$OUTPUT_DIR/${basename}_fnirt_non_linear_field_comp" -t
        fslmaths "$OUTPUT_DIR/${basename}_fnirt_non_linear_field_comp0000.nii.gz" -mul 0 "$OUTPUT_DIR/${basename}_zero.nii.gz"

        if [ "${DWI_AP_DIR}" == "i" ] || [ "${DWI_AP_DIR}" == "i-" ]; then
            DISP_FIELD_COMPONENT="$OUTPUT_DIR/${basename}_fnirt_non_linear_field_comp0000.nii.gz"
            fslmerge \
                -t "$OUTPUT_DIR/${basename}_fnirt_non_linear_field_PE.nii.gz" \
                $DISP_FIELD_COMPONENT \
                "$OUTPUT_DIR/${basename}_zero.nii.gz" \
                "$OUTPUT_DIR/${basename}_zero.nii.gz"

        elif [ "${DWI_AP_DIR}" == "j" ] || [ "${DWI_AP_DIR}" == "j-" ]; then
            DISP_FIELD_COMPONENT="$OUTPUT_DIR/${basename}_fnirt_non_linear_field_comp0001.nii.gz"
            fslmerge \
                -t "$OUTPUT_DIR/${basename}_fnirt_non_linear_field_PE.nii.gz" \
                "$OUTPUT_DIR/${basename}_zero.nii.gz" \
                $DISP_FIELD_COMPONENT \
                "$OUTPUT_DIR/${basename}_zero.nii.gz"

        elif [ "${DWI_AP_DIR}" == "k" ] || [ "${DWI_AP_DIR}" == "k-" ]; then
            DISP_FIELD_COMPONENT="$OUTPUT_DIR/${basename}_fnirt_non_linear_field_comp0002.nii.gz"
            fslmerge \
                -t "$OUTPUT_DIR/${basename}_fnirt_non_linear_field_PE.nii.gz" \
                "$OUTPUT_DIR/${basename}_zero.nii.gz" \
                "$OUTPUT_DIR/${basename}_zero.nii.gz" \
                $DISP_FIELD_COMPONENT
        fi

        # off-resonance field in Hz for eddy --field. FNIRT's displacement is in mm, and eddy reads
        # field x readout time as a shift in voxels along the phase encoding, so
        #   field = displacement / (voxel size along PE x TotalReadoutTime),
        # with the sign of the PE polarity: the same convention as <run>_dwi_acqp.txt (voxel axes
        # as stored), so that eddy moves each voxel by FNIRT's displacement.
        case "${DWI_AP_DIR:0:1}" in i) PE_AXIS=0 ;; j) PE_AXIS=1 ;; k) PE_AXIS=2 ;; esac
        PE_VOXEL_SIZE=$(python3 -c "import nibabel as nib; print(f\"{float(nib.load('$OUTPUT_DIR/${basename}_biascorr.nii.gz').header.get_zooms()[${PE_AXIS}]):.6g}\")")
        echo "T2-based field: displacement / (${PE_VOXEL_SIZE} mm x ${DWI_AP_READOUT} s)"
        OFF_RESONANCE_FIELD="$OUTPUT_DIR/${basename}_off_resonance_field_hz.nii.gz"
        if [[ $DWI_AP_DIR == *"-"* ]]; then
            fslmaths "${DISP_FIELD_COMPONENT}" -div "${PE_VOXEL_SIZE}" -div "${DWI_AP_READOUT}" -mul -1 "${OFF_RESONANCE_FIELD}"
        else
            fslmaths "${DISP_FIELD_COMPONENT}" -div "${PE_VOXEL_SIZE}" -div "${DWI_AP_READOUT}" "${OFF_RESONANCE_FIELD}"
        fi

        # apply warp field to data for QC
        applywarp \
            -i "$OUTPUT_DIR/${basename}_b0_for_T2.nii.gz" \
            -r "$OUTPUT_DIR/${basename}_T2_to_b0_flirt.nii.gz" \
            -w "$OUTPUT_DIR/${basename}_fnirt_non_linear_field_PE.nii.gz" \
            -o "$OUTPUT_DIR/${basename}_b0_for_T2_distorted_PE.nii.gz"  \
            --interp=spline

        # call eddy with field
        EDDY_CMD+=" --field=${OUTPUT_DIR}/${basename}_off_resonance_field_hz \
                    --estimate_move_by_susceptibility \
                    --mbs_niter=20 \
                    --mbs_ksp=10 \
                    --mbs_lambda=10"
    fi
    
    # Execute the constructed eddy command
    eval $EDDY_CMD

    # the interpolation with eddy uses spline, negative number can appear, set them to zero
    fslmaths "$OUTPUT_DIR/${basename}_dwi_eddycorr.nii.gz" -thr 0 "$OUTPUT_DIR/${basename}_dwi_eddycorr.nii.gz"

    # --- Final Image and Gradient Extraction ---
    EDDY_ROTATED_BVECS="$OUTPUT_DIR/${basename}_dwi_eddycorr.eddy_rotated_bvecs"
    mrconvert "$OUTPUT_DIR/${basename}_dwi_eddycorr.nii.gz" \
              "$OUTPUT_DIR/${basename}_dwi_final.mif" \
              -fslgrad "$EDDY_ROTATED_BVECS" "$RAW_BVAL" \
              -json_import "$SIDECAR" \
              -export_grad_mrtrix "$OUTPUT_DIR/${basename}_gradients.b" \
              -force

    awk 'NR==1{print}; NR>1{$4=sprintf("%.0f", $4); print}' "$OUTPUT_DIR/${basename}_gradients.b" > "$OUTPUT_DIR/${basename}_gradients_rounded.b"

    # Run eddy QC (a report only: a failure is recorded, the stack goes on)
    echo "Running eddy QC..."
    rm -rf "$OUTPUT_DIR/${basename}_dwi_eddycorr.qc"
    if ! eddy_quad \
        "$OUTPUT_DIR/${basename}_dwi_eddycorr" \
        -idx "$OUTPUT_DIR/${basename}_eddy_index.txt" \
        -par "$EDDY_ACQP" \
        -m "$BRAIN_MASK" \
        -b "$RAW_BVAL" \
        -g "$EDDY_ROTATED_BVECS" \
        -j "$SIDECAR"; then
        echo "WARNING: eddy_quad failed for ${basename}; no QC report, the stack goes on." >&2
        note_run "${basename}" "EddyQC=failed"
    fi

    # extract avg b0 and b1000
    dwiextract "$OUTPUT_DIR/${basename}_dwi_final.mif" -bzero - | mrmath - mean -axis 3 "$OUTPUT_DIR/${basename}_final_b0.nii.gz" -force
    dwiextract "$OUTPUT_DIR/${basename}_dwi_final.mif" -no_bzero - | mrmath - mean -axis 3 "$OUTPUT_DIR/${basename}_final_b1000.nii.gz" -force 

    # --- Copy the outputs of the stack back ---
    if [ -n "${LOCAL_STEP_DIR}" ]; then
        echo "Copying the outputs of ${basename} back to ${SHARED_OUTPUT_DIR} ($(du -sk "${STACK_LOCAL_DIR}/work" | awk '{printf "%.2f", $1 / 1048576}') GB)"
        # the QC report replaces the one of an earlier run, as it does in the working folder
        rm -rf "${SHARED_OUTPUT_DIR}/${basename}_dwi_eddycorr.qc"
        local_disk_copy_back "${STACK_LOCAL_DIR}/work" "${SHARED_OUTPUT_DIR}"
        mkdir -p "${SHARED_BRAIN_MASK_DIR}"
        local_disk_copy_back "${STACK_LOCAL_DIR}/derivatives" "${SHARED_BRAIN_MASK_DIR}"
        rm -rf "${STACK_LOCAL_DIR}"
    fi

    echo "✅ Finished preprocessing: ${basename}"

done