#!/usr/bin/env python3
"""Large temporary files of a session's working folder (BABOFET_KEEP_TEMPORARIES).

Standard library only, Python >= 3.6.

The working folder of a session keeps every intermediate file of the run. The files listed
in TEMPORARIES are by-products of the SVRTK reconstructions and of step 6 that no step reads
again: either the derivatives hold a copy, or nothing uses them. A rerun of any step from 1a
to 7 makes them again when it needs them. Together they are about three quarters of a
working folder (about 11.5 GB of 15.6 GB for a typical session).

usage: temporaries.py clean --dir DIR --session-basename sub-X_ses-Y_dir-AP
                            [--keep] [--file RECORD] [--where TEXT]

Lists the temporaries found in DIR (regular files only, not in subfolders). Without --keep,
deletes them; with --keep, deletes nothing. Prints one line per file and a total. With --file,
adds the files, their sizes and whether they were deleted under "Temporaries" of the
provenance record (--where says which folder, in words).

Exit codes: 0 ok, 1 a file could not be deleted, 2 usage error.
"""

import argparse
import fnmatch
import os
import re
import stat
import sys

# (pattern, what it is); {B} is the session basename, sub-X_ses-Y_dir-AP
TEMPORARIES = [
    ("{B}_dwi_final_with_b0.mif",
     "step 6: uncompressed copy of the DWI with its b=0, written only to export the gradients"),
    ("{B}_dwi_final_with_b0.nii.gz",
     "step 6: the DWI with its b=0, copied to derivatives/svrtk as *_rec-svrtk_dwi.nii.gz"),
    ("{B}_tensor.mif",
     "step 6: the tensor, converted to *_tensor.nii.gz (kept) and copied to derivatives/mrtrix"),
    ("{B}_fod_csd.nii.gz",
     "step 6: the FOD, copied to derivatives/csd as *_model-csd_param-fod_dwimap.nii.gz"),
    ("{B}_fod_csd.mif",
     "step 6 of versions before #21: the FOD in MRtrix format"),
    ("_simulated_signal.nii.gz", "step 5: by-product of mirtk reconstructDWI"),
    ("recon4D.nii.gz", "step 5: by-product of mirtk reconstructDWI"),
    ("shCoeff[0-9]*.nii.gz",
     "step 5: spherical-harmonic coefficients after each iteration; shCoeff9.nii.gz is copied"
     " to derivatives/svrtk as *_rec-svrtk_SH.nii.gz"),
    ("init_SH_coeffs-init.nii.gz", "step 5: by-product of mirtk reconstructDWI"),
    ("average1.nii.gz", "by-product of the SVRTK reconstructions"),
    ("templateimage.nii.gz", "by-product of the SVRTK reconstructions"),
]

BASENAME_PATTERN = re.compile(r"^sub-[A-Za-z0-9]+_ses-[A-Za-z0-9]+(_[A-Za-z0-9]+-[A-Za-z0-9]+)*$")


def find(folder, basename):
    """Temporaries present in folder: list of (name, bytes, what), sorted by name."""
    patterns = [(p.format(B=basename), what) for p, what in TEMPORARIES]
    found = []
    for name in sorted(os.listdir(folder)):
        for pattern, what in patterns:
            if fnmatch.fnmatchcase(name, pattern):
                info = os.lstat(os.path.join(folder, name))
                if stat.S_ISREG(info.st_mode):  # not a link, a folder or anything else
                    found.append((name, info.st_size, what))
                break
    return found


def gigabytes(n):
    return "{:.1f} GB".format(n / 1e9)


def record_in_provenance(path, keep, where, folder, entries):
    """Add the files to "Temporaries" of the provenance record (kept with the session)."""
    sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
    from provenance import read_json, write_json
    record = read_json(path)
    section = record.setdefault("Temporaries", {"Keep": keep, "Files": []})
    section["Keep"] = keep
    for name, size, deleted, error in entries:
        entry = {"Path": os.path.join(os.path.abspath(folder), name), "Where": where,
                 "Bytes": size, "Deleted": deleted}
        if error:
            entry["Error"] = error
        section["Files"].append(entry)
    section["DeletedBytes"] = sum(f["Bytes"] for f in section["Files"] if f["Deleted"])
    write_json(path, record)


def cmd_clean(a):
    if not BASENAME_PATTERN.match(a.session_basename):
        sys.stderr.write("temporaries: {!r} is not a session basename (sub-X_ses-Y_dir-AP)\n"
                         .format(a.session_basename))
        return 2
    if not os.path.isdir(a.dir):
        sys.stderr.write("temporaries: {} is not a folder\n".format(a.dir))
        return 2
    found = find(a.dir, a.session_basename)
    entries, failed = [], False
    for name, size, what in found:
        error = None
        if not a.keep:
            try:
                os.remove(os.path.join(a.dir, name))
            except OSError as e:
                error, failed = e.strerror, True
        status = "kept" if a.keep else ("NOT DELETED ({})".format(error) if error else "deleted")
        print("  {:<24} {:>8}  {}".format(status, gigabytes(size), name))
        entries.append((name, size, not a.keep and error is None, error))
    total = sum(e[1] for e in entries if e[2]) if not a.keep else sum(e[1] for e in entries)
    print("Temporaries in {} ({}): {} file(s), {} {}".format(
        a.dir, a.where, len(entries), gigabytes(total), "kept" if a.keep else "deleted"))
    if failed:
        sys.stderr.write("temporaries: WARNING, some files could not be deleted (listed above)\n")
    if a.file:
        try:
            record_in_provenance(a.file, a.keep, a.where, a.dir, entries)
        except (OSError, ValueError) as e:
            sys.stderr.write("temporaries: WARNING, could not write to the provenance record {}: {}\n"
                             .format(a.file, e))
    return 1 if failed else 0


def main(argv=None):
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = p.add_subparsers(dest="command")
    s = sub.add_parser("clean")
    s.add_argument("--dir", required=True, help="the folder to clean (not its subfolders)")
    s.add_argument("--session-basename", required=True, help="sub-X_ses-Y_dir-AP")
    s.add_argument("--keep", action="store_true", help="delete nothing, only list and record")
    s.add_argument("--file", default="", help="the session's provenance record")
    s.add_argument("--where", default="working folder", help="the folder, in words, for the record")
    a = p.parse_args(argv)
    if a.command != "clean":
        p.print_help()
        return 2
    return cmd_clean(a)


if __name__ == "__main__":
    sys.exit(main())
