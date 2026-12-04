#!/usr/bin/env python3
"""Check that a reverse phase-encoding fieldmap can be used with topup for a DWI stack.

Called by step 1 (01_preprocess_stacks.sh) before topup. topup needs the b=0 image of the
DWI and the fieldmap on the same grid, with phase encoding along the same axis in OPPOSITE
directions. Some raw sessions have a "PA" fieldmap acquired with the same polarity as the
DWI, which gives topup nothing to estimate the distortion from.

Phase-encoding directions are compared in anatomical space: the BIDS PhaseEncodingDirection
(i, j, k with an optional "-") of each image is turned into an anatomical direction with that
image's own voxel axes (its affine). The two images may store their voxels in different orders
(for example a reversed slice axis): MRtrix's mrcat, which builds the b0 pair, brings the
fieldmap onto the voxel axes of the DWI, so the fieldmap's phase-encoding vector is given in
the DWI's voxel axes as well.

Output, one line on stdout, fields separated by "|" (a whitespace separator would merge empty
fields when bash reads them):

    <status>|<DWI PE vector>|<fieldmap PE vector in DWI axes>|<message>

status: "reversed" (usable with topup), "same-polarity", "different-axis", "grid-mismatch" or
"unreadable". PE vectors are "x y z" in the DWI's voxel axes, as topup's --datain expects
(empty when unknown). Exit code 0 whatever the status; 2 on a usage error.

usage: check_fieldmap.py DWI.nii.gz DWI.json FMAP.nii.gz FMAP.json
"""
import json
import sys

import nibabel as nib
import numpy as np

OPPOSITE = {"L": "R", "R": "L", "A": "P", "P": "A", "S": "I", "I": "S"}


def pe_letter(axcodes, pe):
    """Anatomical letter (RAS+ codes of nibabel) the phase encoding points to, or None."""
    if not pe or pe[0] not in "ijk" or pe not in ("i", "i-", "j", "j-", "k", "k-"):
        return None
    code = axcodes["ijk".index(pe[0])]
    return OPPOSITE[code] if pe.endswith("-") else code


def vector_in_axes(axcodes, letter):
    """topup vector, in the voxel axes given by axcodes, for an anatomical direction."""
    v = [0, 0, 0]
    for axis, code in enumerate(axcodes):
        if code == letter:
            v[axis] = 1
        elif code == OPPOSITE[letter]:
            v[axis] = -1
    return " ".join(str(x) for x in v)


def check(dwi_nii, dwi_json, fmap_nii, fmap_json):
    try:
        dwi, fmap = nib.load(dwi_nii), nib.load(fmap_nii)
        with open(dwi_json) as f:
            pe_dwi = json.load(f).get("PhaseEncodingDirection")
        with open(fmap_json) as f:
            pe_fmap = json.load(f).get("PhaseEncodingDirection")
    except Exception as e:  # missing file, bad JSON, unreadable image
        return "unreadable", "", "", f"cannot read the images or sidecars: {e}"

    ax_dwi, ax_fmap = nib.aff2axcodes(dwi.affine), nib.aff2axcodes(fmap.affine)
    letter_dwi, letter_fmap = pe_letter(ax_dwi, pe_dwi), pe_letter(ax_fmap, pe_fmap)
    vec_dwi = vector_in_axes(ax_dwi, letter_dwi) if letter_dwi else ""
    if letter_dwi is None or letter_fmap is None:
        return ("unreadable", vec_dwi, "",
                f"PhaseEncodingDirection missing or invalid (DWI {pe_dwi!r}, fieldmap {pe_fmap!r})")

    # same grid once the fieldmap's axes are matched to the DWI's (flips and permutations allowed)
    shape_fmap, zooms_fmap = fmap.shape[:3], fmap.header.get_zooms()[:3]
    for axis, code in enumerate(ax_dwi):
        matches = [b for b, c in enumerate(ax_fmap) if c in (code, OPPOSITE[code])]
        if len(matches) != 1:
            return ("grid-mismatch", vec_dwi, "",
                    f"voxel axes do not correspond (DWI {''.join(ax_dwi)}, fieldmap {''.join(ax_fmap)})")
        b = matches[0]
        if dwi.shape[axis] != shape_fmap[b] or not np.isclose(
                dwi.header.get_zooms()[axis], zooms_fmap[b], rtol=1e-3):
            return ("grid-mismatch", vec_dwi, "",
                    f"grid differs: DWI {dwi.shape[:3]} {''.join(ax_dwi)}, "
                    f"fieldmap {fmap.shape[:3]} {''.join(ax_fmap)}")

    vec_fmap = vector_in_axes(ax_dwi, letter_fmap)
    detail = (f"DWI {pe_dwi} on {''.join(ax_dwi)} (towards {letter_dwi}), "
              f"fieldmap {pe_fmap} on {''.join(ax_fmap)} (towards {letter_fmap})")
    if letter_fmap == OPPOSITE[letter_dwi]:
        return "reversed", vec_dwi, vec_fmap, detail
    if letter_fmap == letter_dwi:
        return "same-polarity", vec_dwi, vec_fmap, detail
    return "different-axis", vec_dwi, vec_fmap, detail


def main(argv):
    if len(argv) != 4:
        sys.stderr.write(__doc__)
        return 2
    print("|".join(field.replace("|", "/") for field in check(*argv)))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
