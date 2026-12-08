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

# On a time limit or scancel, Slurm sends SIGTERM to every process of the job, then SIGKILL
# a little later. The pipeline closes its record and exits; this script notes the signal and
# writes the end status before the SIGKILL.
SIGNAL=""
trap 'SIGNAL=TERM' TERM

bash ./00_run_pipeline.sh "${SUBJECT_ID}" "${SESSION_ID}" > "${LOG}" 2>&1
CODE=$?

python3 scripts/batch.py status "${FOLDER}" --task "${TASK}" --event end --exit-code "${CODE}" \
    --provenance "${PROVENANCE}" ${SIGNAL:+--signal "${SIGNAL}"} \
    || echo "WARNING: could not write the end status of task ${TASK}" >&2
echo "Task ${TASK}: ${SUBJECT_ID} ${SESSION_ID} ended with exit code ${CODE}"
exit "${CODE}"
