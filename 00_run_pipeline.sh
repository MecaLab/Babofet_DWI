#!/bin/bash
set -e -u -o pipefail # Fail on error, undefined variable, or pipe failure

# ==============================================================================
# MASTER SCRIPT FOR FETAL DWI RECONSTRUCTION PIPELINE
# ==============================================================================

# --- USER CONFIGURATION ---

if [ "$#" -ne 2 ]; then
    echo "Usage: $0 <SUBJECT_ID> <SESSION_ID>"
    exit 1
fi

export SUBJECT_ID="$1"
export SESSION_ID="$2"
source 'config/config.sh'

# --- Software environment ---
# Modules (FSL, MRtrix, ANTs, Singularity), then the conda env of the pipeline in front of
# them, set up once here so that every step inherits it (an activation inside a step would end
# with the step). scripts/check_environment.sh then checks commands, versions, Python packages
# and weights, and stops the run if something is wrong.
source scripts/setup_environment.sh || exit 1
bash scripts/check_environment.sh

export SESSION_BASENAME="${SUBJECT_ID}_${SESSION_ID}_dir-AP"
export SESSION_BASENAME_NODIR="${SUBJECT_ID}_${SESSION_ID}"

export SESSION_RAW_DATA_DIR="${RAWDATA_DIR}/${SUBJECT_ID}/${SESSION_ID}/dwi"
export SESSION_FMAP_DATA_DIR="${RAWDATA_DIR}/${SUBJECT_ID}/${SESSION_ID}/fmap"
export T2W_RECONSTRUCTED="${DERIVATIVES_DIR}/niftymic/${SUBJECT_ID}/${SESSION_ID}/anat/${SUBJECT_ID}_${SESSION_ID}_rec-niftymic_desc-brain_T2w.nii.gz"
export T2W_RECONSTRUCTED_BG="${DERIVATIVES_DIR}/niftymic/${SUBJECT_ID}/${SESSION_ID}/anat/${SUBJECT_ID}_${SESSION_ID}_rec-niftymic_desc-brainbg_T2w.nii.gz"
export T2W_RECONSTRUCTED_MASK="${DERIVATIVES_DIR}/niftymic/${SUBJECT_ID}/${SESSION_ID}/anat/${SUBJECT_ID}_${SESSION_ID}_rec-niftymic_desc-brain_mask.nii.gz"

# --- Tissue segmentation brought into DWI space by step 7 (TISSUE_SEGMENTATION_SOURCE) ---
# Found here, so that a missing one shows at the start of the log; step 7 stops with the
# error. derivatives/manualseg spells its files two ways: ..._dseg_manual and ..._dseg-manual.
SEG_PREFIX="${SUBJECT_ID}_${SESSION_ID}_desc-longiseg_dseg"
T2W_RECONSTRUCTED_TISSUES=""
TISSUE_SEGMENTATION_PROBLEM=""
case "${TISSUE_SEGMENTATION_SOURCE}" in
    manualseg)
        SEG_DIR="${DERIVATIVES_DIR}/manualseg/${SUBJECT_ID}/${SESSION_ID}/anat"
        SEG_FOUND=()
        for f in "${SEG_DIR}/${SEG_PREFIX}_manual.nii.gz" "${SEG_DIR}/${SEG_PREFIX}-manual.nii.gz"; do
            if [ -f "$f" ]; then
                SEG_FOUND+=("$f")
            fi
        done
        if [ "${#SEG_FOUND[@]}" -eq 0 ]; then
            TISSUE_SEGMENTATION_PROBLEM="no manual segmentation ${SEG_PREFIX}_manual.nii.gz (or ${SEG_PREFIX}-manual.nii.gz) in ${SEG_DIR}"
        elif [ "${#SEG_FOUND[@]}" -eq 2 ] && ! cmp -s "${SEG_FOUND[0]}" "${SEG_FOUND[1]}"; then
            TISSUE_SEGMENTATION_PROBLEM="two different manual segmentations in ${SEG_DIR}: $(basename "${SEG_FOUND[0]}") and $(basename "${SEG_FOUND[1]}")"
        else
            T2W_RECONSTRUCTED_TISSUES="${SEG_FOUND[0]}"
        fi
        ;;
    longiseg)
        T2W_RECONSTRUCTED_TISSUES="${DERIVATIVES_DIR}/longiseg/${SUBJECT_ID}/${SESSION_ID}/anat/${SEG_PREFIX}.nii.gz"
        if [ ! -f "${T2W_RECONSTRUCTED_TISSUES}" ]; then
            TISSUE_SEGMENTATION_PROBLEM="no LongiSeg segmentation ${T2W_RECONSTRUCTED_TISSUES}"
            T2W_RECONSTRUCTED_TISSUES=""
        fi
        ;;
    *)
        echo "ERROR: TISSUE_SEGMENTATION_SOURCE in config/config.sh must be manualseg or longiseg, not '${TISSUE_SEGMENTATION_SOURCE}'" >&2
        exit 1
        ;;
esac
if [ -n "${TISSUE_SEGMENTATION_PROBLEM}" ]; then
    TISSUE_SEGMENTATION_PROBLEM+=" (TISSUE_SEGMENTATION_SOURCE=${TISSUE_SEGMENTATION_SOURCE}, config/config.sh)"
    echo "WARNING: ${TISSUE_SEGMENTATION_PROBLEM}: step 7 will stop." >&2
fi
export T2W_RECONSTRUCTED_TISSUES TISSUE_SEGMENTATION_SOURCE TISSUE_SEGMENTATION_PROBLEM

# --- Large temporaries of the working folder (BABOFET_KEEP_TEMPORARIES, config/config.sh) ---
case "${BABOFET_KEEP_TEMPORARIES}" in
    0) TEMPORARIES_TEXT="deleted at the end of a successful run (BABOFET_KEEP_TEMPORARIES=0)" ;;
    1) TEMPORARIES_TEXT="kept (BABOFET_KEEP_TEMPORARIES=1)" ;;
    *)
        echo "ERROR: BABOFET_KEEP_TEMPORARIES must be 0 or 1, not '${BABOFET_KEEP_TEMPORARIES}'" >&2
        exit 1
        ;;
esac

# --- Threads of step 6 (NTHR, from BABOFET_THREADS: config/config.sh) ---
case "${NTHR}" in
    ''|*[!0-9]*|0*)
        echo "ERROR: BABOFET_THREADS must be a positive integer, not '${NTHR}'" >&2
        exit 1
        ;;
esac

# --- Raw runs left out (EXCLUDE_RUNS_FILE): the table is checked whole, the run stops if
# it is missing or invalid. Step 1 skips the runs of EXCLUDED_RUNS (space-separated).
EXCLUDED_RUNS_TABLE=""
if [ -n "${EXCLUDE_RUNS_FILE}" ]; then
    EXCLUDED_RUNS_TABLE=$(python3 scripts/exclude_runs.py "${EXCLUDE_RUNS_FILE}" \
                                  --session "${SUBJECT_ID}_${SESSION_ID}") || exit 1
fi
EXCLUDED_RUNS=""
while IFS=$'\t' read -r run _; do
    if [ -n "${run}" ]; then
        EXCLUDED_RUNS+="${run} "
    fi
done <<< "${EXCLUDED_RUNS_TABLE}"
export EXCLUDED_RUNS="${EXCLUDED_RUNS% }"


export OUTPUT_DIR=${OUTPUT_TMP_DIR}/${SUBJECT_ID}/${SESSION_ID}
export DERIVATIVES_OUTPUT_DIR_SVRTK="${DERIVATIVES_DIR}/svrtk/${SUBJECT_ID}/${SESSION_ID}/dwi"
export DERIVATIVES_OUTPUT_DIR_SVRTK_XFM="${DERIVATIVES_DIR}/svrtk/${SUBJECT_ID}/${SESSION_ID}/xfm"
export DERIVATIVES_OUTPUT_DIR_MRTRIX="${DERIVATIVES_DIR}/mrtrix/${SUBJECT_ID}/${SESSION_ID}/dwi"
export DERIVATIVES_OUTPUT_DIR_CSD="${DERIVATIVES_DIR}/csd/${SUBJECT_ID}/${SESSION_ID}/dwi"

mkdir -p "${OUTPUT_DIR}"
mkdir -p "${DERIVATIVES_OUTPUT_DIR_SVRTK}"
mkdir -p "${DERIVATIVES_OUTPUT_DIR_SVRTK_XFM}"
mkdir -p "${DERIVATIVES_OUTPUT_DIR_MRTRIX}"
mkdir -p "${DERIVATIVES_OUTPUT_DIR_CSD}"


export detected_stacks=( $(ls "${SESSION_RAW_DATA_DIR}"/${SUBJECT_ID}_${SESSION_ID}_*run-*_dwi.nii.gz 2>/dev/null | sort) )
stack_count=${#detected_stacks[@]}

# --- Provenance (scripts/provenance.py) ---
# One record per session: code version, tools, containers, configuration, inputs, steps
# and outputs. Kept in the working folder and copied next to the derivatives at the end.
# The run refuses to start if the pipeline has uncommitted changes, unless
# BABOFET_ALLOW_DIRTY=1 (the record then says so).
PIPELINE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
provenance() { python3 "${PIPELINE_DIR}/scripts/provenance.py" "$@"; }

# --- One run at a time per session (scripts/session_lock.py) ---
# The lock of the working folder is taken before anything is written there. If another run
# holds it (or, below, if the provenance record belongs to a run that is still alive), this run
# stops at once with exit code 75, without touching the folder. A lock whose holder has ended
# is broken; one whose holder cannot be checked only with BABOFET_BREAK_LOCK=1.
EXIT_SESSION_BUSY=75
LOCK_OPTIONS=()
if [ "${BABOFET_BREAK_LOCK:-0}" = "1" ]; then
    LOCK_OPTIONS+=(--break-unknown)
fi
LOCK_TOKEN=$(python3 "${PIPELINE_DIR}/scripts/session_lock.py" acquire --dir "${OUTPUT_DIR}" \
                 --subject "${SUBJECT_ID}" --session "${SESSION_ID}" --pid "$$" \
                 ${LOCK_OPTIONS[@]+"${LOCK_OPTIONS[@]}"}) || {
    code=$?
    if [ "${code}" -eq 4 ]; then
        exit "${EXIT_SESSION_BUSY}"
    fi
    echo "ERROR: could not take the lock of ${OUTPUT_DIR} (session_lock.py exit code ${code})" >&2
    exit 1
}
release_lock() {
    python3 "${PIPELINE_DIR}/scripts/session_lock.py" release --dir "${OUTPUT_DIR}" \
        --token "${LOCK_TOKEN}" || echo "WARNING: could not release the lock of ${OUTPUT_DIR}" >&2
}
PROVENANCE_STARTED=0
on_exit() {  # on exit, success or failure: close this run's provenance record, release the lock
    local code=$?
    trap - EXIT
    trap '' TERM INT  # a second signal must not stop the closing (provenance.py inherits this)
    if [ "${PROVENANCE_STARTED}" = "1" ]; then  # the record is closed only if this run wrote it
        close_provenance "${code}" || true
    fi
    release_lock || true
    exit "${code}"
}
trap on_exit EXIT
trap 'exit 143' TERM
trap 'exit 130' INT

export PROVENANCE_FILE="${OUTPUT_DIR}/${SESSION_BASENAME_NODIR}_provenance.json"
PROVENANCE_NAME="${SESSION_BASENAME_NODIR}_desc-babofetdwi_provenance.json"
PROVENANCE_COPY_SVRTK="${DERIVATIVES_DIR}/svrtk/${SUBJECT_ID}/${SESSION_ID}/${PROVENANCE_NAME}"
PROVENANCE_COPY_MRTRIX="${DERIVATIVES_DIR}/mrtrix/${SUBJECT_ID}/${SESSION_ID}/${PROVENANCE_NAME}"
PROVENANCE_COPY_CSD="${DERIVATIVES_DIR}/csd/${SUBJECT_ID}/${SESSION_ID}/${PROVENANCE_NAME}"

PROVENANCE_OPTIONS=()
if [ "${BABOFET_ALLOW_DIRTY:-0}" = "1" ]; then
    PROVENANCE_OPTIONS+=(--allow-dirty)
fi
if [ "${BABOFET_BREAK_LOCK:-0}" = "1" ]; then
    PROVENANCE_OPTIONS+=(--break-unknown)
fi
PROVENANCE_INPUTS=()
while IFS= read -r f; do
    PROVENANCE_INPUTS+=("$f")
done < <(ls "${SESSION_RAW_DATA_DIR}"/${SUBJECT_ID}_${SESSION_ID}_*run-*_dwi.* \
            "${SESSION_FMAP_DATA_DIR}"/* 2>/dev/null | sort)
PROVENANCE_INPUTS+=("${T2W_RECONSTRUCTED}" "${T2W_RECONSTRUCTED_MASK}")
if [ -n "${T2W_RECONSTRUCTED_TISSUES}" ]; then
    PROVENANCE_INPUTS+=("${T2W_RECONSTRUCTED_TISSUES}")
fi
PROVENANCE_CONFIG=("${PIPELINE_DIR}/config/config.sh" "${PIPELINE_DIR}/config/env_setup.sh")
if [ -n "${EXCLUDE_RUNS_FILE}" ]; then
    PROVENANCE_CONFIG+=("${EXCLUDE_RUNS_FILE}")
fi

CURRENT_STEP=""
run_step() {  # run_step <script.sh>: run one step and record its start, end and status
    CURRENT_STEP="${1%.sh}"
    provenance step --file "${PROVENANCE_FILE}" --name "${CURRENT_STEP}" --status started
    bash "./$1"
    provenance step --file "${PROVENANCE_FILE}" --name "${CURRENT_STEP}" --status finished
    CURRENT_STEP=""
}

close_provenance() {  # close_provenance <exit code>: close the record and copy it (on_exit)
    local code="$1"
    local status=finished
    local extra=()
    if [ "${code}" -ne 0 ]; then
        status=failed
        if [ -n "${CURRENT_STEP}" ]; then
            extra=(--failed-step "${CURRENT_STEP}")
        fi
    fi
    provenance end --file "${PROVENANCE_FILE}" --if-started-by "$$" --status "${status}" \
        ${extra[@]+"${extra[@]}"} \
        --outputs "${DERIVATIVES_OUTPUT_DIR_SVRTK}" "${DERIVATIVES_OUTPUT_DIR_SVRTK_XFM}" \
                  "${DERIVATIVES_OUTPUT_DIR_MRTRIX}" "${DERIVATIVES_OUTPUT_DIR_CSD}" \
        --copy-to "${PROVENANCE_COPY_SVRTK}" "${PROVENANCE_COPY_MRTRIX}" "${PROVENANCE_COPY_CSD}" \
        --dataset "${DERIVATIVES_DIR}/svrtk=svrtk pipeline" \
                  "${DERIVATIVES_DIR}/mrtrix=mrtrix (Babofet_DWI tensor fit)" \
                  "${DERIVATIVES_DIR}/csd=csd (Babofet_DWI constrained spherical deconvolution)" \
        || echo "provenance: could not close the record ${PROVENANCE_FILE}" >&2
}

PROVENANCE_STARTED=1  # from here on, a signal may come after the record is written
provenance start --file "${PROVENANCE_FILE}" --pipeline-dir "${PIPELINE_DIR}" \
    --subject "${SUBJECT_ID}" --session "${SESSION_ID}" \
    ${PROVENANCE_OPTIONS[@]+"${PROVENANCE_OPTIONS[@]}"} \
    --config "${PROVENANCE_CONFIG[@]}" \
    --container "${mirtk_path}" "${svrtk_path}" \
    --input "${PROVENANCE_INPUTS[@]}" || {
    code=$?
    if [ "${code}" -eq 4 ]; then
        exit "${EXIT_SESSION_BUSY}"
    fi
    exit "${code}"
}

# the excluded runs of the session, with their reasons, under "Runs" of the record
while IFS=$'\t' read -r run reason date decided_by; do
    if [ -n "${run}" ]; then
        if [ ! -f "${SESSION_RAW_DATA_DIR}/${run}_dwi.nii.gz" ]; then
            echo "WARNING: excluded run ${run} has no raw file ${SESSION_RAW_DATA_DIR}/${run}_dwi.nii.gz" >&2
        fi
        provenance note --file "${PROVENANCE_FILE}" --run "${run}" --set "Excluded=true" \
            "ExclusionReason=${reason}" "ExclusionDate=${date}" "ExclusionDecidedBy=${decided_by}" \
            || echo "WARNING: could not write to the provenance record ${PROVENANCE_FILE}" >&2
    fi
done <<< "${EXCLUDED_RUNS_TABLE}"

# --- Execute Pipeline Steps ---

echo "========================================="
echo "STARTING BABOFET DWI PIPELINE"
echo "========================================="
echo "Subject: ${SUBJECT_ID}"
echo "Session: ${SESSION_ID}"
echo "Number of stacks: ${stack_count}, excluded: ${EXCLUDED_RUNS:-none}"
echo "Tissue segmentation (${TISSUE_SEGMENTATION_SOURCE}): ${T2W_RECONSTRUCTED_TISSUES:-not found}"
echo "Large temporaries: ${TEMPORARIES_TEXT}"
echo "Threads of step 6: ${NTHR}"
echo "-----------------------------------------"

echo "STEP 1: Preprocessing individual DWI stacks..."
run_step 01_preprocess_stacks.sh
echo "✅ STEP 1 complete."
echo "-----------------------------------------"

echo "STEP 1a: Extracting brain mask..."
run_step 01a_brain_extraction.sh
echo "✅ STEP 1a complete."
echo "-----------------------------------------"

echo "STEP 2: Registering stacks to reference..."
run_step 02_register_stacks.sh
echo "✅ STEP 2 complete."
echo "-----------------------------------------"

echo "STEP 3a: Reconstructing high-resolution b0 volume..."
run_step 03a_reconstruct_b0.sh
echo "✅ STEP 3a complete."
echo "-----------------------------------------"

echo "STEP 3b: Reconstructing high-resolution b1000 volume..."
run_step 03b_reconstruct_b1000.sh
echo "✅ STEP 3b complete."
echo "-----------------------------------------"

echo "STEP 4: Aligning reconstructed volumes to T2 template..."
run_step 04_align_to_t2.sh
echo "✅ STEP 4 complete."
echo "-----------------------------------------"

echo "STEP 5: Reconstructing high-resolution DWI signal..."
run_step 05_reconstruct_dwi.sh
echo "✅ STEP 5 complete."
echo "-----------------------------------------"

echo "STEP 6: Fitting tensor and FOD..."
run_step 06_fit_tensor.sh
echo "✅ STEP 6 complete."
echo "-----------------------------------------"

echo "STEP 7: Propagating masks..."
run_step 07_mask_propagation.sh
echo "✅ STEP 7 complete."
echo "-----------------------------------------"

# --- Large temporaries: every step has succeeded, delete them (or, with
# BABOFET_KEEP_TEMPORARIES=1, only list them); the record lists them with their sizes ---
TEMPORARIES_OPTIONS=()
if [ "${BABOFET_KEEP_TEMPORARIES}" = "1" ]; then
    TEMPORARIES_OPTIONS+=(--keep)
fi
python3 "${PIPELINE_DIR}/scripts/temporaries.py" clean --dir "${OUTPUT_DIR}" \
    --session-basename "${SESSION_BASENAME}" --file "${PROVENANCE_FILE}" \
    ${TEMPORARIES_OPTIONS[@]+"${TEMPORARIES_OPTIONS[@]}"} \
    || echo "WARNING: some temporaries of ${OUTPUT_DIR} were not deleted" >&2
echo "-----------------------------------------"

#echo "STEP 9: Tractography..."
#run_step 09_tractography.sh
#echo "✅ STEP 9 complete."
#echo "-----------------------------------------"

echo "========================================="
echo "PIPELINE FINISHED SUCCESSFULLY!"
echo "========================================="