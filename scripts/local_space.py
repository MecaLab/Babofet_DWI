#!/usr/bin/env python3
"""Sizes from image headers, for the local-disk space checks of steps 1 and 5.

Reads headers only (nibabel loads the data lazily). Prints one integer, in kilobytes
(1 kB = 1024 bytes), rounded up. The steps multiply it by a factor of config/config.sh
(LOCAL_SPACE_FACTOR_STEP1, LOCAL_SPACE_FACTOR_STEP5).

usage:
  local_space.py stack IMAGE
      IMAGE as 32-bit floats: voxels x volumes x 4 bytes. Step 1 writes several such copies
      of each stack (MRtrix .mif files are not compressed, and float data hardly compresses).
  local_space.py reconstruction --t2 T2 --resolution MM STACK...
      the DWI reconstruction of step 5 as 64-bit floats: the voxels of the T2's field of view
      at MM mm, times the volumes of all STACKs, times 8 bytes (mirtk reconstructDWI writes
      64-bit floats on the T2 grid; the T2 is at 0.5 mm, as the reconstruction).

Exit codes: 0 ok, 1 an image cannot be read, 2 usage error.
"""
import argparse
import math
import sys

import nibabel as nib
import numpy as np


def volumes(img):
    return int(np.prod(img.shape[3:])) if len(img.shape) > 3 else 1


def kilobytes(n_bytes):
    return int(math.ceil(n_bytes / 1024.0))


def main(argv=None):
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = p.add_subparsers(dest="command")
    s = sub.add_parser("stack")
    s.add_argument("image")
    r = sub.add_parser("reconstruction")
    r.add_argument("--t2", required=True)
    r.add_argument("--resolution", required=True, type=float)
    r.add_argument("stacks", nargs="+")
    a = p.parse_args(argv)
    try:
        if a.command == "stack":
            img = nib.load(a.image)
            print(kilobytes(np.prod(img.shape[:3]) * volumes(img) * 4))
        elif a.command == "reconstruction":
            if a.resolution <= 0:
                sys.stderr.write("local_space: --resolution must be positive\n")
                return 2
            t2 = nib.load(a.t2)
            extent_mm3 = np.prod(t2.shape[:3]) * np.prod([float(z) for z in t2.header.get_zooms()[:3]])
            voxels = math.ceil(extent_mm3 / a.resolution ** 3)
            n_volumes = sum(volumes(nib.load(f)) for f in a.stacks)
            print(kilobytes(voxels * n_volumes * 8))
        else:
            p.print_help()
            return 2
    except Exception as e:  # missing file, not an image
        sys.stderr.write("local_space: cannot read an image: {}\n".format(e))
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
