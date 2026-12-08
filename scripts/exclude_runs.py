#!/usr/bin/env python3
"""Read the table of raw runs left out of the reconstruction (EXCLUDE_RUNS_FILE).

Standard library only, Python >= 3.6.

The table is tab-separated, one row per run, with a header line naming at least these
columns (others are allowed and ignored):

    run          the run, as sub-X_ses-Y_dir-AP_run-NN (the raw file name without _dwi.nii.gz)
    reason       why it is left out (free text, not empty)
    date         when it was decided, YYYY-MM-DD
    decided_by   who decided (not empty)

usage: exclude_runs.py TABLE [--session sub-X_ses-Y]

Checks the whole table, then prints the runs of the session (all runs without --session),
one per line: run, reason, date, decided_by, tab-separated.

Exit codes: 0 ok, 2 invalid table or missing file.
"""

import argparse
import datetime
import re
import sys

COLUMNS = ("run", "reason", "date", "decided_by")
RUN_PATTERN = re.compile(r"^sub-[A-Za-z0-9]+_ses-[A-Za-z0-9]+(_[A-Za-z0-9]+-[A-Za-z0-9]+)*$")


def read_table(path):
    """Rows of the table as dicts; raises ValueError with every problem found."""
    try:
        with open(path, encoding="utf-8") as f:
            lines = [line.rstrip("\r\n") for line in f]
    except OSError as e:
        raise ValueError("cannot read {}: {}".format(path, e.strerror))
    if not lines or not lines[0].strip():
        raise ValueError("{}: no header line (expected: {})".format(path, "\t".join(COLUMNS)))
    header = [h.strip() for h in lines[0].split("\t")]
    missing = [c for c in COLUMNS if c not in header]
    if missing:
        raise ValueError("{}: missing column(s) {} in the header (columns are separated by tabs)"
                         .format(path, ", ".join(missing)))
    problems, rows, seen = [], [], {}
    for number, line in enumerate(lines[1:], start=2):
        if not line.strip():
            continue
        fields = [x.strip() for x in line.split("\t")]
        where = "{} line {}".format(path, number)
        if len(fields) != len(header):
            problems.append("{}: {} fields, the header has {}".format(where, len(fields), len(header)))
            continue
        row = dict(zip(header, fields))
        if not RUN_PATTERN.match(row["run"]) or "_run-" not in row["run"]:
            problems.append("{}: run '{}' is not of the form sub-X_ses-Y_dir-AP_run-NN"
                            .format(where, row["run"]))
        if not row["reason"]:
            problems.append("{}: empty reason".format(where))
        if not row["decided_by"]:
            problems.append("{}: empty decided_by".format(where))
        try:
            datetime.datetime.strptime(row["date"], "%Y-%m-%d")
        except ValueError:
            problems.append("{}: date '{}' is not YYYY-MM-DD".format(where, row["date"]))
        if row["run"] in seen:
            problems.append("{}: run {} already listed on line {}".format(where, row["run"], seen[row["run"]]))
        seen.setdefault(row["run"], number)
        rows.append(row)
    if problems:
        raise ValueError("\n".join(problems))
    return rows


def main(argv=None):
    p = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    p.add_argument("table")
    p.add_argument("--session", help="sub-X_ses-Y: print only the runs of this session")
    a = p.parse_args(argv)
    try:
        rows = read_table(a.table)
    except ValueError as e:
        sys.stderr.write("exclude_runs: invalid table of run exclusions:\n{}\n".format(e))
        return 2
    for row in rows:
        if a.session is None or row["run"].startswith(a.session + "_"):
            print("\t".join(row[c] for c in COLUMNS))
    return 0


if __name__ == "__main__":
    sys.exit(main())
