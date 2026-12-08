# --------- Directories Parameters ---------
BABOFET_BIDS_DIR=/envau/work/meca/data/BaboFet_BIDS
RAWDATA_DIR=${BABOFET_BIDS_DIR}/sourcedata/raw
DERIVATIVES_DIR=${BABOFET_BIDS_DIR}/derivatives
OUTPUT_TMP_DIR=${DERIVATIVES_DIR}/intermediate/svrtk

# Step 6 reads and writes multi-GB files: it works in a folder created under this directory
# (the node's local disk), then copies its outputs back to the working folder. Set it empty
# (BABOFET_LOCAL_DIR=) to work in the working folder. Can be overridden from the shell.
BABOFET_LOCAL_DIR="${BABOFET_LOCAL_DIR-${TMPDIR:-/tmp}}"
# Free space step 6 needs there, as a multiple of the size of its DWI input (compressed):
# about 17, estimated from the file sizes of the largest session seen (inputs, outputs, and the
# uncompressed copies made by dwi2response). With less free space, step 6 works in the
# working folder.
LOCAL_SPACE_FACTOR=18

# Large temporary files of the working folder: by-products of the SVRTK reconstructions and of
# step 6 that no step reads again, about three quarters of the folder (list and reasons in
# scripts/temporaries.py). 0: deleted at the end of a successful run, and step 6 does not copy
# them back from the node's local disk. 1: kept. Every step from 1a to 7 can be rerun either
# way. Can be overridden from the shell (BABOFET_KEEP_TEMPORARIES=1 sbatch ...).
export BABOFET_KEEP_TEMPORARIES="${BABOFET_KEEP_TEMPORARIES:-0}"


# --------- Reconstruction ---------
SVR_B0_RESOLUTION="0.5"      # Isotropic resolution for b0 SVR
SVR_B0_ITERATIONS="6"        # Iterations for b0 SVR

SVR_B1000_RESOLUTION="0.5"      # Isotropic resolution for b0 SVR
SVR_B1000_ITERATIONS="6"        # Iterations for b0 SVR

SVR_DWI_RESOLUTION="0.5"     # Isotropic resolution for the final DWI reconstruction
SVR_DWI_ITERATIONS="10"      # Iterations for dwi SVR
SVR_DWI_SH_ORDER="4"         # Spherical Harmonics order
SVR_DWI_BVAL="1000"          # The b-value shell to reconstruct


# --------- SOFTWARE ---------
export mirtk_path="$PWD/sif_images/mirtk.sif"
export svrtk_path="$PWD/sif_images/svrtk.sif"

C3D_TOOL_PATH="$PWD/tools/c3d_affine_tool"

# --------- Software environment (see README, Installation) ---------
# Conda environment of the pipeline, built from environment.yml: a name (conda env list) or
# a path (conda env create -p). 00_run_pipeline.sh activates it once, after the modules of
# config/env_setup.sh, so that every step uses it. Can be overridden from the shell.
export BABOFET_DWI_ENV="${BABOFET_DWI_ENV:-babofet_dwi}"

# Versions the pipeline is validated with. scripts/check_environment.sh stops the run when a
# tool differs, unless BABOFET_ALLOW_VERSION_MISMATCH=1 (the provenance record keeps the
# versions actually used). FSL is read from $FSLDIR/etc/fslversion: at INT the module
# FSL/0.6.0.7.18 reports 6.0.7.19.
EXPECTED_MRTRIX_VERSION="3.0.8"
EXPECTED_FSL_VERSION="6.0.7.19"
EXPECTED_ANTS_VERSION="2.6.4"

# --------- Choices that change the outputs (see README, Configuration) ---------
# Raw runs left out of the reconstruction: a tab-separated table kept with the data, not in
# this repository, since it names subjects (columns run, reason, date, decided_by; see
# scripts/exclude_runs.py). The run stops if the table is missing or invalid. Empty
# (EXCLUDE_RUNS_FILE=): no run is left out. The provenance record keeps the table's text.
EXCLUDE_RUNS_FILE="${BABOFET_BIDS_DIR}/code/babofet_dwi/exclude_runs.tsv"

# Tissue segmentation of the T2 that step 7 brings into DWI space:
#   manualseg  the manually corrected segmentation, derivatives/manualseg (step 7 stops with
#              an error if the session has none; the run warns at its start)
#   longiseg   the automatic segmentation, derivatives/longiseg
TISSUE_SEGMENTATION_SOURCE=manualseg

# --------- Other Parameters ---------
# Threads of the MRtrix commands of step 6; the other tools use the CPUs the job may use.
# submit_batch.sh sets BABOFET_THREADS to the CPUs it asks Slurm for (--cpus). Can be
# overridden from the shell.
NTHR="${BABOFET_THREADS:-64}"
