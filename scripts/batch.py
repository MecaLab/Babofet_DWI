#!/usr/bin/env python3
"""Batches of sessions run as one Slurm job array (submit_batch.sh, scripts/batch_task.sh).

Standard library only, Python >= 3.6.

A batch folder holds:
    sessions.tsv              the sessions, one per line after the header; line n + 1 is task n
    batch.json                how the batch was submitted (code version, resources, job IDs)
    code/                     the frozen copy of the code the tasks run (a git worktree)
    logs/                     one log per session, <sub>_<ses>_<version>_<job id>.log, and the
                              Slurm files of the tasks (slurm-<array id>_<task>.out)
    status/                   one JSON file per task, written at its start and at its end
    summary.txt, summary.tsv  the outcome of each session (summary command)
    unfinished_sessions.tsv   the sessions that did not finish, as a list to submit again

usage:
  batch.py check-list LIST --rawdata DIR --derivatives DIR --segmentation manualseg|longiseg
                      [--working DIR] [--break-unknown]
      Checks the list of sessions: one session per line, subject and session separated by
      spaces or a tab (sub-A ses-01); empty lines and lines starting with # are ignored. Each
      session must appear once and have its inputs: DWI runs, the T2 reconstruction (or its
      brainbg image) and mask, and the tissue segmentation of step 7. With --working (the
      working folders, OUTPUT_TMP_DIR), no session may be in process: neither a lock held by
      a live run nor a provenance record left at running by a live run (scripts/session_lock.py;
      one that cannot be checked is a problem too, unless --break-unknown). Prints the
      sessions, tab-separated, one per line. Lists every problem found.
  batch.py info FOLDER --set KEY=VALUE ...
      Adds keys to batch.json (created if missing).
  batch.py status FOLDER --task N --event start|end [--log FILE] [--exit-code N]
                  [--provenance FILE] [--signal NAME]
      Writes status/<task>.json, from the task itself.
  batch.py summary FOLDER [--no-sacct]
      Writes summary.txt, summary.tsv and unfinished_sessions.tsv, and prints summary.txt.
      Tasks without an end status are looked up with sacct, when it is available.

Exit codes: 0 ok, 2 invalid list or usage error.
"""

import argparse
import filecmp
import glob
import os
import re
import shutil
import socket
import subprocess
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import session_lock  # noqa: E402
from provenance import now, parse_time, read_json, write_json  # noqa: E402

SUBJECT_PATTERN = re.compile(r"^sub-[A-Za-z0-9]+$")
SESSION_PATTERN = re.compile(r"^ses-[A-Za-z0-9]+$")
SEGMENTATION_SOURCES = ("manualseg", "longiseg")

# exit code of 00_run_pipeline.sh when the session is being processed by another run
EXIT_SESSION_BUSY = 75
SIGNALS = {130: "interrupted (SIGINT)", 137: "killed (SIGKILL: memory or time limit)",
           143: "terminated (SIGTERM: time limit or scancel)"}
# sacct states of a task that left no end status
SACCT_STATES = {
    "PENDING": ("pending", ""),
    "RUNNING": ("running", ""),
    "TIMEOUT": ("killed", "time limit (sacct TIMEOUT)"),
    "OUT_OF_MEMORY": ("killed", "memory limit (sacct OUT_OF_MEMORY)"),
    "NODE_FAIL": ("killed", "node failure (sacct NODE_FAIL)"),
    "CANCELLED": ("cancelled", "cancelled (sacct CANCELLED)"),
    "PREEMPTED": ("killed", "preempted (sacct PREEMPTED)"),
}
TSV_COLUMNS = ("task", "subject", "session", "status", "detail", "exit_code", "start", "end",
               "hours", "node", "job_id", "log")


# ----------------------------------------------------------------------------- the list


def read_list(path):
    """Sessions of a list file: (list of (line number, subject, session), list of problems)."""
    try:
        with open(path, encoding="utf-8") as f:
            lines = [line.rstrip("\r\n") for line in f]
    except OSError as e:
        return [], ["cannot read {}: {}".format(path, e.strerror)]
    sessions, problems, seen = [], [], {}
    for number, line in enumerate(lines, 1):
        text = line.strip()
        if not text or text.startswith("#"):
            continue
        fields = text.split()
        if fields == ["subject", "session"]:  # header of sessions.tsv or of unfinished_sessions.tsv
            continue
        if len(fields) != 2 or not SUBJECT_PATTERN.match(fields[0]) \
                or not SESSION_PATTERN.match(fields[1]):
            problems.append("line {}: expected a subject and a session (sub-A ses-01), not {!r}"
                            .format(number, text))
            continue
        key = tuple(fields)
        if key in seen:
            problems.append("line {}: {} {} already on line {}".format(number, *key, seen[key]))
            continue
        seen[key] = number
        sessions.append((number, fields[0], fields[1]))
    if not sessions and not problems:
        problems.append("{}: no session".format(path))
    return sessions, problems


def missing_inputs(subject, session, rawdata, derivatives, segmentation):
    """What the pipeline needs and does not find for the session (same paths as 00_run_pipeline.sh)."""
    s = "{}_{}".format(subject, session)
    missing = []
    if not glob.glob(os.path.join(rawdata, subject, session, "dwi", s + "_*run-*_dwi.nii.gz")):
        missing.append("no DWI run in {}".format(os.path.join(rawdata, subject, session, "dwi")))
    anat = os.path.join(derivatives, "niftymic", subject, session, "anat")
    mask = os.path.join(anat, s + "_rec-niftymic_desc-brain_mask.nii.gz")
    t2 = os.path.join(anat, s + "_rec-niftymic_desc-brain_T2w.nii.gz")
    t2bg = os.path.join(anat, s + "_rec-niftymic_desc-brainbg_T2w.nii.gz")
    if not os.path.isfile(mask):
        missing.append("no T2 brain mask {}".format(mask))
    if not os.path.isfile(t2) and not os.path.isfile(t2bg):  # step 4 makes the first from the second
        missing.append("no T2 reconstruction {} (nor its brainbg image)".format(t2))
    prefix = s + "_desc-longiseg_dseg"
    if segmentation == "manualseg":
        folder = os.path.join(derivatives, "manualseg", subject, session, "anat")
        found = [f for f in (os.path.join(folder, prefix + "_manual.nii.gz"),
                             os.path.join(folder, prefix + "-manual.nii.gz")) if os.path.isfile(f)]
        if not found:
            missing.append("no manual segmentation {}_manual.nii.gz in {} (TISSUE_SEGMENTATION_SOURCE"
                           "=manualseg)".format(prefix, folder))
        elif len(found) == 2 and not filecmp.cmp(found[0], found[1], shallow=False):
            missing.append("two different manual segmentations in {}".format(folder))
    else:
        seg = os.path.join(derivatives, "longiseg", subject, session, "anat", prefix + ".nii.gz")
        if not os.path.isfile(seg):
            missing.append("no LongiSeg segmentation {} (TISSUE_SEGMENTATION_SOURCE=longiseg)"
                           .format(seg))
    return missing


def in_process(subject, session, working, break_unknown):
    """Why the session must not be submitted now (a live run holds it), or None."""
    folder = os.path.join(working, subject, session)
    lock = session_lock.lock_path(folder)
    if os.path.isdir(lock):
        holder = session_lock.read_holder(lock)
        state, why = session_lock.holder_state(holder) if holder else session_lock.UNREADABLE
        if state == "alive" or (state == "unknown" and not break_unknown):
            return "being processed by another run, which holds the lock {}: {} ({}){}".format(
                lock, session_lock.describe(holder), why,
                "; if it has ended, delete the lock or set BABOFET_BREAK_LOCK=1"
                if state == "unknown" else "")
    record = os.path.join(folder, "{}_{}_provenance.json".format(subject, session))
    if os.path.isfile(record):
        try:
            run = read_json(record)
        except (OSError, ValueError):
            return None
        if (run.get("Run") or {}).get("Status") == "running":
            state, why = session_lock.holder_state(run.get("Environment") or {})
            if state == "alive" or (state == "unknown" and not break_unknown):
                return "its provenance record {} belongs to a run started {} that is {} ({}){}" \
                    .format(record, (run.get("Run") or {}).get("Start", "?"),
                    "still running" if state == "alive" else "running or cannot be checked", why,
                    "; if it has ended, set BABOFET_BREAK_LOCK=1" if state == "unknown" else "")
    return None


def cmd_check_list(a):
    sessions, problems = read_list(a.list)
    for number, subject, session in sessions:
        for m in missing_inputs(subject, session, a.rawdata, a.derivatives, a.segmentation):
            problems.append("line {}: {} {}: {}".format(number, subject, session, m))
        if a.working:
            busy = in_process(subject, session, a.working, a.break_unknown)
            if busy:
                problems.append("line {}: {} {}: {}".format(number, subject, session, busy))
    if problems:
        for problem in problems:
            sys.stderr.write("batch: {}\n".format(problem))
        sys.stderr.write("batch: {} problem(s) in {}; nothing submitted\n".format(len(problems), a.list))
        return 2
    for _, subject, session in sessions:
        print("{}\t{}".format(subject, session))
    return 0


# ----------------------------------------------------------------------------- batch folder


def batch_sessions(folder):
    """Sessions of the batch, task number first (task n is line n + 1 of sessions.tsv)."""
    with open(os.path.join(folder, "sessions.tsv"), encoding="utf-8") as f:
        rows = [line.rstrip("\r\n").split("\t") for line in f][1:]
    return [(n, row[0], row[1]) for n, row in enumerate(rows, 1) if len(row) >= 2]


def status_path(folder, task):
    return os.path.join(folder, "status", "{:03d}.json".format(task))


def cmd_info(a):
    path = os.path.join(a.folder, "batch.json")
    info = read_json(path) if os.path.exists(path) else {}
    for item in a.set:
        key, sep, value = item.partition("=")
        if not sep or not key:
            sys.stderr.write("batch: --set expects KEY=VALUE, not {!r}\n".format(item))
            return 2
        info[key] = value
    write_json(path, info)
    return 0


def last_error(log, limit=300):
    """Last line of the log that reports an error, if any."""
    try:
        with open(log, errors="replace") as f:
            lines = f.read().splitlines()
    except OSError:
        return ""
    for line in reversed(lines):
        if re.search(r"ERROR|Error|error:|Traceback|Killed|No such file", line):
            line = line.strip()
            return line if len(line) <= limit else line[:limit] + "..."
    return ""


def cmd_status(a):
    sessions = {n: (sub, ses) for n, sub, ses in batch_sessions(a.folder)}
    if a.task not in sessions:
        sys.stderr.write("batch: no task {} in {}\n".format(a.task, a.folder))
        return 2
    path = status_path(a.folder, a.task)
    if a.event == "start":
        status = {
            "Task": a.task, "Subject": sessions[a.task][0], "Session": sessions[a.task][1],
            "JobId": os.environ.get("SLURM_JOB_ID"),
            "ArrayJobId": os.environ.get("SLURM_ARRAY_JOB_ID"),
            "Node": socket.gethostname(), "Start": now(), "End": None, "Status": "running",
            "Log": a.log,
        }
    else:
        status = read_json(path) if os.path.exists(path) else {
            "Task": a.task, "Subject": sessions[a.task][0], "Session": sessions[a.task][1],
            "JobId": os.environ.get("SLURM_JOB_ID"), "Log": a.log}
        status["End"] = now()
        status["ExitCode"] = a.exit_code
        details = []
        record = None
        if a.provenance and os.path.exists(a.provenance):
            try:
                record = read_json(a.provenance)
            except (OSError, ValueError):
                record = None
        job = status.get("JobId")
        run_status = None
        if record is not None and job and record.get("Environment", {}).get("SLURM_JOB_ID") == job:
            run = record.get("Run", {})
            run_status = run.get("Status")
            status["Provenance"] = a.provenance
            status["RunStatus"] = run_status
            if run.get("FailedStep"):
                status["FailedStep"] = run["FailedStep"]
                details.append("step {}".format(run["FailedStep"]))
            elif run_status == "running":
                details.append("provenance record left at running")
        # the record of this job tells whether the run finished; the exit code says the rest
        if run_status == "finished" and a.exit_code == 0:
            status["Status"] = "finished"
        elif a.exit_code == EXIT_SESSION_BUSY and not a.signal:
            status["Status"] = "refused"
            details.append("the session is being processed by another run; nothing written")
        elif a.signal or a.exit_code in SIGNALS:
            status["Status"] = "killed"
        elif run_status is None and a.exit_code == 0:
            status["Status"] = "unknown"
            details.append("exit code 0, but no provenance record of this job")
        else:
            status["Status"] = "failed"
        if run_status is None and a.exit_code != 0 and status["Status"] != "refused":
            details.append("stopped before its provenance record")
        if a.signal:
            details.append("received SIG{}".format(a.signal))
        if a.exit_code in SIGNALS:
            details.append(SIGNALS[a.exit_code])
        if status["Status"] != "finished":
            error = last_error(status.get("Log") or "")
            if error:
                status["LastError"] = error
        status["Detail"] = "; ".join(details)
    write_json(path, status)
    return 0


# ----------------------------------------------------------------------------- summary


def expand_tasks(text):
    """Task numbers of an sacct array suffix: '3', or '[4-10%4]', '[1,3,5-7]'."""
    text = text.strip("[]").split("%")[0]
    tasks = []
    for part in text.split(","):
        if "-" in part:
            first, last = part.split("-", 1)
            if first.isdigit() and last.isdigit():
                tasks.extend(range(int(first), int(last) + 1))
        elif part.isdigit():
            tasks.append(int(part))
    return tasks


def sacct_states(array_id):
    """{task: (state, exit code, node)} from sacct, or {} when sacct is missing or fails."""
    if not array_id or shutil.which("sacct") is None:
        return {}
    try:
        out = subprocess.run(
            ["sacct", "-n", "-P", "-X", "-j", array_id, "--format=JobID,State,ExitCode,NodeList"],
            stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, universal_newlines=True,
            timeout=60).stdout
    except (OSError, subprocess.SubprocessError):
        return {}
    states = {}
    for line in out.splitlines():
        fields = line.split("|")
        if len(fields) < 4 or "_" not in fields[0]:
            continue
        state = fields[1].split()[0] if fields[1] else ""  # "CANCELLED by 1234"
        for task in expand_tasks(fields[0].split("_", 1)[1]):
            states[task] = (state, fields[2], fields[3])
    return states


def hours(start, end):
    try:
        return "{:.1f}".format((parse_time(end) - parse_time(start)).total_seconds() / 3600)
    except (TypeError, ValueError, IndexError):
        return ""


def summary_rows(folder, use_sacct):
    info_path = os.path.join(folder, "batch.json")
    info = read_json(info_path) if os.path.exists(info_path) else {}
    states = None
    rows = []
    for task, subject, session in batch_sessions(folder):
        path = status_path(folder, task)
        s = read_json(path) if os.path.exists(path) else {}
        row = {"task": task, "subject": subject, "session": session, "status": "", "detail": "",
               "exit_code": s.get("ExitCode", ""), "start": s.get("Start") or "",
               "end": s.get("End") or "", "hours": "", "node": s.get("Node", ""),
               "job_id": s.get("JobId") or "", "log": s.get("Log") or ""}
        if s.get("End"):
            row["status"] = s.get("Status", "")
            row["detail"] = s.get("Detail", "")
            if s.get("LastError"):
                row["detail"] = "; ".join(x for x in (row["detail"], s["LastError"]) if x)
            if row["status"] == "killed" and info.get("ArrayJobId"):
                row["detail"] += "; see logs/slurm-{}_{}.out".format(info["ArrayJobId"], task)
            row["hours"] = hours(row["start"], row["end"])
        else:
            if states is None:
                states = sacct_states(info.get("ArrayJobId")) if use_sacct else {}
            state, code, node = states.get(task, ("", "", ""))
            status, detail = SACCT_STATES.get(state, ("", ""))
            if state == "CANCELLED":
                detail = ("cancelled while running, without SIGTERM (plain scancel): no end status, "
                          "provenance record left at running") if s else "cancelled before it started"
            if not status:
                if state:
                    status, detail = "unknown", "no end status (sacct {})".format(state)
                elif s:
                    status, detail = "unknown", "started, no end status (still running, or killed)"
                else:
                    status, detail = "unknown", "not started, or no status"
            if status in ("killed", "cancelled", "unknown") and info.get("ArrayJobId"):
                detail += "; see logs/slurm-{}_{}.out".format(info["ArrayJobId"], task)
            row["status"], row["detail"] = status, detail
            row["node"] = row["node"] or node
        rows.append(row)
    return info, rows


def cmd_summary(a):
    folder = os.path.abspath(a.folder)
    if not os.path.isfile(os.path.join(folder, "sessions.tsv")):
        sys.stderr.write("batch: {} is not a batch folder (no sessions.tsv)\n".format(folder))
        return 2
    info, rows = summary_rows(folder, not a.no_sacct)
    counts = {}
    for row in rows:
        counts[row["status"]] = counts.get(row["status"], 0) + 1
    order = ["finished", "failed", "killed", "cancelled", "refused", "running", "pending",
             "unknown"]
    keys = [k for k in order if k in counts] + sorted(k for k in counts if k not in order)
    text = ["Batch {}".format(os.path.basename(folder)),
            "Code {} (commit {}), submitted {} by {}".format(
                info.get("Version", "?"), info.get("Commit", "?"), info.get("Created", "?"),
                info.get("User", "?")),
            "Slurm array job {}, at most {} at once; {} CPUs, {} memory, {} per session{}{}".format(
                info.get("ArrayJobId", "?"), info.get("MaxRunning", "?"), info.get("Cpus", "?"),
                info.get("Mem", "?"), info.get("Time", "?"),
                ", a whole node each" if info.get("Exclusive") == "1" else "",
                "; on {} only".format(info["Nodelist"]) if info.get("Nodelist") else ""),
            "Summary of {}".format(now()),
            "",
            "{} session(s): {}".format(len(rows), ", ".join(
                "{} {}".format(counts[k], k) for k in keys))]
    not_finished = [r for r in rows if r["status"] != "finished"]
    finished = [r for r in rows if r["status"] == "finished"]
    to_rerun = [r for r in not_finished if r["status"] not in ("running", "pending", "refused")]
    refused = [r for r in not_finished if r["status"] == "refused"]
    if not_finished:
        text += ["", "Not finished:"]
        for r in not_finished:
            text.append("  {:>3}  {} {}  {}{}".format(
                r["task"], r["subject"], r["session"], r["status"],
                ": " + r["detail"] if r["detail"] else ""))
            if r["log"]:
                text.append("       log {}".format(os.path.relpath(r["log"], folder)
                                                   if r["log"].startswith(folder) else r["log"]))
    if finished:
        text += ["", "Finished:"]
        for r in finished:
            text.append("  {:>3}  {} {}  {} h on {}".format(
                r["task"], r["subject"], r["session"], r["hours"] or "?", r["node"] or "?"))
    text.append("")
    unfinished = os.path.join(folder, "unfinished_sessions.tsv")
    if to_rerun:
        with open(unfinished, "w", encoding="utf-8") as f:
            f.write("subject\tsession\n")
            for r in to_rerun:
                f.write("{}\t{}\n".format(r["subject"], r["session"]))
        text.append("The {} session(s) that ended without finishing are listed in {}, ready to "
                    "submit again.".format(len(to_rerun), os.path.relpath(unfinished, folder)))
        text.append("")
    elif os.path.exists(unfinished):
        os.remove(unfinished)
    if refused:
        text.append("The {} refused session(s) were being processed by another run when their "
                    "task started: they are not in unfinished_sessions.tsv.".format(len(refused)))
        text.append("")
    with open(os.path.join(folder, "summary.tsv"), "w", encoding="utf-8") as f:
        f.write("\t".join(TSV_COLUMNS) + "\n")
        for r in rows:
            f.write("\t".join(str(r[c]).replace("\t", " ") for c in TSV_COLUMNS) + "\n")
    with open(os.path.join(folder, "summary.txt"), "w", encoding="utf-8") as f:
        f.write("\n".join(text) + "\n")
    print("\n".join(text))
    return 0


# ----------------------------------------------------------------------------- main


def main(argv=None):
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = p.add_subparsers(dest="command")
    s = sub.add_parser("check-list")
    s.add_argument("list")
    s.add_argument("--rawdata", required=True)
    s.add_argument("--derivatives", required=True)
    s.add_argument("--segmentation", required=True, choices=SEGMENTATION_SOURCES)
    s.add_argument("--working", default="",
                   help="the working folders (OUTPUT_TMP_DIR): refuse sessions a live run holds")
    s.add_argument("--break-unknown", action="store_true",
                   help="accept sessions held by a run that cannot be checked "
                        "(BABOFET_BREAK_LOCK=1)")
    s = sub.add_parser("info")
    s.add_argument("folder")
    s.add_argument("--set", nargs="+", required=True, metavar="KEY=VALUE")
    s = sub.add_parser("status")
    s.add_argument("folder")
    s.add_argument("--task", type=int, required=True)
    s.add_argument("--event", required=True, choices=("start", "end"))
    s.add_argument("--log", default="")
    s.add_argument("--exit-code", type=int, default=0)
    s.add_argument("--provenance", default="")
    s.add_argument("--signal", default="")
    s = sub.add_parser("summary")
    s.add_argument("folder")
    s.add_argument("--no-sacct", action="store_true", help="do not ask sacct about unfinished tasks")
    a = p.parse_args(argv)
    commands = {"check-list": cmd_check_list, "info": cmd_info, "status": cmd_status,
                "summary": cmd_summary}
    if a.command not in commands:
        p.print_help()
        return 2
    return commands[a.command](a)


if __name__ == "__main__":
    sys.exit(main())
