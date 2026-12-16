#!/bin/bash
# ==============================================================================
# Stand-in for the external tools of steps 1 and 5 (tests/local_disk/run_tests.sh)
# ==============================================================================
#
# run_tests.sh links this script under the name of each tool (mrconvert, eddy, singularity...).
# It writes the outputs the steps expect: a copy of a small real NIfTI image for each .nii/.nii.gz
# output (the steps read some headers with nibabel), and a line of text for the other files,
# made of the tool's name and the base names of its arguments, so that a run in the working
# folder and a run on the local disk write the same bytes.
#
# Environment:
#   STUB_LOG          every call is appended there: tool, working directory, arguments
#   STUB_TEMPLATE     the NIfTI image copied for image outputs
#   STUB_FORBIDDEN    colon-separated folders no argument may name (a call that names one is
#                     appended to STUB_VIOLATIONS): the shared folders, in local mode
#   STUB_VIOLATIONS   see STUB_FORBIDDEN
#   STUB_FAIL         a tool name: that tool fails (exit 1) ...
#   STUB_FAIL_ARG     ... only when one of its arguments contains this text (optional)
#   STUB_SLEEP        a tool name: that tool writes STUB_SLEEP_MARK, then sleeps (to be stopped)
#   STUB_DF_FREE_KB   df -Pk reports this many free kilobytes (real df when unset)
# ==============================================================================
set -e -u -o pipefail

tool=$(basename "$0")
printf '%s\t%s\t%s\n' "${tool}" "${PWD}" "$*" >> "${STUB_LOG:-/dev/null}"

# --- checks and behaviours chosen by the test ---
if [ -n "${STUB_FORBIDDEN:-}" ]; then
    IFS=':' read -r -a forbidden <<< "${STUB_FORBIDDEN}"
    for arg in "$@"; do
        for folder in "${forbidden[@]}"; do
            if [ -n "${folder}" ] && [[ "${arg}" == *"${folder}"* ]]; then
                printf '%s\t%s\n' "${tool}" "${arg}" >> "${STUB_VIOLATIONS}"
            fi
        done
    done
fi
if [ "${STUB_FAIL:-}" = "${tool}" ] && { [ -z "${STUB_FAIL_ARG:-}" ] || [[ "$*" == *"${STUB_FAIL_ARG}"* ]]; }; then
    echo "${tool} (stub): failing as asked" >&2
    exit 1
fi
if [ "${STUB_SLEEP:-}" = "${tool}" ]; then
    touch "${STUB_SLEEP_MARK}"
    exec sleep 120
fi

names() {  # base names of the arguments, for deterministic contents
    local a out=""
    for a in "$@"; do
        out+=" ${a##*/}"
    done
    printf '%s' "${out}"
}
ARGS_TEXT="${tool}$(names "$@")"

out() {  # out PATH: write an output ("-": standard output)
    local path="$1"
    case "${path}" in
        -) echo "pipe from ${tool}" ;;
        *.nii.gz|*.nii) cp "${STUB_TEMPLATE}" "${path}" ;;
        *) printf '%s\n' "${ARGS_TEXT}" > "${path}" ;;
    esac
}
read_stdin_if_dash() {
    local a
    for a in "$@"; do
        if [ "${a}" = "-" ]; then
            cat > /dev/null
            return
        fi
    done
}
positional() {  # the arguments that are not options or option values (MRtrix style)
    local skip=0 a
    POS=()
    for a in "$@"; do
        if [ "${skip}" -gt 0 ]; then
            skip=$((skip - 1)); continue
        fi
        case "${a}" in
            -fslgrad|-export_pe_eddy|-export_grad_fsl) skip=2 ;;
            -json_import|-export_grad_mrtrix|-grad|-noise|-axis|-nthreads|-scratch|-mask|-lmax) skip=1 ;;
            -) POS+=("-") ;;
            -*) ;;
            *) POS+=("${a}") ;;
        esac
    done
}
value_of() {  # value_of OPTION ARGS...: the argument after OPTION, or the text after OPTION=
    local opt="$1" a prev=""
    shift
    for a in "$@"; do
        if [ "${prev}" = "${opt}" ]; then
            printf '%s' "${a}"; return
        fi
        case "${a}" in "${opt}="*) printf '%s' "${a#*=}"; return ;; esac
        prev="${a}"
    done
}

case "${tool}" in
    mrconvert)
        positional "$@"; read_stdin_if_dash "${POS[@]}"; out "${POS[1]}"
        for ((i = 1; i <= $#; i++)); do
            j=$((i + 1)); k=$((i + 2))
            case "${!i}" in
                -export_pe_eddy|-export_grad_fsl) out "${!j}"; out "${!k}" ;;
                -export_grad_mrtrix)
                    printf '0 0 1 0\n1 0 0 1000\n0 1 0 1000\n0 0 1 1000\n1 1 0 1000\n' > "${!j}" ;;
            esac
        done ;;
    dwidenoise)
        positional "$@"; out "${POS[1]}"; out "$(value_of -noise "$@")" ;;
    mrdegibbs|dwiextract)
        positional "$@"; read_stdin_if_dash "${POS[0]}"; out "${POS[1]}" ;;
    mrmath|mrcalc|mrcat)
        positional "$@"; read_stdin_if_dash "${POS[@]:0:${#POS[@]}-1}"; out "${POS[${#POS[@]}-1]}" ;;
    mrdump)
        read_stdin_if_dash "$@"; echo 1000 ;;
    fslmaths)
        out "${!#}" ;;
    N4BiasFieldCorrection)
        o=$(value_of -o "$@"); o=${o#[}; o=${o%]}
        out "${o%%,*}"; out "${o#*,}" ;;
    topup)
        base=$(value_of --out "$@")
        out "${base}_fieldcoef.nii.gz"; out "${base}_movpar.txt"
        out "$(value_of --iout "$@")"; out "$(value_of --fout "$@")"
        imain=$(value_of --imain "$@"); out "${imain%.nii.gz}.topup_log" ;;
    eddy)
        base=$(value_of --out "$@")
        for suffix in .nii.gz .eddy_outlier_free_data.nii.gz .eddy_residuals.nii.gz .eddy_cnr_maps.nii.gz; do
            out "${base}${suffix}"
        done
        for suffix in .eddy_rotated_bvecs .eddy_parameters .eddy_command_txt .eddy_outlier_report; do
            out "${base}${suffix}"
        done ;;
    eddy_quad)
        mkdir -p "$1.qc"; out "$1.qc/qc.json"; out "$1.qc/qc.pdf" ;;
    flirt)
        o=$(value_of -out "$@"); if [ -n "${o}" ]; then out "${o}"; fi
        m=$(value_of -omat "$@"); if [ -n "${m}" ]; then out "${m}"; fi ;;
    fnirt)
        for opt in --iout --cout --fout; do out "$(value_of "${opt}" "$@")"; done ;;
    fslsplit)
        for c in 0000 0001 0002; do out "$2${c}.nii.gz"; done ;;
    fslmerge)
        out "$2" ;;
    applywarp)
        out "$(value_of -o "$@")" ;;
    fslval)
        echo 6 ;;
    realpath)
        # realpath --relative-to=BASE FILE (macOS's realpath has no --relative-to)
        python3 -c 'import os, sys; print(os.path.relpath(sys.argv[2], sys.argv[1]))' \
            "$(value_of --relative-to "$@")" "${!#}" ;;
    df)
        if [ -n "${STUB_DF_FREE_KB:-}" ]; then
            echo "Filesystem 1024-blocks Used Available Capacity Mounted on"
            echo "stub 999999999 1 ${STUB_DF_FREE_KB} 1% /"
        else
            PATH=/usr/bin:/bin exec df "$@"
        fi ;;
    singularity)
        # singularity run --pwd /shared --bind H:/shared --bind T:/t2_ref IMAGE mirtk reconstructDWI ...
        host_shared="" host_t2=""
        for ((i = 1; i <= $#; i++)); do
            if [ "${!i}" = "--bind" ]; then
                j=$((i + 1)); bind="${!j}"
                case "${bind}" in
                    *:/shared) host_shared="${bind%:/shared}" ;;
                    *:/t2_ref) host_t2="${bind%:/t2_ref}" ;;
                esac
            fi
        done
        [ -n "${host_shared}" ] && [ -n "${host_t2}" ] || { echo "singularity (stub): binds missing" >&2; exit 1; }
        # every /shared or /t2_ref path must exist, except the outputs (first argument after
        # reconstructDWI, and the value of -info)
        output="" info=""
        for ((i = 1; i <= $#; i++)); do
            if [ "${!i}" = "reconstructDWI" ]; then j=$((i + 1)); output="${!j}"; fi
            if [ "${!i}" = "-info" ]; then j=$((i + 1)); info="${!j}"; fi
        done
        for a in "$@"; do
            case "${a}" in
                /shared/*|/t2_ref/*)
                    [ "${a}" = "${output}" ] || [ "${a}" = "${info}" ] || {
                        host="${a/#\/shared/${host_shared}}"; host="${host/#\/t2_ref/${host_t2}}"
                        [ -f "${host}" ] || { echo "singularity (stub): missing input ${a} (${host})" >&2; exit 1; }
                    } ;;
            esac
        done
        out "${host_shared}/${output#/shared/}"
        out "${host_shared}/${info#/shared/}"
        for f in shCoeff0 shCoeff1 shCoeff2 shCoeff3 shCoeff4 shCoeff5 shCoeff6 shCoeff7 shCoeff8 shCoeff9 \
                 recon4D _simulated_signal init_SH_coeffs-init average1 corrected0 orig0 simulated0 stack0; do
            out "${host_shared}/${f}.nii.gz"
        done
        out "${host_shared}/log-sh.txt" ;;
    *)
        echo "stub_tool.sh: no stand-in for ${tool}" >&2
        exit 1 ;;
esac
