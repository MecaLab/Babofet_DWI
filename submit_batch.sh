#!/bin/bash
# ==============================================================================
# SUBMIT A BATCH OF SESSIONS TO SLURM (one job array)
# ==============================================================================
#
# usage: bash submit_batch.sh [options] SESSIONS_FILE
#
# SESSIONS_FILE: one session per line, subject and session separated by spaces or a tab
# (sub-A ses-01); empty lines and lines starting with # are ignored.
#
# Checks the list (format, duplicates, inputs of each session) and the exclusion table, then
# creates a batch folder with a frozen copy of the code (a git worktree of the current commit,
# with the uncommitted changes if BABOFET_ALLOW_DIRTY=1), and submits:
#   - a job array, one task per session (scripts/batch_task.sh), at most --max-running at once;
#   - a summary job that runs when every task has ended (scripts/batch.py summary).
# See README, "A batch of sessions".
#
# ==============================================================================
set -e -u -o pipefail

usage() {
    cat <<'EOF'
usage: bash submit_batch.sh [options] SESSIONS_FILE

options:
  --name NAME          name of the batch, in its folder name and job names
                       (default: the list's file name without extension)
  --max-running N      at most N sessions at once (default 4, or 1 with --nodelist)
  --partition NAME     Slurm partition (default interactive)
  --mem SIZE           memory per session (default 300GB)
  --cpus N             CPUs per session; step 6 uses N threads (default 64)
  --time LIMIT         time limit per session (default 150:00:00)
  --exclude NODES      nodes not to use, as for sbatch --exclude (default none)
  --nodelist NODE      run the sessions on this node only (sbatch --nodelist), one at a time
                       unless --max-running says otherwise (default: any node)
  --exclusive          give each session a whole node (sbatch --exclusive): no other job,
                       from the batch or from other users, shares its node (default off).
                       Refused on a partition set to OverSubscribe=FORCE, where it has no
                       effect: use --nodelist there (see README, "Sharing nodes")
  --dry-run            check the list and show what would be submitted; create nothing
  -h, --help           this help

environment: BABOFET_BATCH_DIR (where batch folders are created, default logs/batches in the
clone), and the variables of the pipeline (BABOFET_ALLOW_DIRTY, BABOFET_KEEP_TEMPORARIES, ...),
which the tasks inherit.
EOF
}

NAME=""
MAX_RUNNING=""
PARTITION=interactive
MEM=300GB
CPUS=64
TIME_LIMIT=150:00:00
EXCLUDE_NODES=""
NODELIST=""
EXCLUSIVE=0
DRY_RUN=0
LIST=""
while [ "$#" -gt 0 ]; do
    case "$1" in
        --name) NAME="${2:?--name needs a value}"; shift 2 ;;
        --max-running) MAX_RUNNING="${2:?--max-running needs a value}"; shift 2 ;;
        --partition) PARTITION="${2:?--partition needs a value}"; shift 2 ;;
        --mem) MEM="${2:?--mem needs a value}"; shift 2 ;;
        --cpus) CPUS="${2:?--cpus needs a value}"; shift 2 ;;
        --time) TIME_LIMIT="${2:?--time needs a value}"; shift 2 ;;
        --exclude) EXCLUDE_NODES="${2:?--exclude needs a value}"; shift 2 ;;
        --nodelist) NODELIST="${2:?--nodelist needs a value}"; shift 2 ;;
        --exclusive) EXCLUSIVE=1; shift ;;
        --dry-run) DRY_RUN=1; shift ;;
        -h|--help) usage; exit 0 ;;
        -*) echo "ERROR: unknown option $1" >&2; usage >&2; exit 2 ;;
        *)
            if [ -n "${LIST}" ]; then
                echo "ERROR: one sessions file only (got ${LIST} and $1)" >&2; exit 2
            fi
            LIST="$1"; shift ;;
    esac
done
if [ -z "${LIST}" ]; then
    usage >&2; exit 2
fi
if [ ! -f "${LIST}" ]; then
    echo "ERROR: no sessions file ${LIST}" >&2; exit 2
fi
LIST="$(cd "$(dirname "${LIST}")" && pwd)/$(basename "${LIST}")"
# one node, by name: each task of the array would otherwise need all the nodes listed
if [ -n "${NODELIST}" ] && ! [[ "${NODELIST}" =~ ^[A-Za-z0-9._-]+$ ]]; then
    echo "ERROR: --nodelist takes one node name, not '${NODELIST}' (one batch per node)" >&2
    exit 2
fi
if [ -z "${MAX_RUNNING}" ]; then
    if [ -n "${NODELIST}" ]; then MAX_RUNNING=1; else MAX_RUNNING=4; fi
fi
for value in "${MAX_RUNNING}" "${CPUS}"; do
    case "${value}" in
        ''|*[!0-9]*|0*) echo "ERROR: --max-running and --cpus take a positive integer, not '${value}'" >&2; exit 2 ;;
    esac
done
if [ -z "${NAME}" ]; then
    NAME="$(basename "${LIST}")"
    NAME="${NAME%.*}"
fi
if ! [[ "${NAME}" =~ ^[A-Za-z0-9._-]+$ ]]; then
    echo "ERROR: the batch name may only use letters, digits, '.', '_' and '-', not '${NAME}'" >&2
    exit 2
fi

# --- how the partition shares its nodes (README, "Sharing nodes") ---
# OverSubscribe=FORCE[:n] lets Slurm run up to n jobs on each core of the partition whatever the
# jobs ask: the partition's setting takes precedence over a job's --exclusive, and two sessions
# can share a node, its cores and its memory. Empty when scontrol cannot tell (not a Slurm host).
OVERSUBSCRIBE=""
if command -v scontrol > /dev/null; then
    OVERSUBSCRIBE=$(scontrol show partition "${PARTITION}" 2> /dev/null \
                        | grep -o 'OverSubscribe=[^ ]*' | head -n 1 | cut -d= -f2) || true
fi
if [ "${EXCLUSIVE}" = "1" ] && [[ "${OVERSUBSCRIBE}" == FORCE* ]]; then
    echo "ERROR: --exclusive has no effect in partition ${PARTITION}, which is set to" \
         "OverSubscribe=${OVERSUBSCRIBE}: the partition's setting takes precedence over a job's" \
         "--exclusive, and sessions would still share nodes (their cores and their memory)." \
         "Give each session its own node instead: one batch per node, with --nodelist NODE" \
         "(see README, \"Sharing nodes\")." >&2
    exit 2
fi

CLONE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "${CLONE}"
source config/config.sh

case "${BABOFET_KEEP_TEMPORARIES}" in
    0|1) ;;
    *) echo "ERROR: BABOFET_KEEP_TEMPORARIES must be 0 or 1, not '${BABOFET_KEEP_TEMPORARIES}'" >&2; exit 2 ;;
esac

# --- the sessions, their inputs, no session in process, the exclusion table ---
# A session that a live run holds (its lock, or its provenance record left at running) is a
# problem: its task would only be refused (scripts/session_lock.py).
CHECK_OPTIONS=(--working "${OUTPUT_TMP_DIR}")
if [ "${BABOFET_BREAK_LOCK:-0}" = "1" ]; then
    CHECK_OPTIONS+=(--break-unknown)
fi
SESSIONS=$(python3 scripts/batch.py check-list "${LIST}" --rawdata "${RAWDATA_DIR}" \
               --derivatives "${DERIVATIVES_DIR}" --segmentation "${TISSUE_SEGMENTATION_SOURCE}" \
               "${CHECK_OPTIONS[@]}") \
    || exit 1
N_SESSIONS=$(printf '%s\n' "${SESSIONS}" | wc -l | tr -d ' ')
if [ -n "${EXCLUDE_RUNS_FILE}" ]; then
    python3 scripts/exclude_runs.py "${EXCLUDE_RUNS_FILE}" > /dev/null || exit 1
fi

# --- the code: the current commit, with its uncommitted changes only if allowed ---
COMMIT=$(git rev-parse HEAD)
DIRTY_FILES=$(git -c core.fileMode=false status --porcelain --untracked-files=no)
VERSION="${COMMIT:0:7}"
if [ -n "${DIRTY_FILES}" ]; then
    if [ "${BABOFET_ALLOW_DIRTY:-0}" != "1" ]; then
        echo "ERROR: the clone has uncommitted changes (commit them, or set BABOFET_ALLOW_DIRTY=1):" >&2
        printf '%s\n' "${DIRTY_FILES}" >&2
        exit 1
    fi
    VERSION="${VERSION}-dirty"
fi
DESCRIBE=$(git describe --tags --always 2>/dev/null || echo "${COMMIT}")

BATCH_ROOT="${BABOFET_BATCH_DIR:-${CLONE}/logs/batches}"
FOLDER="${BATCH_ROOT}/$(date +%Y-%m-%d_%H%M%S)_${NAME}"

EXCLUDE_OPTIONS=()
if [ -n "${EXCLUDE_NODES}" ]; then
    EXCLUDE_OPTIONS+=(--exclude "${EXCLUDE_NODES}")
fi
# --nodelist and --exclusive for the tasks only. On a cluster that places jobs by CPUs alone,
# --mem does not keep two sessions (or another user's job) off the same node, and two sessions
# in step 5 together can need more memory than the node has. --exclusive keeps them apart where
# the partition lets a job ask for it; --nodelist with one session at a time does it where the
# partition forces sharing (see README, "Sharing nodes").
NODELIST_OPTIONS=()
if [ -n "${NODELIST}" ]; then
    NODELIST_OPTIONS+=(--nodelist "${NODELIST}")
fi
EXCLUSIVE_OPTIONS=()
if [ "${EXCLUSIVE}" = "1" ]; then
    EXCLUSIVE_OPTIONS+=(--exclusive)
fi
ARRAY_OPTIONS=(--job-name "babofet-${NAME}" --array "1-${N_SESSIONS}%${MAX_RUNNING}"
               --partition "${PARTITION}" --mem "${MEM}" --cpus-per-task "${CPUS}"
               --time "${TIME_LIMIT}" --nodes 1 --ntasks 1
               ${EXCLUDE_OPTIONS[@]+"${EXCLUDE_OPTIONS[@]}"}
               ${NODELIST_OPTIONS[@]+"${NODELIST_OPTIONS[@]}"}
               ${EXCLUSIVE_OPTIONS[@]+"${EXCLUSIVE_OPTIONS[@]}"}
               --signal "B:TERM@300"
               --chdir "${FOLDER}/code" --output "${FOLDER}/logs/slurm-%A_%a.out")
SUMMARY_OPTIONS=(--job-name "babofet-${NAME}-summary" --partition "${PARTITION}" --mem 2GB
                 --cpus-per-task 1 --time 00:30:00 --nodes 1 --ntasks 1
                 ${EXCLUDE_OPTIONS[@]+"${EXCLUDE_OPTIONS[@]}"}
                 --chdir "${FOLDER}/code" --output "${FOLDER}/logs/summary-%j.out")

echo "Batch ${NAME}: ${N_SESSIONS} session(s) from ${LIST}"
printf '%s\n' "${SESSIONS}" | tr '\t' ' ' | sed 's/^/  /'
echo "Code: ${DESCRIBE} (${VERSION}$([ -n "${DIRTY_FILES}" ] && echo ", uncommitted changes allowed"))"
echo "Per session: partition ${PARTITION}, ${CPUS} CPUs, ${MEM}, ${TIME_LIMIT}$([ "${EXCLUSIVE}" = "1" ] && echo ", a whole node"); at most ${MAX_RUNNING} at once${NODELIST:+; on ${NODELIST} only}${EXCLUDE_NODES:+; not on ${EXCLUDE_NODES}}"
echo "Node sharing in partition ${PARTITION}: OverSubscribe=${OVERSUBSCRIBE:-unknown (scontrol gave nothing)}"
echo "Large temporaries: BABOFET_KEEP_TEMPORARIES=${BABOFET_KEEP_TEMPORARIES}"
echo "Batch folder: ${FOLDER}"
if [[ "${OVERSUBSCRIBE}" == FORCE* ]]; then
    if [ -z "${NODELIST}" ]; then
        echo "WARNING: partition ${PARTITION} forces node sharing (OverSubscribe=${OVERSUBSCRIBE}):" \
             "a session may run on a node that already runs another session (of this batch or" \
             "another one) or another job, and share its cores and memory. To give each session" \
             "its own node, submit one batch per node with --nodelist NODE (see README," \
             "\"Sharing nodes\")." >&2
    elif [ "${MAX_RUNNING}" -gt 1 ] && [ "${N_SESSIONS}" -gt 1 ]; then
        echo "WARNING: up to ${MAX_RUNNING} sessions of this batch will run on ${NODELIST} at the" \
             "same time and share its cores and memory (partition ${PARTITION} is set to" \
             "OverSubscribe=${OVERSUBSCRIBE}); --max-running 1 runs them one after the other." >&2
    fi
elif [ "${EXCLUSIVE}" = "1" ] && [ -z "${OVERSUBSCRIBE}" ]; then
    echo "WARNING: could not read the OverSubscribe setting of partition ${PARTITION} (scontrol);" \
         "--exclusive has no effect if it is FORCE." >&2
fi

if [ "${DRY_RUN}" = "1" ]; then
    echo
    echo "Dry run, nothing created or submitted. Would run:"
    echo "  sbatch ${ARRAY_OPTIONS[*]} ${FOLDER}/code/scripts/batch_task.sh"
    echo "  sbatch ${SUMMARY_OPTIONS[*]} --dependency afterany:<array job> --wrap 'python3 scripts/batch.py summary ${FOLDER}'"
    exit 0
fi
command -v sbatch > /dev/null || { echo "ERROR: sbatch not found (is this a Slurm login node?)" >&2; exit 1; }
if [ -e "${FOLDER}" ]; then
    echo "ERROR: ${FOLDER} already exists" >&2; exit 1
fi

# --- the batch folder (removed again if the job array is not submitted) ---
mkdir -p "${FOLDER}/logs" "${FOLDER}/status"
SUBMITTED=0
remove_unsubmitted() {
    local code=$?
    trap - EXIT
    if [ "${SUBMITTED}" = "0" ]; then
        echo "ERROR: nothing submitted; removing ${FOLDER}" >&2
        git worktree remove --force "${FOLDER}/code" 2> /dev/null || true
        rm -rf "${FOLDER}"
        [ "${code}" -ne 0 ] || code=1
    fi
    exit "${code}"
}
trap remove_unsubmitted EXIT
{ printf 'subject\tsession\n'; printf '%s\n' "${SESSIONS}"; } > "${FOLDER}/sessions.tsv"

# frozen copy of the code: a worktree of the commit (git worktree list shows it), plus the
# uncommitted changes when allowed, plus links to what git does not hold (containers,
# nnU-Net weights)
git worktree add --quiet --detach "${FOLDER}/code" "${COMMIT}"
if [ -n "${DIRTY_FILES}" ]; then
    git -c core.fileMode=false diff --binary HEAD > "${FOLDER}/code.diff"
    git -C "${FOLDER}/code" apply --binary "${FOLDER}/code.diff"
fi
if [ -e sif_images ]; then
    ln -s "${CLONE}/sif_images" "${FOLDER}/code/sif_images"
fi
while IFS= read -r f; do
    mkdir -p "$(dirname "${FOLDER}/code/${f}")"
    ln -s "${CLONE}/${f}" "${FOLDER}/code/${f}"
done < <(git ls-files --others --ignored --exclude-standard -- tools)
# (file modes are ignored, as in the provenance record)
if [ "$(git -c core.fileMode=false diff HEAD | git hash-object --stdin)" != \
     "$(git -C "${FOLDER}/code" -c core.fileMode=false diff HEAD | git hash-object --stdin)" ]; then
    echo "ERROR: the frozen copy in ${FOLDER}/code differs from the clone" >&2; exit 1
fi

python3 scripts/batch.py info "${FOLDER}" --set "Name=${NAME}" "Created=$(date +%Y-%m-%dT%H:%M:%S%z)" \
    "User=${USER:-$(id -un)}" "Host=$(hostname)" "Clone=${CLONE}" "List=${LIST}" \
    "Commit=${COMMIT}" "Describe=${DESCRIBE}" "Version=${VERSION}" \
    "Sessions=${N_SESSIONS}" "MaxRunning=${MAX_RUNNING}" "Partition=${PARTITION}" \
    "Mem=${MEM}" "Cpus=${CPUS}" "Time=${TIME_LIMIT}" "Exclude=${EXCLUDE_NODES}" \
    "Nodelist=${NODELIST}" "Exclusive=${EXCLUSIVE}" "PartitionOverSubscribe=${OVERSUBSCRIBE}" \
    "BABOFET_KEEP_TEMPORARIES=${BABOFET_KEEP_TEMPORARIES}" \
    "BABOFET_ALLOW_DIRTY=${BABOFET_ALLOW_DIRTY:-0}" \
    "BABOFET_ALLOW_VERSION_MISMATCH=${BABOFET_ALLOW_VERSION_MISMATCH:-0}"

# --- submission (the tasks inherit this environment) ---
export BABOFET_BATCH_FOLDER="${FOLDER}" BABOFET_BATCH_VERSION="${VERSION}" BABOFET_THREADS="${CPUS}"
ARRAY_ID=$(sbatch --parsable "${ARRAY_OPTIONS[@]}" "${FOLDER}/code/scripts/batch_task.sh")
ARRAY_ID="${ARRAY_ID%%;*}"
SUBMITTED=1
python3 scripts/batch.py info "${FOLDER}" --set "ArrayJobId=${ARRAY_ID}"
SUMMARY_ID=""
if SUMMARY_ID=$(sbatch --parsable "${SUMMARY_OPTIONS[@]}" --dependency "afterany:${ARRAY_ID}" \
                    --wrap "python3 scripts/batch.py summary '${FOLDER}'"); then
    SUMMARY_ID="${SUMMARY_ID%%;*}"
    python3 scripts/batch.py info "${FOLDER}" --set "SummaryJobId=${SUMMARY_ID}"
else
    echo "WARNING: the summary job was not submitted; run the summary by hand at the end" >&2
fi

echo
echo "Submitted: job array ${ARRAY_ID} (${N_SESSIONS} task(s), at most ${MAX_RUNNING} at once)${SUMMARY_ID:+, summary job ${SUMMARY_ID}}"
echo "Follow:    squeue -j ${ARRAY_ID}"
echo "Summary:   python3 ${FOLDER}/code/scripts/batch.py summary ${FOLDER}"
echo "           (any time; the summary job writes it to summary.txt when every task has ended)"
echo "Cancel:    scancel --state=PENDING ${ARRAY_ID}; scancel --signal=TERM --batch ${ARRAY_ID}"
echo "           (the running sessions then close their records; a plain scancel kills them at once)"
