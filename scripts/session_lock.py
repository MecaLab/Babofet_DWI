#!/usr/bin/env python3
"""One run at a time per session: the lock of a session's working folder.

Standard library only, Python >= 3.6 (like provenance.py).

00_run_pipeline.sh takes the lock before it writes anything in the working folder, and
releases it when the run ends (success, failure or SIGTERM). A second run of the same session
then refuses to start instead of overwriting the files and the provenance record of the first.

The lock is a folder, LOCK_NAME in the working folder, holding holder.json: who holds it
(Slurm job and array task, host, PID of the pipeline, user, start). It is taken atomically,
also on a network filesystem: holder.json is written in a private folder that is then renamed
to LOCK_NAME, and the rename fails if LOCK_NAME exists.

A lock whose holder is gone is stale, and the next run breaks it (and says so):
    - its Slurm job is no longer known to squeue, or has ended;
    - it is this very Slurm job (requeued), on another host or with a PID that has ended;
    - outside Slurm, on this host, its PID no longer exists.
When the holder cannot be checked (another host and no Slurm job, squeue failing), the run
refuses unless --break-unknown (BABOFET_BREAK_LOCK=1). A holder that is alive is never
overridden.

    acquire  take the lock; prints the token that release needs. Exit 4 if refused.
    release  give the lock back (only with the token of the holder).
    status   say whether the working folder is locked, and whether its holder is alive.

provenance.py and batch.py use holder_state() for the runs recorded in provenance records.

Exit codes: 0 ok, 2 usage error, 4 refused (the session is held by another run).
"""

import argparse
import datetime
import errno
import json
import os
import shutil
import socket
import subprocess
import sys
import uuid

LOCK_NAME = ".babofet_dwi_lock"
UNREADABLE = ("unknown", "holder.json missing or unreadable")
HOLDER_FILE = "holder.json"
EXIT_REFUSED = 4

# Slurm states of a job that has ended (squeue may still list it for a few minutes)
ENDED_STATES = {"BOOT_FAIL", "CANCELLED", "COMPLETED", "DEADLINE", "FAILED", "NODE_FAIL",
                "OUT_OF_MEMORY", "PREEMPTED", "REVOKED", "TIMEOUT"}


def now():
    return datetime.datetime.now().astimezone().isoformat(timespec="seconds")


def slurm_job():
    """The Slurm job of this process, as squeue -j takes it: <array>_<task> for an array task."""
    array, task = os.environ.get("SLURM_ARRAY_JOB_ID"), os.environ.get("SLURM_ARRAY_TASK_ID")
    if array and task:
        return "{}_{}".format(array, task)
    return os.environ.get("SLURM_JOB_ID") or None


def job_of(info):
    """The Slurm job of a holder or of a provenance record's Environment, or None."""
    array, task = info.get("SLURM_ARRAY_JOB_ID"), info.get("SLURM_ARRAY_TASK_ID")
    if array and task:
        return "{}_{}".format(array, task)
    return info.get("SLURM_JOB_ID") or None


def squeue_state(job):
    """(state, problem): the job's state as squeue gives it, "GONE" when squeue no longer
    knows the job, or (None, why) when squeue cannot tell."""
    try:
        p = subprocess.run(["squeue", "-h", "-j", job, "-o", "%T"], stdout=subprocess.PIPE,
                           stderr=subprocess.PIPE, universal_newlines=True, timeout=60)
    except FileNotFoundError:
        return None, "squeue not found"
    except subprocess.TimeoutExpired:
        return None, "squeue did not answer within 60 s"
    lines = [line.strip() for line in p.stdout.splitlines() if line.strip()]
    if p.returncode == 0:
        return (lines[0] if lines else "GONE"), ""
    if "invalid job id" in p.stderr.lower():
        return "GONE", ""
    return None, "squeue: {}".format(p.stderr.strip() or "exit code {}".format(p.returncode))


def pid_alive(pid):
    try:
        os.kill(int(pid), 0)
    except ProcessLookupError:
        return False
    except PermissionError:  # exists, another user's
        return True
    except (ValueError, TypeError, OverflowError):
        return None
    return True


def holder_state(info):
    """("alive" | "dead" | "unknown", explanation) for a holder: a lock's holder.json, or the
    Environment of a provenance record (SLURM_* variables, Host, PipelinePid)."""
    job = job_of(info)
    host = info.get("Host")
    pid = info.get("PipelinePid")
    here = socket.gethostname()
    if job and job == slurm_job():
        # this very job: requeued, unless the holder is another process of it on this host
        if host == here and pid and pid_alive(pid) and int(pid) != os.getppid():
            return "alive", "process {} of this Slurm job {} on {}".format(pid, job, host)
        return "dead", "Slurm job {} is this job (requeued or restarted)".format(job)
    if job:
        state, problem = squeue_state(job)
        if state is None:
            return "unknown", "Slurm job {} on {}: {}".format(job, host or "?", problem)
        if state == "GONE" or state in ENDED_STATES:
            return "dead", "Slurm job {} has ended ({})".format(
                job, "no longer in squeue" if state == "GONE" else state)
        return "alive", "Slurm job {} on {} is {}".format(job, host or "?", state)
    if host == here and pid:
        alive = pid_alive(pid)
        if alive is not None:
            return ("alive" if alive else "dead"), "process {} on {} {}".format(
                pid, host, "is running" if alive else "has ended")
    return "unknown", "no Slurm job, {}".format(
        "on another host ({})".format(host) if host and host != here else "no process to check")


def lock_path(folder):
    return os.path.join(folder, LOCK_NAME)


def read_holder(lock):
    try:
        with open(os.path.join(lock, HOLDER_FILE)) as f:
            return json.load(f)
    except (OSError, ValueError):
        return None


def describe(holder):
    if not holder:
        return "a holder that cannot be read"
    job = job_of(holder)
    return "{} {}, {}host {}, PID {}, user {}, since {}".format(
        holder.get("Subject", "?"), holder.get("Session", "?"),
        "Slurm job {}, ".format(job) if job else "", holder.get("Host", "?"),
        holder.get("PipelinePid", "?"), holder.get("User", "?"), holder.get("Start", "?"))


def set_aside(lock, label, token):
    """Rename the lock folder out of the way (atomic), then delete it. False if it was gone."""
    aside = "{}.{}-{}-{}".format(lock, label, (token or "x")[:8], uuid.uuid4().hex[:6])
    try:
        os.rename(lock, aside)
    except FileNotFoundError:
        return False, None
    return True, aside


def try_take(folder, holder):
    """Rename a prepared folder to the lock: True if taken, False if the lock exists."""
    lock = lock_path(folder)
    tmp = "{}.new-{}".format(lock, holder["Token"][:12])
    os.mkdir(tmp)
    try:
        with open(os.path.join(tmp, HOLDER_FILE), "w") as f:
            json.dump(holder, f, indent=2)
            f.flush()
            os.fsync(f.fileno())
        try:
            os.rename(tmp, lock)
            return True
        except OSError as e:
            if e.errno in (errno.EEXIST, errno.ENOTEMPTY, errno.EISDIR):
                return False
            raise
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


def cmd_acquire(a):
    folder = os.path.abspath(a.dir)
    if not os.path.isdir(folder):
        sys.stderr.write("session_lock: no folder {}\n".format(folder))
        return 2
    holder = {
        "Token": uuid.uuid4().hex, "Subject": a.subject, "Session": a.session,
        "Host": socket.gethostname(), "PipelinePid": a.pid, "User": os.environ.get("USER"),
        "Start": now(), "SLURM_JOB_ID": os.environ.get("SLURM_JOB_ID"),
        "SLURM_ARRAY_JOB_ID": os.environ.get("SLURM_ARRAY_JOB_ID"),
        "SLURM_ARRAY_TASK_ID": os.environ.get("SLURM_ARRAY_TASK_ID"),
        "BatchFolder": os.environ.get("BABOFET_BATCH_FOLDER"),
    }
    lock = lock_path(folder)
    for _ in range(3):
        if try_take(folder, holder):
            print(holder["Token"])
            return 0
        other = read_holder(lock)
        state, why = holder_state(other) if other else UNREADABLE
        if state == "alive" or (state == "unknown" and not a.break_unknown):
            sys.stderr.write(
                "ERROR: session {} {} is being processed by another run, which holds the lock {}: "
                "{} ({}). This run stops without writing anything.\n".format(
                    a.subject, a.session, lock, describe(other), why))
            if state == "unknown":
                sys.stderr.write(
                    "If that run has ended, delete the lock (rm -r {}) or set "
                    "BABOFET_BREAK_LOCK=1, and run again.\n".format(lock))
            return EXIT_REFUSED
        moved, aside = set_aside(lock, "stale", (other or {}).get("Token"))
        if not moved:
            continue  # another run broke it first: try again
        kept = read_holder(aside)
        if other and kept and kept.get("Token") != other.get("Token"):
            # a run took the lock between our reading and our renaming: give it back
            try:
                os.rename(aside, lock)
            except OSError:
                pass
            sys.stderr.write("ERROR: session {} {}: another run took the lock {} while this one "
                             "was breaking a stale lock; this run stops.\n".format(
                                 a.subject, a.session, lock))
            return EXIT_REFUSED
        shutil.rmtree(aside, ignore_errors=True)
        sys.stderr.write("session_lock: broke the stale lock of {} ({}{})\n".format(
            describe(other), why, "; BABOFET_BREAK_LOCK=1" if state == "unknown" else ""))
    sys.stderr.write("ERROR: session {} {}: could not take the lock {}\n".format(
        a.subject, a.session, lock))
    return EXIT_REFUSED


def cmd_release(a):
    lock = lock_path(os.path.abspath(a.dir))
    holder = read_holder(lock)
    if holder is None:
        sys.stderr.write("session_lock: WARNING, no lock to release in {}\n".format(a.dir))
        return 0
    if holder.get("Token") != a.token:
        sys.stderr.write("session_lock: WARNING, the lock {} is held by {}, not by this run: "
                         "left in place\n".format(lock, describe(holder)))
        return 0
    moved, aside = set_aside(lock, "released", a.token)
    if moved:
        shutil.rmtree(aside, ignore_errors=True)
    return 0


def cmd_status(a):
    lock = lock_path(os.path.abspath(a.dir))
    if not os.path.isdir(lock):
        print("free")
        return 0
    holder = read_holder(lock)
    state, why = holder_state(holder) if holder else UNREADABLE
    print("{}\t{}\t{}".format(state, describe(holder), why))
    return 0


def main(argv=None):
    p = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    sub = p.add_subparsers(dest="command")
    s = sub.add_parser("acquire", help="take the lock of a working folder; prints the token")
    s.add_argument("--dir", required=True, help="the session's working folder")
    s.add_argument("--subject", required=True)
    s.add_argument("--session", required=True)
    s.add_argument("--pid", type=int, default=os.getppid(),
                   help="PID of the pipeline (default: the parent of this process)")
    s.add_argument("--break-unknown", action="store_true",
                   help="break a lock whose holder cannot be checked (BABOFET_BREAK_LOCK=1)")
    s = sub.add_parser("release", help="give the lock back")
    s.add_argument("--dir", required=True)
    s.add_argument("--token", required=True)
    s = sub.add_parser("status", help="free, or the holder and whether it is alive")
    s.add_argument("--dir", required=True)
    a = p.parse_args(argv)
    if not a.command:
        p.print_help()
        return 2
    return {"acquire": cmd_acquire, "release": cmd_release, "status": cmd_status}[a.command](a)


if __name__ == "__main__":
    sys.exit(main())
