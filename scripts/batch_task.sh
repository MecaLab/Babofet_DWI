#!/bin/bash
# ==============================================================================
# ONE TASK OF A BATCH (Slurm job array submitted by submit_batch.sh)
# ==============================================================================
#
# Runs the pipeline on the session of task SLURM_ARRAY_TASK_ID (line n + 1 of the batch's
# sessions.tsv), from the batch's frozen copy of the code, with the session's own log in the
# batch folder. Writes the task's status at its start and at its end (scripts/batch.py
# status), and ends with the exit code of the pipeline.
#
# Environment, set by submit_batch.sh: BABOFET_BATCH_FOLDER, BABOFET_BATCH_VERSION,
# BABOFET_THREADS.
#
# ==============================================================================
set -u

FOLDER="${BABOFET_BATCH_FOLDER:?not set: submit batches with submit_batch.sh}"
TASK="${SLURM_ARRAY_TASK_ID:?not set: this script runs as a task of a Slurm job array}"
VERSION="${BABOFET_BATCH_VERSION:-unknown}"
cd "${FOLDER}/code" || exit 1

SUBJECT_ID=""
SESSION_ID=""
read -r SUBJECT_ID SESSION_ID < <(awk -F'\t' -v n="${TASK}" 'NR == n + 1 {print $1, $2}' \
                                      "${FOLDER}/sessions.tsv") || true
if [ -z "${SESSION_ID}" ]; then
    echo "ERROR: no task ${TASK} in ${FOLDER}/sessions.tsv" >&2
    exit 2
fi

LOG="${FOLDER}/logs/${SUBJECT_ID}_${SESSION_ID}_${VERSION}_${SLURM_JOB_ID:-nojob}.log"
echo "Task ${TASK}: ${SUBJECT_ID} ${SESSION_ID} on $(hostname), code ${VERSION}, log ${LOG}"
python3 scripts/batch.py status "${FOLDER}" --task "${TASK}" --event start --log "${LOG}" \
    || echo "WARNING: could not write the start status of task ${TASK}" >&2

# the session's provenance record, to tell how the run ended
OUTPUT_TMP_DIR=$(bash -c 'source config/config.sh && printf %s "${OUTPUT_TMP_DIR}"') || true
PROVENANCE="${OUTPUT_TMP_DIR}/${SUBJECT_ID}/${SESSION_ID}/${SUBJECT_ID}_${SESSION_ID}_provenance.json"

# --- Stopping a task ---
# At the INT cluster, neither the time limit nor a plain scancel sends SIGTERM to the processes
# of a batch job: they are killed at once, and nothing can close the provenance record or write
# the end status. submit_batch.sh therefore asks Slurm for SIGTERM to this script 5 minutes
# before the time limit (--signal B:TERM@300), and the README cancels with
# `scancel --signal=TERM --batch`. This script passes the signal on to the pipeline, which runs
# in its own process group (setsid), so that every process of the pipeline gets it: the
# pipeline closes its record and exits, then this script writes the end status.
PIPELINE_PID=""
SIGNALS=0
pass_signal() {
    SIGNALS=$((SIGNALS + 1))
    if [ -n "${PIPELINE_PID}" ]; then
        kill -TERM -- "-${PIPELINE_PID}" 2> /dev/null || kill -TERM "${PIPELINE_PID}" 2> /dev/null
    fi
}
trap pass_signal TERM

if command -v setsid > /dev/null; then
    setsid bash ./00_run_pipeline.sh "${SUBJECT_ID}" "${SESSION_ID}" > "${LOG}" 2>&1 < /dev/null &
else
    bash ./00_run_pipeline.sh "${SUBJECT_ID}" "${SESSION_ID}" > "${LOG}" 2>&1 < /dev/null &
fi
PIPELINE_PID=$!

# wait returns early when the signal arrives (the trap then runs, and bash may then report the
# status of the trap, not of the pipeline): wait again until the pipeline has ended
CODE=""
while [ -z "${CODE}" ]; do
    signals_before=${SIGNALS}
    wait "${PIPELINE_PID}"
    status=$?
    if [ "${SIGNALS}" -eq "${signals_before}" ]; then
        CODE=${status}
    fi
done

SIGNAL_OPTIONS=()
if [ "${SIGNALS}" -gt 0 ]; then
    SIGNAL_OPTIONS+=(--signal TERM)
fi
python3 scripts/batch.py status "${FOLDER}" --task "${TASK}" --event end --exit-code "${CODE}" \
    --provenance "${PROVENANCE}" ${SIGNAL_OPTIONS[@]+"${SIGNAL_OPTIONS[@]}"} \
    || echo "WARNING: could not write the end status of task ${TASK}" >&2
echo "Task ${TASK}: ${SUBJECT_ID} ${SESSION_ID} ended with exit code ${CODE}"
exit "${CODE}"
