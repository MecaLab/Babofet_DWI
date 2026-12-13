# ==============================================================================
# WORKING ON THE NODE'S LOCAL DISK (steps 1 and 5)
# ==============================================================================
#
# Sourced by 01_preprocess_stacks.sh and 05_reconstruct_dwi.sh, after config/config.sh.
#
# On the shared storage of the INT cluster (NFS 4.1 with pNFS), long reads and writes of large
# files have stalled for hours to days: the process waits on the filesystem, the job keeps its
# node, and nothing moves in the log (#19, #29). Steps 1 and 5 therefore run their commands in a
# folder on the node's local disk and copy their outputs back to the working folder (step 6 does
# the same, with its own code: 06_fit_tensor.sh).
#
#   local_disk_start STEP        creates LOCAL_STEP_DIR under BABOFET_LOCAL_DIR and arranges its
#                                removal on exit, success or failure, and on SIGTERM, SIGINT and
#                                SIGHUP; with BABOFET_LOCAL_DIR empty, sets LOCAL_STEP_DIR empty
#                                (the step works in the working folder). Status 1, with an error
#                                message, when BABOFET_LOCAL_DIR is not a writable folder.
#   local_disk_check KB WHAT     status 1, with an error message, when the local disk has less
#                                than KB kilobytes free (WHAT names the work, for the message)
#   local_disk_copy_back FROM TO [NAME...]
#                                copies the files and folders of FROM into TO, except the NAMEs;
#                                a folder replaces the folder of the same name in TO
#   local_disk_kb_to_gb KB       KB in GB, one decimal (1 GB = 1024^3 bytes)
#
# Callers stop on a status of 1 (`... || exit 1`): set -e does not apply inside a function
# called on the left of ||.
# ==============================================================================

LOCAL_STEP_DIR=""

local_disk_kb_to_gb() {
    awk -v kb="$1" 'BEGIN {printf "%.1f", kb / 1048576}'
}

local_disk_remove() {
    if [ -n "${LOCAL_STEP_DIR}" ] && [ -d "${LOCAL_STEP_DIR}" ]; then
        rm -rf "${LOCAL_STEP_DIR}"
    fi
}

local_disk_start() {
    local step="$1"
    LOCAL_STEP_DIR=""
    if [ -z "${BABOFET_LOCAL_DIR}" ]; then
        echo "BABOFET_LOCAL_DIR is empty: step ${step} works in the working folder, on the shared storage"
        return 0
    fi
    if [ ! -d "${BABOFET_LOCAL_DIR}" ] || [ ! -w "${BABOFET_LOCAL_DIR}" ]; then
        echo "ERROR: step ${step} works on the node's local disk, under BABOFET_LOCAL_DIR=${BABOFET_LOCAL_DIR}, which is not a writable folder. Set BABOFET_LOCAL_DIR to a writable folder on the node's local disk, or set it empty (BABOFET_LOCAL_DIR=) to work in the working folder on the shared storage." >&2
        return 1
    fi
    LOCAL_STEP_DIR=$(mktemp -d "${BABOFET_LOCAL_DIR}/babofet-step${step}-${SESSION_BASENAME_NODIR}-XXXXXX") || {
        echo "ERROR: could not create a folder under BABOFET_LOCAL_DIR=${BABOFET_LOCAL_DIR}" >&2
        LOCAL_STEP_DIR=""
        return 1
    }
    # removed on exit, success or failure; a stopped job exits through the signal traps (the
    # trap runs once the running command has ended: in a batch, SIGTERM goes to every process
    # of the pipeline)
    trap local_disk_remove EXIT
    trap 'exit 143' TERM
    trap 'exit 130' INT
    trap 'exit 129' HUP
    echo "Step ${step} works on the node's local disk, in ${LOCAL_STEP_DIR}"
}

local_disk_check() {
    local need_kb="$1" what="$2" free_kb
    free_kb=$(df -Pk "${LOCAL_STEP_DIR}" | awk 'NR == 2 {print $4}')
    case "${free_kb}" in
        ''|*[!0-9]*)
            echo "ERROR: could not read the free space of ${LOCAL_STEP_DIR} (df -Pk)" >&2
            return 1 ;;
    esac
    if [ "${free_kb}" -lt "${need_kb}" ]; then
        echo "ERROR: ${what} needs about $(local_disk_kb_to_gb "${need_kb}") GB on the node's local disk, and BABOFET_LOCAL_DIR=${BABOFET_LOCAL_DIR} has $(local_disk_kb_to_gb "${free_kb}") GB free. Free some space there, set BABOFET_LOCAL_DIR to a folder with more room, or set it empty (BABOFET_LOCAL_DIR=) to work in the working folder on the shared storage (where such work has stalled, #29)." >&2
        return 1
    fi
    echo "${what}: $(local_disk_kb_to_gb "${need_kb}") GB needed on the node's local disk, $(local_disk_kb_to_gb "${free_kb}") GB free"
}

local_disk_copy_back() {
    local from="$1" to="$2" path name skip
    shift 2
    # (the second pattern: names starting with a dot, which * leaves out)
    for path in "${from}"/* "${from}"/.[!.]*; do
        if [ ! -e "${path}" ] && [ ! -L "${path}" ]; then
            continue  # a pattern that matched nothing
        fi
        name=$(basename "${path}")
        for skip in "$@"; do
            if [ "${name}" = "${skip}" ]; then
                continue 2
            fi
        done
        if [ -L "${path}" ]; then
            echo "WARNING: ${name} is a link and is not copied back" >&2
        elif [ -f "${path}" ]; then
            cp "${path}" "${to}/"
        elif [ -d "${path}" ]; then
            rm -rf "${to:?}/${name}"
            cp -R "${path}" "${to}/${name}"
        else
            echo "WARNING: ${name} is not a file or a folder and is not copied back" >&2
        fi
    done
}
