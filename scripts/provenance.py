#!/usr/bin/env python3
"""Provenance records for the Babofet DWI pipeline.

Standard library only, Python >= 3.6, so that it runs with whatever python3 the
cluster modules provide (no conda environment needed).

One JSON record per session, kept in the session's working folder and updated
as the run goes:

    start    create the record: code version (git), tools, containers, configuration
             (full text of the files given, e.g. the table of run exclusions), inputs.
             Refuses to start from a git working tree with uncommitted changes unless
             --allow-dirty. A record left by an earlier run of the same session is
             summarised under "PreviousRuns". Refuses to replace a record whose run is
             still alive (left at "running" by a Slurm job that is still in the queue, or by
             a process still running on this host); a record left at "running" by a run that
             has ended is kept as "interrupted" (scripts/session_lock.py).
    step     mark a step as started / finished / failed.
    note     record facts about one run (stack) under "Runs", e.g. the fieldmap check and
             the distortion correction step 1 chose for it.
    end      close the record, list the derivative files (with SHA-256 for those
             written by this run, a flag for those that are not), copy the record
             next to the derivatives, and add this version to the GeneratedBy list
             of the derivative datasets' dataset_description.json.
    sidecar  write a BIDS JSON sidecar with fixed fields plus the code version (and the
             versions of other software that made the file, with --generated-by).

scripts/temporaries.py adds to the record the large temporaries of the working folder,
deleted or kept, under "Temporaries".

Exit codes: 0 ok, 2 usage error, 3 refused (dirty working tree), 4 refused (the record
belongs to a run that is still alive).
"""

import argparse
import datetime
import hashlib
import json
import os
import shutil
import socket
import subprocess
import sys
import uuid

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import session_lock  # noqa: E402

PIPELINE_NAME = "Babofet_DWI"
CODE_URL = "https://github.com/MecaLab/Babofet_DWI"
RECORD_VERSION = 1
BIDS_VERSION = "1.10.0"

# tools whose version is recorded: name -> command (first non-empty output line is kept)
TOOL_COMMANDS = {
    "mrtrix": ["mrinfo", "-version"],
    "fsl_flirt": ["flirt", "-version"],
    "ants": ["antsRegistration", "--version"],
    "singularity": ["singularity", "--version"],
    "jq": ["jq", "--version"],
}


# ----------------------------------------------------------------------------- helpers


def now():
    return datetime.datetime.now().astimezone().isoformat(timespec="seconds")


def parse_time(text):
    """Parse the ISO strings written by now() (Python 3.6 has no fromisoformat)."""
    if text[-3] == ":":  # +02:00 -> +0200
        text = text[:-3] + text[-2:]
    return datetime.datetime.strptime(text, "%Y-%m-%dT%H:%M:%S%z")


def read_json(path):
    with open(path) as f:
        return json.load(f)


def write_json(path, data):
    """Atomic write: temporary file in the same folder, then rename.

    The temporary file is created with mode 666, which the umask (or a default ACL of the
    folder) reduces as for any file the pipeline writes, so the group can read the JSON
    files as it reads the images next to them. tempfile.mkstemp would create it with mode
    600, kept by the rename (#22).
    """
    folder = os.path.dirname(os.path.abspath(path))
    os.makedirs(folder, exist_ok=True)
    tmp = os.path.join(folder, ".tmp_{}.json".format(uuid.uuid4().hex))
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o666)
    try:
        with os.fdopen(fd, "w") as f:
            json.dump(data, f, indent=2, sort_keys=False)
            f.write("\n")
        os.replace(tmp, path)
    except BaseException:
        if os.path.exists(tmp):
            os.remove(tmp)
        raise


def sha256(path, chunk=8 * 1024 * 1024):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for block in iter(lambda: f.read(chunk), b""):
            h.update(block)
    return h.hexdigest()


def file_info(path, checksum=True):
    if not os.path.isfile(path):
        return {"Path": path, "Exists": False}
    st = os.stat(path)
    info = {
        "Path": path,
        "Size": st.st_size,
        "MTime": datetime.datetime.fromtimestamp(st.st_mtime).astimezone().isoformat(timespec="seconds"),
    }
    if checksum:
        info["SHA256"] = sha256(path)
    return info


def cached_sha256(path):
    """SHA-256 of a large file, cached in <path>.sha256 (size and mtime must match)."""
    st = os.stat(path)
    cache = path + ".sha256"
    key = "{} {}".format(st.st_size, int(st.st_mtime))
    try:
        with open(cache) as f:
            digest, cached_key = f.read().strip().split("  ", 1)
        if cached_key == key and len(digest) == 64:
            return digest
    except (OSError, ValueError):
        pass
    digest = sha256(path)
    try:
        with open(cache, "w") as f:
            f.write("{}  {}\n".format(digest, key))
    except OSError:
        pass  # read-only folder: no cache, the digest is still recorded
    return digest


def run(cmd, cwd=None, timeout=30):
    try:
        out = subprocess.run(cmd, cwd=cwd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                             timeout=timeout, check=False)
        return out.returncode, out.stdout.decode("utf-8", "replace")
    except (OSError, subprocess.SubprocessError) as e:
        return None, str(e)


def git(pipeline_dir, *args):
    code, out = run(["git", "-c", "core.fileMode=false"] + list(args), cwd=pipeline_dir)
    # rstrip only: `status --porcelain` lines start with a significant space (" M file")
    return out.rstrip() if code == 0 else None


def git_info(pipeline_dir):
    commit = git(pipeline_dir, "rev-parse", "HEAD")
    if commit is None:
        return {"Name": PIPELINE_NAME, "CodeURL": CODE_URL, "Commit": None,
                "Note": "not a git working tree: version unknown"}
    status = git(pipeline_dir, "status", "--porcelain", "--untracked-files=no") or ""
    dirty_files = [line[3:] for line in status.splitlines() if line.strip()]
    info = {
        "Name": PIPELINE_NAME,
        "CodeURL": CODE_URL,
        "Commit": commit,
        "Describe": git(pipeline_dir, "describe", "--tags", "--always"),
        "Branch": git(pipeline_dir, "rev-parse", "--abbrev-ref", "HEAD"),
        "Dirty": bool(dirty_files),
        "DirtyFiles": dirty_files,
    }
    if dirty_files:
        diff = git(pipeline_dir, "diff", "HEAD") or ""
        info["DiffSHA256"] = hashlib.sha256(diff.encode("utf-8")).hexdigest()
    return info


def version_string(pipeline):
    version = pipeline.get("Describe") or pipeline.get("Commit") or "unknown"
    return version + ("-dirty" if pipeline.get("Dirty") else "")


def tools_info():
    tools = {}
    for name, cmd in TOOL_COMMANDS.items():
        path = shutil.which(cmd[0])
        if path is None:
            tools[name] = {"Path": None}
            continue
        code, out = run(cmd)
        first = next((line.strip() for line in out.splitlines() if line.strip()), "")
        tools[name] = {"Path": path, "Version": first}
    fsldir = os.environ.get("FSLDIR")
    if fsldir:
        try:
            with open(os.path.join(fsldir, "etc", "fslversion")) as f:
                tools["fsl"] = {"FSLDIR": fsldir, "Version": f.read().strip()}
        except OSError:
            tools["fsl"] = {"FSLDIR": fsldir}
    return tools


def environment_info():
    keys = ["LOADEDMODULES", "CONDA_DEFAULT_ENV", "CONDA_PREFIX", "BABOFET_DWI_ENV",
            "BABOFET_ALLOW_DIRTY", "BABOFET_ALLOW_VERSION_MISMATCH", "BABOFET_KEEP_TEMPORARIES",
            "BABOFET_THREADS", "BABOFET_BATCH_FOLDER", "PYTHONPATH",
            "PYTHONNOUSERSITE", "SLURM_JOB_ID", "SLURM_JOB_PARTITION", "SLURM_CPUS_ON_NODE",
            "SLURM_CPUS_PER_TASK", "SLURM_ARRAY_JOB_ID", "SLURM_ARRAY_TASK_ID"]
    env = {k: os.environ[k] for k in keys if k in os.environ}
    env["Host"] = socket.gethostname()
    env["PipelinePid"] = os.getppid()  # the pipeline's shell, which calls this script
    env["ProvenancePython"] = sys.version.split()[0]
    env["ProvenancePythonPath"] = sys.executable
    return env


def python_packages():
    """Name and version of every package installed for this interpreter (the conda env of
    the pipeline, which 00_run_pipeline.sh activates before recording)."""
    try:
        from importlib.metadata import distributions
    except ImportError:  # Python < 3.8
        return None
    packages = {}
    for dist in distributions():
        name = dist.metadata["Name"]
        if name:
            packages[name] = dist.version
    return dict(sorted(packages.items(), key=lambda item: item[0].lower()))


def summary_of(record):
    """Compact view of an earlier record, kept under PreviousRuns."""
    return {
        "Pipeline": {k: record.get("Pipeline", {}).get(k) for k in ("Commit", "Describe", "Dirty")},
        "Run": record.get("Run"),
        "Steps": record.get("Steps"),
    }


# ----------------------------------------------------------------------------- commands


def cmd_start(a):
    pipeline = git_info(a.pipeline_dir)
    if pipeline.get("Dirty") and not a.allow_dirty:
        sys.stderr.write(
            "provenance: refusing to start, the pipeline has uncommitted changes:\n  "
            + "\n  ".join(pipeline["DirtyFiles"])
            + "\nCommit them, or set BABOFET_ALLOW_DIRTY=1 to run anyway (recorded as dirty).\n")
        return 3
    if pipeline.get("Commit") is None:
        sys.stderr.write("provenance: WARNING, {} is not a git working tree; "
                         "the code version cannot be recorded.\n".format(a.pipeline_dir))

    previous = []
    if os.path.isfile(a.file):
        try:
            old = read_json(a.file)
        except (OSError, ValueError):
            old = None
            previous = [{"Note": "unreadable earlier record"}]
        if old is not None:
            summary = summary_of(old)
            run = old.get("Run") or {}
            if run.get("Status") == "running":
                # an earlier run that did not close its record: still alive, or ended?
                state, why = session_lock.holder_state(old.get("Environment") or {})
                if state == "alive" or (state == "unknown" and not a.break_unknown):
                    sys.stderr.write(
                        "ERROR: the provenance record {} belongs to a run started {} that is still "
                        "running or cannot be checked ({}). This run stops, so as not to replace "
                        "it.\n".format(a.file, run.get("Start", "?"), why))
                    if state == "unknown":
                        sys.stderr.write("If that run has ended, set BABOFET_BREAK_LOCK=1 and run "
                                         "again.\n")
                    return 4
                summary["Run"] = dict(run, Status="interrupted",
                                      Note="ended without closing its record: {}".format(why))
            previous = old.get("PreviousRuns", []) + [summary]

    configs = {}
    for path in a.config:
        if os.path.isfile(path):
            with open(path) as f:
                text = f.read()
            rel = os.path.relpath(path, a.pipeline_dir)  # files outside the code: full path
            key = os.path.abspath(path) if rel.startswith(os.pardir + os.sep) else rel
            configs[key] = {
                "SHA256": hashlib.sha256(text.encode("utf-8")).hexdigest(), "Text": text}

    containers = {}
    for path in a.container:
        if os.path.isfile(path):
            info = file_info(path, checksum=False)
            info["SHA256"] = cached_sha256(path)
            containers[os.path.basename(path)] = info
        else:
            containers[os.path.basename(path)] = {"Path": path, "Exists": False}

    record = {
        "ProvenanceRecordVersion": RECORD_VERSION,
        "Pipeline": pipeline,
        "Session": {"Subject": a.subject, "Session": a.session},
        "Run": {"Start": now(), "End": None, "Status": "running"},
        "Environment": environment_info(),
        "Tools": tools_info(),
        "PythonPackages": python_packages(),
        "Containers": containers,
        "ConfigFiles": configs,
        "Inputs": [file_info(p) for p in a.input],
        "Steps": [],
        "Outputs": None,
        "PreviousRuns": previous,
    }
    write_json(a.file, record)
    print("provenance: {} {} {} -> {}".format(a.subject, a.session, version_string(pipeline), a.file))
    return 0


def cmd_step(a):
    record = read_json(a.file)
    steps = record.setdefault("Steps", [])
    if a.status == "started":
        steps.append({"Name": a.name, "Start": now(), "End": None, "Status": "running"})
    else:
        for step in reversed(steps):
            if step["Name"] == a.name and step["Status"] == "running":
                step["End"] = now()
                step["Status"] = a.status
                break
        else:
            steps.append({"Name": a.name, "Start": None, "End": now(), "Status": a.status})
    write_json(a.file, record)
    return 0


def list_outputs(folders, start):
    """Files of the derivative folders; SHA-256 for those written during this run.

    "Written during this run" = modified after the start, minus 5 minutes for clock
    differences between the compute node and the file server.
    """
    t0 = parse_time(start).timestamp() - 300
    outputs = []
    for folder in folders:
        if not os.path.isdir(folder):
            continue
        for name in sorted(os.listdir(folder)):
            path = os.path.join(folder, name)
            if not os.path.isfile(path) or name.endswith("_provenance.json") or name.startswith(".tmp_"):
                continue
            written = os.stat(path).st_mtime >= t0
            info = file_info(path, checksum=written)
            if not written:
                info["NotWrittenByThisRun"] = True
            outputs.append(info)
    return outputs


def update_dataset_description(folder, name, pipeline):
    path = os.path.join(folder, "dataset_description.json")
    try:
        desc = read_json(path)
    except (OSError, ValueError):
        desc = {}
    desc.setdefault("Name", name)
    desc.setdefault("BIDSVersion", BIDS_VERSION)
    desc.setdefault("DatasetType", "derivative")
    generated = desc.setdefault("GeneratedBy", [])
    entry = {
        "Name": PIPELINE_NAME,
        "Version": version_string(pipeline),
        "CodeURL": CODE_URL,
        "Description": "Commit {}. Sessions processed with this version say so in their "
                       "*_provenance.json.".format(pipeline.get("Commit")),
    }
    if not any(g.get("Name") == PIPELINE_NAME and g.get("Version") == entry["Version"] for g in generated):
        generated.append(entry)
        write_json(path, desc)


def cmd_end(a):
    record = read_json(a.file)
    if a.if_started_by is not None:
        env = record.get("Environment") or {}
        if env.get("PipelinePid") != a.if_started_by or env.get("Host") != socket.gethostname():
            print("provenance: {} was not started by this run (process {}): left as it is".format(
                a.file, a.if_started_by))
            return 0
    record["Run"]["End"] = now()
    record["Run"]["Status"] = a.status
    if a.failed_step:
        record["Run"]["FailedStep"] = a.failed_step
        for step in record.get("Steps", []):
            if step["Name"] == a.failed_step and step["Status"] == "running":
                step["End"] = record["Run"]["End"]
                step["Status"] = "failed"
    record["Outputs"] = list_outputs(a.outputs, record["Run"]["Start"])
    write_json(a.file, record)
    for dest in a.copy_to:
        write_json(dest, record)
    for spec in a.dataset:
        folder, _, name = spec.partition("=")
        update_dataset_description(folder, name or os.path.basename(folder), record["Pipeline"])
    leftovers = [o["Path"] for o in record["Outputs"] if o.get("NotWrittenByThisRun")]
    print("provenance: run {} ({} outputs, {} not written by this run)".format(
        a.status, len(record["Outputs"]), len(leftovers)))
    for path in leftovers:
        print("  not written by this run: " + path)
    return 0


def cmd_note(a):
    """Record KEY=VALUE facts about one run (stack) under "Runs" of the record."""
    record = read_json(a.file)
    entry = record.setdefault("Runs", {}).setdefault(a.run, {})
    for item in a.set:
        key, sep, value = item.partition("=")
        if not sep or not key:
            sys.stderr.write("provenance: note expects KEY=VALUE, got {!r}\n".format(item))
            return 2
        entry[key] = value
    write_json(a.file, record)
    return 0


def cmd_sidecar(a):
    data = {}
    for item in a.set:
        key, _, value = item.partition("=")
        try:
            data[key] = json.loads(value)
        except ValueError:
            if value.lstrip().startswith(("{", "[")):
                # meant as a JSON object or list: do not keep it as text
                sys.stderr.write("provenance: sidecar value of {} is not valid JSON: {}\n".format(key, value))
                return 2
            data[key] = value
    try:
        pipeline = read_json(a.file)["Pipeline"]
    except (OSError, ValueError, KeyError):
        # step run on its own, outside 00_run_pipeline.sh: no record to take the version from
        sys.stderr.write("provenance: WARNING, no provenance record ({}); "
                         "the sidecar gets no code version.\n".format(a.file or "unset"))
        pipeline = {"Commit": None}
    data["GeneratedBy"] = [{"Name": PIPELINE_NAME, "Version": version_string(pipeline),
                            "CodeURL": CODE_URL, "Commit": pipeline.get("Commit")}]
    for item in a.generated_by:
        name, _, version = item.partition("=")
        data["GeneratedBy"].append({"Name": name, "Version": version})
    if a.provenance_ref:
        data["Provenance"] = a.provenance_ref
    write_json(a.out, data)
    return 0


def main(argv=None):
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = p.add_subparsers(dest="command")

    s = sub.add_parser("start")
    s.add_argument("--file", required=True)
    s.add_argument("--pipeline-dir", required=True)
    s.add_argument("--subject", required=True)
    s.add_argument("--session", required=True)
    s.add_argument("--allow-dirty", action="store_true")
    s.add_argument("--break-unknown", action="store_true",
                   help="replace a record left at running by a run that cannot be checked")
    s.add_argument("--config", nargs="*", default=[])
    s.add_argument("--container", nargs="*", default=[])
    s.add_argument("--input", nargs="*", default=[])

    s = sub.add_parser("step")
    s.add_argument("--file", required=True)
    s.add_argument("--name", required=True)
    s.add_argument("--status", required=True, choices=["started", "finished", "failed"])

    s = sub.add_parser("note")
    s.add_argument("--file", required=True)
    s.add_argument("--run", required=True, help="run (stack) name, e.g. sub-X_ses-01_dir-AP_run-01")
    s.add_argument("--set", nargs="+", required=True, help="KEY=VALUE (stored as text)")

    s = sub.add_parser("end")
    s.add_argument("--file", required=True)
    s.add_argument("--status", required=True, choices=["finished", "failed"])
    s.add_argument("--failed-step")
    s.add_argument("--if-started-by", type=int, metavar="PID",
                   help="close the record only if the pipeline process PID on this host started it")
    s.add_argument("--outputs", nargs="*", default=[], help="derivative folders to list")
    s.add_argument("--copy-to", nargs="*", default=[], help="paths of copies of the record")
    s.add_argument("--dataset", nargs="*", default=[],
                   help="FOLDER=NAME of derivative datasets whose GeneratedBy is updated")

    s = sub.add_parser("sidecar")
    s.add_argument("--file", default="", help="the session's provenance record")
    s.add_argument("--out", required=True)
    s.add_argument("--set", nargs="*", default=[], help="KEY=VALUE (VALUE parsed as JSON if possible)")
    s.add_argument("--provenance-ref", help="path of the provenance copy, relative to the sidecar")
    s.add_argument("--generated-by", nargs="*", default=[],
                   help="NAME=VERSION of other software that made the file, added to GeneratedBy")

    a = p.parse_args(argv)
    commands = {"start": cmd_start, "step": cmd_step, "note": cmd_note, "end": cmd_end,
                "sidecar": cmd_sidecar}
    if a.command not in commands:
        p.print_help()
        return 2
    return commands[a.command](a)


if __name__ == "__main__":
    sys.exit(main())
