#!/bin/bash
# ==============================================================================
# TESTS: STEPS 1 AND 5 ON THE NODE'S LOCAL DISK (#29)
# ==============================================================================
#
# usage: bash tests/local_disk/run_tests.sh        (from anywhere; KEEP_SANDBOX=1 keeps the files)
#
# Runs 01_preprocess_stacks.sh and 05_reconstruct_dwi.sh on a synthetic session (make_data.py),
# with the external tools replaced by stub_tool.sh (MRtrix, FSL, ANTs, singularity) and nnU-Net
# by a copy, in a sandbox under $TMPDIR: no cluster, no shared storage, no container. Python
# (nibabel, numpy) and jq are the real ones: the steps read image headers, the fieldmap check
# and the provenance notes run as in a real run.
#
# Checked, for each step:
#   - the local mode writes the same files with the same contents as the working-folder mode
#     (BABOFET_LOCAL_DIR=), the same derivatives and the same provenance notes; in local mode,
#     no tool is given a path in the dataset (the stubs record any such argument);
#   - the local folder is removed after a success, a failing command and SIGTERM;
#   - not enough local space, or a folder that cannot be written: the step stops with an error
#     before any tool runs, and the working folder is left as it was;
#   - step 1: one stack at a time (a failure in the second stack keeps the first one's
#     outputs), excluded runs, the QC report replaced as in the working folder;
#   - step 5: its temporaries are deleted on the local disk and recorded (Where), and after the
#     end-of-run clean-up the working folders of both modes are identical; with
#     BABOFET_KEEP_TEMPORARIES=1 they are identical at once; a missing input stops the step.
# ==============================================================================
set -u -o pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO=$(cd "${HERE}/../.." && pwd)
SANDBOX=$(mktemp -d "${TMPDIR:-/tmp}/babofet-local-disk-tests-XXXXXX")
if [ "${KEEP_SANDBOX:-0}" = "1" ]; then
    echo "Sandbox (kept): ${SANDBOX}"
else
    trap 'rm -rf "${SANDBOX}"' EXIT
fi

PASSED=0
FAILED=0
check() {  # check DESCRIPTION COMMAND...: one assertion
    local description="$1"
    shift
    if "$@" > /dev/null 2>&1; then
        PASSED=$((PASSED + 1)); echo "  ok    ${description}"
    else
        FAILED=$((FAILED + 1)); echo "  FAIL  ${description}"
    fi
}
equal() { [ "$1" = "$2" ]; }
empty_dir() { [ -d "$1" ] && [ -z "$(ls -A "$1")" ]; }
log_has() { grep -q -- "$1" "${CASE}/log.txt"; }
no_calls() { ! grep -q -v $'^df\t' "${STUB_LOG}"; }  # (df: the space check itself)
no_violations() { [ ! -s "${STUB_VIOLATIONS}" ]; }
listing() { (cd "$1" && find . -mindepth 1 ! -name '*_provenance.json' | LC_ALL=C sort); }
same_tree() {  # same files, folders and contents (provenance records left out)
    [ "$(listing "$1")" = "$(listing "$2")" ] || return 1
    local f
    while IFS= read -r f; do
        if [ -f "$1/${f}" ]; then
            cmp -s "$1/${f}" "$2/${f}" || return 1
        fi
    done < <(listing "$1")
}
json_get() {  # json_get FILE PYTHON-EXPRESSION-ON-r
    python3 -c 'import json, sys; r = json.load(open(sys.argv[1])); print(eval(sys.argv[2]))' "$1" "$2"
}

# --- the code: a copy of the clone, with the dataset root from the test, nnU-Net replaced ---
CODE="${SANDBOX}/code"
mkdir -p "${CODE}"
cp -R "${REPO}"/*.sh "${REPO}/config" "${REPO}/scripts" "${CODE}/"
python3 - "${CODE}/config/config.sh" <<'EOF'
import re, sys
path = sys.argv[1]
text = open(path).read()
text, n = re.subn(r"(?m)^BABOFET_BIDS_DIR=.*$", 'BABOFET_BIDS_DIR="${TEST_BIDS_DIR:?}"', text)
assert n == 1, "BABOFET_BIDS_DIR not found in config/config.sh"
open(path, "w").write(text)
EOF
cat > "${CODE}/scripts/nnunet_brainmask.py" <<'EOF'
import os, shutil, sys
out = sys.argv[sys.argv.index("-o") + 1]
for folder in os.environ.get("STUB_FORBIDDEN", "").split(":"):
    if folder and folder in out:
        with open(os.environ["STUB_VIOLATIONS"], "a") as f:
            f.write("nnunet_brainmask.py\t{}\n".format(out))
os.makedirs(os.path.dirname(out), exist_ok=True)
shutil.copy(os.environ["STUB_TEMPLATE"], out)
EOF

# --- the stub tools, first on the PATH ---
BIN="${SANDBOX}/bin"
mkdir -p "${BIN}"
for tool in mrconvert dwidenoise mrdegibbs dwiextract mrmath mrcalc mrcat mrdump fslmaths \
            N4BiasFieldCorrection topup eddy eddy_quad flirt fnirt fslsplit fslmerge applywarp \
            fslval realpath df singularity; do
    ln -s "${HERE}/stub_tool.sh" "${BIN}/${tool}"
done
export PATH="${BIN}:${PATH}"
export STUB_TEMPLATE="${SANDBOX}/template4d.nii.gz"

# --- the synthetic session ---
python3 "${HERE}/make_data.py" "${SANDBOX}/pristine" "${STUB_TEMPLATE}" || { echo "make_data.py failed"; exit 1; }

RUN01=sub-T_ses-01_dir-AP_run-01
RUN02=sub-T_ses-01_dir-AP_run-02

setup_case() {  # setup_case NAME: a fresh copy of the dataset and the environment of a run
    CASE="${SANDBOX}/cases/$1"
    echo "[$1]"
    mkdir -p "${CASE}/local"
    cp -R "${SANDBOX}/pristine" "${CASE}/bids"
    local bids="${CASE}/bids"
    export TEST_BIDS_DIR="${bids}"
    export SUBJECT_ID=sub-T SESSION_ID=ses-01
    export SESSION_BASENAME=sub-T_ses-01_dir-AP SESSION_BASENAME_NODIR=sub-T_ses-01
    export SESSION_RAW_DATA_DIR="${bids}/sourcedata/raw/sub-T/ses-01/dwi"
    export SESSION_FMAP_DATA_DIR="${bids}/sourcedata/raw/sub-T/ses-01/fmap"
    local anat="${bids}/derivatives/niftymic/sub-T/ses-01/anat/sub-T_ses-01_rec-niftymic_desc-brain"
    export T2W_RECONSTRUCTED="${anat}_T2w.nii.gz" T2W_RECONSTRUCTED_MASK="${anat}_mask.nii.gz"
    export EXCLUDED_RUNS=""
    export OUTPUT_DIR="${bids}/derivatives/intermediate/svrtk/sub-T/ses-01"
    export DERIVATIVES_OUTPUT_DIR_SVRTK="${bids}/derivatives/svrtk/sub-T/ses-01/dwi"
    mkdir -p "${OUTPUT_DIR}" "${DERIVATIVES_OUTPUT_DIR_SVRTK}"
    export PROVENANCE_FILE="${OUTPUT_DIR}/sub-T_ses-01_provenance.json"
    echo '{}' > "${PROVENANCE_FILE}"
    export BABOFET_LOCAL_DIR="${CASE}/local"
    export BABOFET_KEEP_TEMPORARIES=0
    export STUB_LOG="${CASE}/calls.log" STUB_VIOLATIONS="${CASE}/violations.log"
    export STUB_SLEEP_MARK="${CASE}/sleeping"
    unset STUB_FORBIDDEN STUB_FAIL STUB_FAIL_ARG STUB_SLEEP STUB_DF_FREE_KB
    : > "${STUB_LOG}"
    : > "${STUB_VIOLATIONS}"
}
forbid_dataset() { export STUB_FORBIDDEN="${CASE}/bids"; }
run() {  # run SCRIPT: the step, from the code folder, as 00_run_pipeline.sh runs it
    (cd "${CODE}" && bash "./$1") > "${CASE}/log.txt" 2>&1
    STATUS=$?
}
run_and_stop() {  # run_and_stop SCRIPT: the step in its own process group, SIGTERM to the group
    local pid waited=0
    set -m
    (cd "${CODE}" && exec bash "./$1") > "${CASE}/log.txt" 2>&1 &
    pid=$!
    set +m
    while [ ! -e "${STUB_SLEEP_MARK}" ] && [ "${waited}" -lt 600 ]; do
        sleep 0.1; waited=$((waited + 1))
    done
    kill -TERM -- "-${pid}"
    wait "${pid}"
    STATUS=$?
}
prepare_step5() {  # the files steps 1 to 4 leave in the working folder, and two leftovers
    local run
    for run in "${RUN01}" "${RUN02}"; do
        cp "${STUB_TEMPLATE}" "${OUTPUT_DIR}/${run}_dwi_eddycorr.nii.gz"
        printf '0 0 1 0\n1 0 0 1000\n0 1 0 1000\n0 0 1 1000\n1 1 0 1000\n' > "${OUTPUT_DIR}/${run}_gradients.b"
        echo "dof of ${run}" > "${OUTPUT_DIR}/${run}_to_T2.dof"
    done
    echo "${RUN01}" > "${OUTPUT_DIR}/reference_stack.txt"
    cp "${STUB_TEMPLATE}" "${OUTPUT_DIR}/${RUN01}_brain_mask_eddycorr_dilated.nii.gz"
    echo "by-product of step 3b" > "${OUTPUT_DIR}/stack1.nii.gz"
    echo "by-product of step 3b" > "${OUTPUT_DIR}/average1.nii.gz"
}

echo "== syntax =="
for f in "${REPO}"/0*.sh "${REPO}"/scripts/*.sh "${REPO}"/tests/local_disk/*.sh; do
    check "bash -n $(basename "${f}")" bash -n "${f}"
done
if command -v shellcheck > /dev/null; then
    for f in "${REPO}/scripts/local_disk.sh" "${REPO}/tests/local_disk/stub_tool.sh" "${REPO}/tests/local_disk/run_tests.sh"; do
        check "shellcheck $(basename "${f}")" shellcheck -x -s bash -S warning "${f}"
    done
else
    echo "  (shellcheck not found: skipped)"
fi

echo "== local_space.py =="
SETUP_RAW="${SANDBOX}/pristine/sourcedata/raw/sub-T/ses-01/dwi/${RUN01}_dwi.nii.gz"
# 8 x 8 x 6 voxels x 5 volumes x 4 bytes = 7680 bytes: 8 kB
check "stack: 8 kB" equal "$(python3 "${REPO}/scripts/local_space.py" stack "${SETUP_RAW}")" 8
# T2 16 x 16 x 12 at 0.5 mm, reconstruction at 0.5 mm: 3072 voxels x 10 volumes x 8 bytes: 240 kB
check "reconstruction: 240 kB" equal "$(python3 "${REPO}/scripts/local_space.py" reconstruction \
    --t2 "${SANDBOX}/pristine/derivatives/niftymic/sub-T/ses-01/anat/sub-T_ses-01_rec-niftymic_desc-brain_T2w.nii.gz" \
    --resolution 0.5 "${SETUP_RAW}" "${SETUP_RAW}")" 240
check "reconstruction at 1 mm: 30 kB" equal "$(python3 "${REPO}/scripts/local_space.py" reconstruction \
    --t2 "${SANDBOX}/pristine/derivatives/niftymic/sub-T/ses-01/anat/sub-T_ses-01_rec-niftymic_desc-brain_T2w.nii.gz" \
    --resolution 1 "${SETUP_RAW}" "${SETUP_RAW}")" 30
check "unreadable image: exit 1" bash -c "! python3 '${REPO}/scripts/local_space.py' stack /nonexistent.nii.gz"

echo "== step 1 =="
setup_case s1_shared
export BABOFET_LOCAL_DIR=
run 01_preprocess_stacks.sh
check "exit 0" equal "${STATUS}" 0
check "says it works in the working folder" log_has "works in the working folder"
check "eddy-corrected stacks" test -f "${OUTPUT_DIR}/${RUN02}_dwi_eddycorr.nii.gz"
check "brain masks in the derivatives" test -f "${DERIVATIVES_OUTPUT_DIR_SVRTK}/${RUN02}_desc-brain_mask.nii.gz"
check "run-01: topup; run-02: T2" equal "$(json_get "${PROVENANCE_FILE}" "r['Runs']['${RUN01}']['DistortionCorrection'] + ' ' + r['Runs']['${RUN02}']['DistortionCorrection']")" "topup t2-registration"
S1_SHARED="${CASE}"

setup_case s1_local
forbid_dataset
run 01_preprocess_stacks.sh
check "exit 0" equal "${STATUS}" 0
check "says it works on the local disk" log_has "Step 1 works on the node's local disk"
check "checks the space of each stack" log_has "Step 1, ${RUN02}: .* GB needed"
check "no tool got a path in the dataset" no_violations
check "local folder removed" empty_dir "${CASE}/local"
check "same working folder as in the working-folder mode" same_tree "${OUTPUT_DIR}" "${S1_SHARED}/bids/derivatives/intermediate/svrtk/sub-T/ses-01"
check "same derivatives" same_tree "${CASE}/bids/derivatives/svrtk" "${S1_SHARED}/bids/derivatives/svrtk"
check "same provenance notes" cmp -s "${PROVENANCE_FILE}" "${S1_SHARED}/bids/derivatives/intermediate/svrtk/sub-T/ses-01/sub-T_ses-01_provenance.json"
check "QC report copied back (a folder)" test -f "${OUTPUT_DIR}/${RUN01}_dwi_eddycorr.qc/qc.json"

setup_case s1_short_space
export STUB_DF_FREE_KB=100
run 01_preprocess_stacks.sh
check "exit 1" equal "${STATUS}" 1
check "says how much is needed and free" log_has "ERROR: Step 1, ${RUN01} needs about .* GB free"
check "no tool ran" no_calls
check "working folder untouched (provenance record only)" equal "$(listing "${OUTPUT_DIR}")" ""
check "no brain mask written" empty_dir "${DERIVATIVES_OUTPUT_DIR_SVRTK}"
check "local folder removed" empty_dir "${CASE}/local"

setup_case s1_unwritable
export BABOFET_LOCAL_DIR="${CASE}/does-not-exist"
run 01_preprocess_stacks.sh
check "exit 1" equal "${STATUS}" 1
check "says the folder is not writable" log_has "is not a writable folder"
check "no tool ran" no_calls

setup_case s1_fail_first_stack
export STUB_FAIL=eddy STUB_FAIL_ARG="${RUN01}"
run 01_preprocess_stacks.sh
check "exit not 0" test "${STATUS}" -ne 0
check "local folder removed" empty_dir "${CASE}/local"
check "working folder untouched" equal "$(listing "${OUTPUT_DIR}")" ""
check "no brain mask written" empty_dir "${DERIVATIVES_OUTPUT_DIR_SVRTK}"

setup_case s1_fail_second_stack
export STUB_FAIL=eddy STUB_FAIL_ARG="${RUN02}"
run 01_preprocess_stacks.sh
check "exit not 0" test "${STATUS}" -ne 0
check "local folder removed" empty_dir "${CASE}/local"
check "first stack copied back" test -f "${OUTPUT_DIR}/${RUN01}_final_b1000.nii.gz"
check "nothing of the second stack" equal "$(listing "${OUTPUT_DIR}" | grep -c run-02)" 0
check "brain mask of the first stack only" equal "$(ls "${DERIVATIVES_OUTPUT_DIR_SVRTK}")" "${RUN01}_desc-brain_mask.nii.gz"

setup_case s1_sigterm
export STUB_SLEEP=eddy
run_and_stop 01_preprocess_stacks.sh
check "exit 143" equal "${STATUS}" 143
check "local folder removed" empty_dir "${CASE}/local"
check "working folder untouched" equal "$(listing "${OUTPUT_DIR}")" ""

setup_case s1_excluded_run
export EXCLUDED_RUNS="${RUN02}"
run 01_preprocess_stacks.sh
check "exit 0" equal "${STATUS}" 0
check "skips the excluded run" log_has "Skipping excluded run: ${RUN02}"
check "nothing of the excluded run" equal "$(listing "${OUTPUT_DIR}" | grep -c run-02)" 0
check "local folder removed" empty_dir "${CASE}/local"

setup_case s1_qc_replaced
mkdir -p "${OUTPUT_DIR}/${RUN01}_dwi_eddycorr.qc"
echo "earlier run" > "${OUTPUT_DIR}/${RUN01}_dwi_eddycorr.qc/old.txt"
run 01_preprocess_stacks.sh
check "exit 0" equal "${STATUS}" 0
check "QC report of an earlier run replaced" test ! -e "${OUTPUT_DIR}/${RUN01}_dwi_eddycorr.qc/old.txt"
check "new QC report" test -f "${OUTPUT_DIR}/${RUN01}_dwi_eddycorr.qc/qc.json"

echo "== step 5 =="
for keep in 0 1; do
    setup_case "s5_shared_keep${keep}"
    export BABOFET_LOCAL_DIR= BABOFET_KEEP_TEMPORARIES="${keep}"
    prepare_step5
    run 05_reconstruct_dwi.sh
    check "exit 0" equal "${STATUS}" 0
    check "reconstruction" test -f "${OUTPUT_DIR}/sub-T_ses-01_dir-AP_DWI_SVR_in_T2_space.nii.gz"
    check "SH derivative" test -f "${DERIVATIVES_OUTPUT_DIR_SVRTK}/sub-T_ses-01_dir-AP_rec-svrtk_SH.nii.gz"
    check "by-products removed (stack*, corrected*...)" equal "$(listing "${OUTPUT_DIR}" | grep -c -E '/(corrected|orig|simulated|stack)[^/]*\.nii\.gz$')" 0
    eval "S5_SHARED_${keep}=\"${CASE}\""

    setup_case "s5_local_keep${keep}"
    export BABOFET_KEEP_TEMPORARIES="${keep}"
    prepare_step5
    forbid_dataset
    run 05_reconstruct_dwi.sh
    shared_case=$(eval "printf %s \"\${S5_SHARED_${keep}}\"")
    shared_output="${shared_case}/bids/derivatives/intermediate/svrtk/sub-T/ses-01"
    check "exit 0" equal "${STATUS}" 0
    check "says it works on the local disk" log_has "Step 5 works on the node's local disk"
    check "checks the space" log_has "Step 5: .* GB needed"
    check "no tool got a path in the dataset" no_violations
    check "local folder removed" empty_dir "${CASE}/local"
    check "same derivatives" same_tree "${CASE}/bids/derivatives/svrtk" "${shared_case}/bids/derivatives/svrtk"
    check "by-products removed, here and in the working folder" equal "$(listing "${OUTPUT_DIR}" | grep -c -E '/(corrected|orig|simulated|stack)[^/]*\.nii\.gz$')" 0
    if [ "${keep}" = "1" ]; then
        check "same working folder (temporaries kept)" same_tree "${OUTPUT_DIR}" "${shared_output}"
        check "no temporaries recorded" equal "$(json_get "${PROVENANCE_FILE}" "'Temporaries' in r")" False
    else
        check "temporaries recorded as deleted on the local disk" equal "$(json_get "${PROVENANCE_FILE}" "sorted(set((f['Where'], f['Deleted']) for f in r['Temporaries']['Files']))")" "[('node local disk of step 5, not copied back', True)]"
        check "14 temporaries recorded (shCoeff0-9, recon4D, simulated signal, init SH, average1)" equal "$(json_get "${PROVENANCE_FILE}" "len(r['Temporaries']['Files'])")" 14
        check "temporaries not copied back" test ! -e "${OUTPUT_DIR}/recon4D.nii.gz"
        # the end-of-run clean-up of 00_run_pipeline.sh, in both working folders
        python3 "${CODE}/scripts/temporaries.py" clean --dir "${OUTPUT_DIR}" --session-basename sub-T_ses-01_dir-AP > /dev/null
        python3 "${CODE}/scripts/temporaries.py" clean --dir "${shared_output}" --session-basename sub-T_ses-01_dir-AP > /dev/null
        check "same working folder after the end-of-run clean-up" same_tree "${OUTPUT_DIR}" "${shared_output}"
    fi
done

setup_case s5_short_space
prepare_step5
before=$(listing "${OUTPUT_DIR}")
export STUB_DF_FREE_KB=100
run 05_reconstruct_dwi.sh
check "exit 1" equal "${STATUS}" 1
check "says how much is needed and free" log_has "ERROR: Step 5 needs about .* GB free"
check "no tool ran" no_calls
check "working folder untouched" equal "$(listing "${OUTPUT_DIR}")" "${before}"
check "local folder removed" empty_dir "${CASE}/local"

setup_case s5_fail
prepare_step5
before=$(listing "${OUTPUT_DIR}")
export STUB_FAIL=singularity
run 05_reconstruct_dwi.sh
check "exit not 0" test "${STATUS}" -ne 0
check "local folder removed" empty_dir "${CASE}/local"
check "working folder untouched" equal "$(listing "${OUTPUT_DIR}")" "${before}"

setup_case s5_sigterm
prepare_step5
before=$(listing "${OUTPUT_DIR}")
export STUB_SLEEP=singularity
run_and_stop 05_reconstruct_dwi.sh
check "exit 143" equal "${STATUS}" 143
check "local folder removed" empty_dir "${CASE}/local"
check "working folder untouched" equal "$(listing "${OUTPUT_DIR}")" "${before}"

setup_case s5_missing_input
prepare_step5
rm "${OUTPUT_DIR}/${RUN02}_to_T2.dof"
run 05_reconstruct_dwi.sh
check "exit 1" equal "${STATUS}" 1
check "names the missing input" log_has "ERROR: no ${RUN02}_to_T2.dof in"
check "local folder removed" empty_dir "${CASE}/local"

echo
echo "${PASSED} passed, ${FAILED} failed"
[ "${FAILED}" -eq 0 ]
