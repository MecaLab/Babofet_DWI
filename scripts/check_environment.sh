#!/bin/bash
# ==============================================================================
# CHECK THE SOFTWARE ENVIRONMENT
# ==============================================================================
#
# Checks, before a run, that:
#   1. every external command the steps call is on the PATH, and that the conda env does
#      not shadow the FSL, MRtrix or ANTs of the modules;
#   2. MRtrix, FSL and ANTs have the versions set in config/config.sh;
#   3. the conda env is active, provides python3 and the Python packages, and matches the
#      versions pinned in environment.yml;
#   4. the files of scripts/download_dependencies.sh are in place (containers, c3d tool,
#      nnU-Net weights).
#
# Called by 00_run_pipeline.sh after scripts/setup_environment.sh (modules, then the env).
# After an installation, run it by hand from the repository root:
#   source scripts/setup_environment.sh && bash scripts/check_environment.sh
#
# Exit code 0 when everything is in place, 1 otherwise. A version mismatch is an error,
# unless BABOFET_ALLOW_VERSION_MISMATCH=1 (then a warning; the provenance record keeps the
# versions actually used).
# ==============================================================================
set -u
cd "$(dirname "${BASH_SOURCE[0]}")/.." || exit 1
source config/config.sh

ERRORS=0
WARNINGS=0
fail() { echo "  ERROR   $*"; ERRORS=$((ERRORS + 1)); }
warn() { echo "  warning $*"; WARNINGS=$((WARNINGS + 1)); }
ok()   { echo "  ok      $*"; }

mismatch() {  # mismatch <message>: an error, or a warning when mismatches are allowed
    if [ "${BABOFET_ALLOW_VERSION_MISMATCH:-0}" = "1" ]; then
        warn "$* (allowed by BABOFET_ALLOW_VERSION_MISMATCH=1)"
    else
        fail "$* (set BABOFET_ALLOW_VERSION_MISMATCH=1 to run anyway)"
    fi
}

check_version() {  # check_version <tool> <expected> <found>
    if [ -z "$3" ]; then
        fail "$1: could not read the version"
    elif [ "$3" = "$2" ]; then
        ok "$1 $3"
    else
        mismatch "$1 $3, expected $2"
    fi
}

echo "Checking the software environment (scripts/check_environment.sh)"

# --- 1. Commands ---------------------------------------------------------------
echo "Commands:"
MRTRIX_CMDS="mrconvert mrinfo dwidenoise mrdegibbs dwiextract mrmath mrcalc mrcat dwi2tensor tensor2metric dwi2response dwi2fod"
FSL_CMDS="fslmaths fslmerge fslsplit fslval flirt fnirt applywarp convert_xfm topup eddy eddy_quad"
ANTS_CMDS="N4BiasFieldCorrection antsApplyTransforms"
OTHER_CMDS="singularity jq git conda python3 nnUNetv2_predict nnUNetv2_apply_postprocessing"
missing=""
for cmd in ${MRTRIX_CMDS} ${FSL_CMDS} ${ANTS_CMDS} ${OTHER_CMDS}; do
    command -v "${cmd}" >/dev/null 2>&1 || missing="${missing} ${cmd}"
done
if [ -n "${missing}" ]; then
    fail "not found on the PATH:${missing}"
else
    ok "all commands found"
fi
if [ -n "${CONDA_PREFIX:-}" ]; then
    for cmd in ${MRTRIX_CMDS} ${FSL_CMDS} ${ANTS_CMDS}; do
        path="$(command -v "${cmd}" 2>/dev/null || true)"
        case "${path}" in
            "${CONDA_PREFIX}"/*)
                fail "${cmd} comes from the conda env (${path}) and hides the one of the modules" ;;
        esac
    done
fi
# Some FSL commands are Python scripts (eddy, eddy_quad); with the env first on the PATH, a
# `#!/usr/bin/env python` line would run them with the env's Python instead of FSL's.
for cmd in eddy eddy_quad; do
    path="$(command -v "${cmd}" 2>/dev/null || true)"
    [ -n "${path}" ] || continue
    if head -n 1 "${path}" 2>/dev/null | grep -q -E '^#!.*/env +python'; then
        fail "${cmd} (${path}) starts with '#!/usr/bin/env python': it would run with the conda env's Python"
    fi
done

# --- 2. Tool versions ----------------------------------------------------------
echo "Tool versions:"
mrtrix_version="$(mrinfo -version 2>/dev/null | sed -n 's/^== mrinfo \([^ ]*\) ==.*/\1/p' | head -n 1)"
check_version "MRtrix" "${EXPECTED_MRTRIX_VERSION}" "${mrtrix_version}"
fsl_version="$(head -n 1 "${FSLDIR:-/nonexistent}/etc/fslversion" 2>/dev/null | sed 's/:.*//')"
check_version "FSL (\$FSLDIR/etc/fslversion)" "${EXPECTED_FSL_VERSION}" "${fsl_version}"
# antsRegistration first, as in scripts/provenance.py: on the INT cluster (ANTs 2.6.4), the
# version could not be read from `antsApplyTransforms --version` (stdout only), whereas
# `antsRegistration --version` prints "ANTs Version: 2.6.4-g9d5a234". Both output streams are
# read, and a leading "v" (ANTs Version: v2.6.4) is accepted.
ants_version=""
for cmd in antsRegistration antsApplyTransforms N4BiasFieldCorrection; do
    command -v "${cmd}" >/dev/null 2>&1 || continue
    ants_version="$("${cmd}" --version 2>&1 | sed -n 's/^ANTs Version: v\{0,1\}\([0-9][0-9.]*[0-9]\).*/\1/p' | head -n 1)"
    [ -n "${ants_version}" ] && break
done
check_version "ANTs" "${EXPECTED_ANTS_VERSION}" "${ants_version}"

# --- 3. Conda environment ------------------------------------------------------
echo "Conda environment:"
if [ -z "${CONDA_PREFIX:-}" ]; then
    fail "no conda env is active (expected ${BABOFET_DWI_ENV}, see README, Installation)"
else
    ok "active env ${CONDA_PREFIX}"
    python_path="$(command -v python3 2>/dev/null || true)"
    case "${python_path}" in
        "${CONDA_PREFIX}"/*) ok "python3 is the env's (${python_path})" ;;
        *) fail "python3 is ${python_path:-missing}, not the env's: check the order of the modules and the env" ;;
    esac
    [ -n "${PYTHONPATH:-}" ] && warn "PYTHONPATH is set (${PYTHONPATH}); packages from there may hide the env's"
    # Imports, then the installed versions against the pins of environment.yml
    python3 - environment.yml <<'PY'
import importlib, re, sys
try:
    from importlib.metadata import version, PackageNotFoundError
except ImportError:  # Python < 3.8
    version = None
problems = 0
for module in ("numpy", "scipy", "pandas", "nibabel", "skimage", "tqdm", "torch", "nnunetv2"):
    try:
        importlib.import_module(module)
    except Exception as e:  # report every failing import, not only the first
        print(f"  ERROR   import {module}: {e.__class__.__name__}: {e}")
        problems += 1
pins = []
with open(sys.argv[1]) as f:
    for line in f:
        m = re.match(r"\s*-\s*([A-Za-z0-9_.\-]+)\s*==\s*([^\s#]+)", line)
        if m:
            pins.append((m.group(1), m.group(2)))
if version is None:
    print("  warning cannot compare the installed versions with environment.yml (Python < 3.8)")
else:
    wrong = []
    for name, wanted in pins:
        try:
            found = version(name)
        except PackageNotFoundError:
            found = "not installed"
        if found != wanted:
            wrong.append(f"{name} {found} (environment.yml: {wanted})")
    if wrong:
        for item in wrong:
            print(f"          {item}")
    else:
        print(f"  ok      {len(pins)} pinned packages match environment.yml")
# 0: all fine; 1: an import fails; 2: only versions differ from environment.yml
sys.exit(1 if problems else (2 if version is not None and wrong else 0))
PY
    case $? in
        0) ;;
        2) mismatch "the Python packages listed above differ from environment.yml" ;;
        *) fail "the conda env lacks Python packages (see above)" ;;
    esac
fi

# --- 4. Downloaded dependencies -------------------------------------------------
echo "Dependencies (scripts/download_dependencies.sh):"
NNUNET_MODEL="tools/nnunet/Dataset002_BaboonsDiffusion/nnUNetTrainer_100epochs__nnUNetPlans__3d_fullres"
errors_before=${ERRORS}
for f in "${mirtk_path}" "${svrtk_path}" "${C3D_TOOL_PATH}" \
         "${NNUNET_MODEL}/plans.json" \
         "${NNUNET_MODEL}/crossval_results_folds_0_1_2_3_4/postprocessing.pkl" \
         "${NNUNET_MODEL}"/fold_{0,1,2,3,4}/checkpoint_final.pth; do
    [ -s "${f}" ] || fail "missing: ${f}"
done
[ -x "${C3D_TOOL_PATH}" ] || fail "not executable: ${C3D_TOOL_PATH}"
[ "${ERRORS}" -eq "${errors_before}" ] && ok "containers, c3d tool and nnU-Net weights in place"

echo "Environment check: ${ERRORS} error(s), ${WARNINGS} warning(s)."
[ "${ERRORS}" -eq 0 ]
