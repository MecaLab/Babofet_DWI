# ==============================================================================
# SET UP THE SOFTWARE ENVIRONMENT (to be sourced, not run)
# ==============================================================================
#
# 1. Loads the modules of config/env_setup.sh (FSL, MRtrix, ANTs, Singularity).
# 2. Activates the conda env of the pipeline (BABOFET_DWI_ENV, config/config.sh) and puts its
#    bin/ first on the PATH. `conda activate` alone is not enough: when an env is already
#    active, conda swaps it in place, and the modules loaded just before stay ahead. At INT
#    the FSL module provides its own python3, which would then run the pipeline's scripts.
# 3. Ignores packages installed with `pip install --user` (PYTHONNOUSERSITE=1).
#
# Sourced by 00_run_pipeline.sh. By hand, from the repository root, to check an installation:
#   source scripts/setup_environment.sh && bash scripts/check_environment.sh
# Returns 1 when conda is missing or the env cannot be activated.
# ==============================================================================

babofet_setup_environment() {
    local root env_name nounset=""
    root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
    case $- in *u*) nounset=1 ;; esac
    set +u  # module and conda shell functions may read unset variables

    if [ -f "${root}/config/env_setup.sh" ]; then
        source "${root}/config/env_setup.sh"
    fi

    env_name="${BABOFET_DWI_ENV:-$(cd "${root}" && bash -c 'source config/config.sh >/dev/null 2>&1; echo "${BABOFET_DWI_ENV}"')}"
    if ! command -v conda >/dev/null 2>&1; then
        echo "Error: conda not found; it is needed to activate ${env_name} (see README, Installation)." >&2
        [ -n "${nounset}" ] && set -u
        return 1
    fi
    eval "$(conda shell.bash hook)"
    if ! conda activate "${env_name}"; then
        echo "Error: cannot activate the conda env ${env_name} (see README, Installation)." >&2
        [ -n "${nounset}" ] && set -u
        return 1
    fi
    export PATH="${CONDA_PREFIX}/bin:${PATH}"
    export PYTHONNOUSERSITE=1
    hash -r

    [ -n "${nounset}" ] && set -u
    return 0
}

babofet_setup_environment
