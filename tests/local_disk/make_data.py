#!/usr/bin/env python3
"""Synthetic session for tests/local_disk/run_tests.sh: tiny real NIfTI images, no subject data.

usage: make_data.py BIDS_ROOT TEMPLATE

BIDS_ROOT gets sub-T/ses-01 with two DWI runs (8 x 8 x 6 voxels, 5 volumes, phase encoding j-):
run-01 with a reverse phase-encoding fieldmap (topup path), run-02 without (T2 path); the raw
sidecars hold an entry MRtrix cannot import (a list of objects). derivatives/niftymic gets a
T2 (16 x 16 x 12 voxels at 0.5 mm) and its mask. TEMPLATE is the 4D image the stub tools copy
for their image outputs.
"""
import json
import os
import sys

import nibabel as nib
import numpy as np


def save(data, path, affine):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    nib.save(nib.Nifti1Image(data, affine), path)


def write(path, text):
    with open(path, "w") as f:
        f.write(text)


def main(root, template):
    rng = np.random.default_rng(0)
    dwi_affine = np.diag([2.0, 2.0, 3.0, 1.0])
    save(rng.random((8, 8, 6, 5)).astype(np.float32), template, dwi_affine)

    raw = os.path.join(root, "sourcedata", "raw", "sub-T", "ses-01")
    for run in ("01", "02"):
        base = os.path.join(raw, "dwi", "sub-T_ses-01_dir-AP_run-{}_dwi".format(run))
        save((rng.random((8, 8, 6, 5)) * 1000).astype(np.int16), base + ".nii.gz", dwi_affine)
        write(base + ".bval", "0 1000 1000 1000 1000\n")
        write(base + ".bvec", "0 1 0 0 1\n0 0 1 0 1\n0 0 0 1 0\n")
        write(base + ".json", json.dumps({
            "PhaseEncodingDirection": "j-", "TotalReadoutTime": 0.05,
            "SliceTiming": [0.0, 0.1, 0.2, 0.3, 0.4, 0.5],
            "DeidentificationMethodCodeSequence": [{"CodeValue": "113100"}]}))
    fmap = os.path.join(raw, "fmap", "sub-T_ses-01_dir-PA_run-01_epi")
    save((rng.random((8, 8, 6, 1)) * 1000).astype(np.int16), fmap + ".nii.gz", dwi_affine)
    write(fmap + ".json", json.dumps({"PhaseEncodingDirection": "j", "TotalReadoutTime": 0.05}))

    anat = os.path.join(root, "derivatives", "niftymic", "sub-T", "ses-01", "anat",
                        "sub-T_ses-01_rec-niftymic_desc-brain")
    t2_affine = np.diag([0.5, 0.5, 0.5, 1.0])
    save(rng.random((16, 16, 12)).astype(np.float32), anat + "_T2w.nii.gz", t2_affine)
    save(np.ones((16, 16, 12), dtype=np.uint8), anat + "_mask.nii.gz", t2_affine)


if __name__ == "__main__":
    if len(sys.argv) != 3:
        sys.stderr.write(__doc__)
        sys.exit(2)
    main(sys.argv[1], sys.argv[2])
