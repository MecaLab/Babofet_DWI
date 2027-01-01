# Babofet DWI Pipeline

An end-to-end pipeline for in-utero fetal diffusion MRI (DWI) of the baboon, written for the
BaboFet dataset (weekly fetal baboon MRI, MeCA team, Institut de Neurosciences de la Timone,
Marseille). From several motion-corrupted single-shell DWI stacks of one session, it produces a
motion-corrected super-resolution DWI at 0.5 mm aligned with the T2-weighted super-resolution
of the same session, then diffusion tensor maps and fibre orientation distributions (FODs).

- **Preprocessing** of each stack: denoising, Gibbs-ringing removal, susceptibility distortion
  correction (TOPUP with a reversed phase-encoding fieldmap, or a field estimated from the T2
  when there is none), N4 bias correction, FSL eddy (eddy currents, motion, slice-to-volume).
- **Brain extraction** with an nnU-Net model trained on fetal baboon b=0 images.
- **Super-resolution reconstruction** of b=0, b=1000 and of the full DWI signal (spherical
  harmonics) with MIRTK/SVRTK, in the space of the T2 super-resolution.
- **Diffusion modelling** with MRtrix3: tensor and its metrics (FA, MD, AD, RD), constrained
  spherical deconvolution (CSD) FODs.
- **Alignment**: rigid T2 → DWI transform, and the tissue segmentation of the T2 brought into
  DWI space.

![Pipeline overview](images/pipeline.png)

Method: Cazzolla M, et al. *An open-source pipeline for super-resolution of fetal non-human
primate diffusion MRI.* OHBM 2026, poster 2357.

## Contents

- [Pipeline steps](#pipeline-steps)
- [Inputs](#inputs)
- [Outputs](#outputs)
- [Requirements](#requirements)
- [Installation](#installation)
- [Configuration](#configuration)
  - [Run exclusions](#run-exclusions)
- [Usage](#usage)
  - [One run at a time per session](#one-run-at-a-time-per-session)
- [Provenance](#provenance)
- [Known limitations](#known-limitations)
- [Tests](#tests)
- [Repository layout](#repository-layout)

## Pipeline steps

`00_run_pipeline.sh` runs the steps below in order, for one subject and one session. Each step
is a separate script; working files go to `derivatives/intermediate/svrtk/sub-X/ses-Y/`.

| step | script | what it does | main tools |
|---|---|---|---|
| 1 | `01_preprocess_stacks.sh` | per stack: denoising, Gibbs removal, nnU-Net brain mask on the mean b=0, TOPUP (or a field from the T2 via FNIRT), N4 bias correction, eddy with slice-to-volume correction, eddy QC, mean b=0 and b=1000 | MRtrix, FSL, ANTs, nnU-Net |
| 1a | `01a_brain_extraction.sh` | new brain mask on the corrected b=0 of each stack; masked b=0 and b=1000 | nnU-Net, FSL |
| 2 | `02_register_stacks.sh` | picks the reference stack (structural similarity), registers every stack to it (rigid) | Python, FSL, MIRTK |
| 3a | `03a_reconstruct_b0.sh` | super-resolution of b=0 | MIRTK (container) |
| 3b | `03b_reconstruct_b1000.sh` | super-resolution of b=1000 | MIRTK (container) |
| 4 | `04_align_to_t2.sh` | registers the b=0 reconstruction to the T2 super-resolution; transforms of every stack to the T2 | FSL, MIRTK |
| 5 | `05_reconstruct_dwi.sh` | super-resolution of the full DWI signal (spherical harmonics, order 4, 0.5 mm) on the T2 grid | SVRTK (container) |
| 6 | `06_fit_tensor.sh` | rigid T2 → mean DWI registration, final 4D DWI with its b=0, tensor and metrics, response function (`tournier`) and CSD FODs (lmax 6) | FSL, MRtrix |
| 7 | `07_mask_propagation.sh` | brings the tissue segmentation of the T2 (manual by default, see [Configuration](#configuration)) into DWI space (nearest label) | c3d, ANTs |

`09_tractography.sh` is not called and reads an obsolete folder layout; it is kept for
reference only.

Every step stops at the first failing command (`set -e -u -o pipefail`, which also stops on an
unset variable and on a failure inside a pipe). The run then stops, and the provenance record
says `failed` and names the step (see [Provenance](#provenance)). Steps 1a to 5 also stop when
they find no stack to process in the working folder (steps 1a, 4 and 5 then say so in the log;
steps 2, 3a and 3b stop without a message).

**Step 6 works on the node's local disk.** It reads and writes multi-GB files (the uncompressed
final DWI alone takes about 6 GB for the largest sessions). On the shared storage of the INT
cluster (NFS 4.1 with pNFS), such accesses have stalled for days: an MRtrix process waits on the
filesystem, the job keeps its node and nothing moves in the log
([#19](https://github.com/MecaLab/Babofet_DWI/issues/19)). Step 6 therefore creates a folder
under `BABOFET_LOCAL_DIR` (by default `$TMPDIR`, or `/tmp`), copies its five inputs there, runs
there, and copies its outputs back to the working folder at the end; the local folder is then
removed, also when the step fails. The scratch folder of `dwi2response` goes to the same folder
(`-scratch`), and with it the temporary files of the pipes it runs. The step needs there
`LOCAL_SPACE_FACTOR` (18) times the size of the compressed DWI reconstruction
(`*_DWI_SVR_in_T2_space.nii.gz`): about 25 GB for a 1.4 GB file. With less free space, or with
`BABOFET_LOCAL_DIR` empty, it works in the working folder as before and says so in the log. The
outputs are the same either way, except in the headers of the `.mif` files: MRtrix records there
the commands that wrote them (`mrinfo -property command_history`), with the paths of the local
folder.

**Steps 1 and 5 work on the node's local disk too**
([#29](https://github.com/MecaLab/Babofet_DWI/issues/29)). On the same storage, sessions stalled
for hours to days on three nodes: eddy (step 1) while writing its outlier-free data, and
`mirtk reconstructDWI` (step 5) between two spherical-harmonic iterations. Both steps therefore
create a folder under `BABOFET_LOCAL_DIR` (`babofet-step1-<session>-*`,
`babofet-step5-<session>-*`), run every command there, and copy their outputs back
(`scripts/local_disk.sh`):

- **Step 1, one stack at a time.** Each stack gets a subfolder with a copy of its raw files (DWI,
  gradients, sidecar, fieldmap if any; the T2 and its mask when the field comes from the T2).
  Every command writes there, the nnU-Net brain mask included. At the end of the stack, its
  outputs are copied back to the working folder (its eddy QC folder replaces the earlier one)
  and its brain mask to `derivatives/svrtk`, and the subfolder is removed. The local space
  needed is that of one stack. A stack that fails leaves nothing in the working folder; the
  stacks processed before it are there.
- **Step 5.** It copies its inputs (eddy-corrected stacks, gradient tables, transforms to the T2,
  reference stack and its mask, and the T2), runs mirtk with the local folder bound as `/shared`
  and the copy of the T2 as `/t2_ref` (the command inside the container is the same as before),
  and copies its outputs back at the end. With `BABOFET_KEEP_TEMPORARIES=0`, its temporaries
  (`shCoeff*`, `recon4D`, the simulated signal...) are deleted there rather than copied back,
  and recorded, as step 6 does; the by-products it removed from the working folder before
  (`corrected*`, `orig*`, `simulated*`, `stack*`) are removed from both folders.
- **Space.** Each step estimates the space it needs from image headers
  (`scripts/local_space.py`) and checks it before it starts (step 1: before each stack).
  Step 1: `LOCAL_SPACE_FACTOR_STEP1` (20) times the stack in 32-bit floats (voxels × volumes × 4
  bytes), about 0.7 GB for a stack of 112 × 112 × 24 voxels and 31 volumes (0.39 GB measured).
  Step 5: `LOCAL_SPACE_FACTOR_STEP5` (2) times its reconstruction in 64-bit floats (the T2's
  field of view at `SVR_DWI_RESOLUTION`, times the volumes of all stacks, times 8 bytes), about
  12 GB for six such stacks on a 168 × 206 × 128 grid (7 GB measured). **Unlike step 6, steps
  1 and 5 do not fall back on the working folder**: when the local disk is short, or
  `BABOFET_LOCAL_DIR` is not a writable folder, they stop before any tool runs, with an error
  that gives the space needed and free. Free some space, point `BABOFET_LOCAL_DIR` elsewhere,
  or set it empty (`BABOFET_LOCAL_DIR=`) to work in the working folder on the shared storage,
  and run again.
- **Removal.** The local folder is removed when the step ends, whether it succeeded or failed,
  and when the job is stopped with SIGTERM (see [A batch of sessions](#a-batch-of-sessions)):
  the step exits once the running tool has ended, and in a batch every process of the pipeline
  gets the signal. A step killed at once (`SIGKILL`, a node failure) leaves it behind.
- **Outputs.** The same files, with the same names and contents, in the working folder and in
  the derivatives, and the same provenance record (the fieldmap check of step 1 still reads the
  raw files where they are, so its recorded message does not change). Only text written by the
  tools into some intermediate files names the local folder instead of the working folder: the
  command history in the headers of the `.mif` files, eddy's `*.eddy_command_txt`, and the log.
  With `BABOFET_LOCAL_DIR` empty, both steps work in the working folder as before.

**Large temporaries are deleted at the end of the run.** About three quarters of a working
folder (11.5 GB of 15.6 GB for a typical session) are files that no step reads again: the
uncompressed DWI of step 6 (`*_dwi_final_with_b0.mif`, written only to export the gradients),
copies of derivatives (`*_dwi_final_with_b0.nii.gz`, `*_tensor.mif`, `*_fod_csd.nii.gz`), and
by-products of the SVRTK reconstructions (`recon4D.nii.gz`, `_simulated_signal.nii.gz`,
`shCoeff0.nii.gz` to `shCoeff9.nii.gz`, and a few smaller ones). `scripts/temporaries.py` lists
them, with the reason for each. With `BABOFET_KEEP_TEMPORARIES=0` (the default), the run deletes
them once every step has succeeded; steps 5 and 6, when they work on the node's local disk,
delete their own there instead of copying them back. When a step fails, the working folder keeps
them all (except those of steps 5 and 6 on the local disk, which are not copied back). Every
step from 1a to 7 can be run again afterwards: none of them reads one of these files without
writing it first. The log lists the files with their sizes, and so does the provenance record
(`Temporaries`). `BABOFET_KEEP_TEMPORARIES=1` keeps them, for example to look at a
reconstruction.

### Step 1 details

- **Excluded runs.** Step 1 skips the runs listed for the session in the table of run
  exclusions (`EXCLUDE_RUNS_FILE`, see [Run exclusions](#run-exclusions)); the later steps never
  see them.
- **Distortion correction, per stack.** TOPUP is used when the reverse phase-encoding
  fieldmap of the same run (`fmap/..._dir-PA_run-N_epi`) is usable: `scripts/check_fieldmap.py`
  checks that it lies on the same grid as the DWI (voxel axes may be stored in another order)
  and that its phase encoding is along the same axis with the **opposite** polarity, comparing
  the directions in anatomical space. Otherwise (no fieldmap, a fieldmap acquired with the same
  polarity, another grid) the field is estimated by registering the b=0 to the T2 (FLIRT then
  FNIRT) and passed to eddy. The log prints the check and the choice, and the provenance record
  keeps them per run (`Runs`, see [Provenance](#provenance)).
- **T2-based field.** FNIRT registers the b=0 to the T2 (rigidly brought onto the b=0 grid
  by FLIRT), and step 1 keeps the displacement along the phase encoding. FNIRT gives it in mm,
  while eddy reads `--field` (Hz) times `TotalReadoutTime` as a shift in voxels. Step 1
  therefore writes `<run>_off_resonance_field_hz.nii.gz` = displacement / (voxel size along the
  phase encoding × `TotalReadoutTime`), with the sign of the phase-encoding polarity.
- **TOPUP acquisition parameters** take both phase-encoding vectors in the voxel axes of the
  DWI: `mrcat`, which builds the b=0 pair, puts the fieldmap on those axes.
- **Sign convention of the phase-encoding vectors.** The vectors in the acquisition files
  follow the voxel axes as stored (`i-` gives `-1 0 0`). FSL flips the first axis of images
  whose voxel-to-world matrix has a positive determinant, so for those images, with the phase
  encoding along the first axis, the sign is the opposite of `mrconvert -export_pe_eddy`'s. The
  correction does not change: TOPUP's field and the T2-based field are computed with the same
  vectors, so only the sign of the field maps in Hz is reversed for those stacks.
- **eddy acquisition parameters.** With TOPUP, eddy reads TOPUP's own file
  (`<run>_topup_acqp.txt`, row 1 is the DWI). Without TOPUP, step 1 writes a one-row file,
  `<run>_dwi_acqp.txt`, with the DWI's phase-encoding vector and `TotalReadoutTime`; eddy reads
  the T2-based field with it. `eddy_quad` gets the same file as eddy. Step 1 stops when the DWI
  sidecar has no valid `PhaseEncodingDirection` (`i`, `j` or `k`, optionally with `-`) or
  `TotalReadoutTime`.
- **eddy random seed.** eddy estimates the hyperparameters of its Gaussian-process model on
  voxels drawn at random (`--nvoxhp=5000`). Step 1 seeds this draw (`--initrand=1`). Without a
  seed, two runs on the same inputs differ from the first estimate on. The seed does not make
  eddy more accurate (it fixes one draw among others); it removes most of the run-to-run
  variation, so that two versions of the pipeline can be compared on the same session. eddy is
  still not bit-reproducible (see [Known limitations](#known-limitations)).
- **JSON sidecar.** `mrconvert -json_import` rejects arrays that are not all numbers or all
  strings (for example `DeidentificationMethodCodeSequence`, a list of objects, in some raw
  sidecars). Step 1 writes a copy of the sidecar without such entries
  (`<run>_sidecar.json` in the working folder) and uses it for `mrconvert`, `eddy` and
  `eddy_quad`; the raw sidecar is not modified. The entries left out are logged and recorded.
- **Failures.** Step 1 stops at the first failing command, so that a stack never goes on with
  files left in the working folder by an earlier run. `eddy_quad` is the exception: a failure
  of this QC report is logged and recorded (`EddyQC: failed`), and the stack goes on.

## Inputs

The pipeline reads a BIDS dataset (paths set in `config/config.sh`):

| input | path (under the BIDS root) |
|---|---|
| raw DWI stacks, single shell b=1000, phase encoding AP | `sourcedata/raw/sub-X/ses-Y/dwi/sub-X_ses-Y_dir-AP_run-NN_dwi.{nii.gz,bvec,bval,json}` |
| reversed phase-encoding b=0 (optional, one per run) | `sourcedata/raw/sub-X/ses-Y/fmap/sub-X_ses-Y_dir-PA_run-NN_epi.{nii.gz,json}` |
| T2 super-resolution (NiftyMIC), brain only | `derivatives/niftymic/sub-X/ses-Y/anat/sub-X_ses-Y_rec-niftymic_desc-brain_T2w.nii.gz` |
| its brain mask | `derivatives/niftymic/sub-X/ses-Y/anat/sub-X_ses-Y_rec-niftymic_desc-brain_mask.nii.gz` |
| tissue segmentation of the T2, manually corrected (`TISSUE_SEGMENTATION_SOURCE=manualseg`, the default) | `derivatives/manualseg/sub-X/ses-Y/anat/sub-X_ses-Y_desc-longiseg_dseg_manual.nii.gz` (or `..._dseg-manual.nii.gz`) |
| or the automatic one (`TISSUE_SEGMENTATION_SOURCE=longiseg`) | `derivatives/longiseg/sub-X/ses-Y/anat/sub-X_ses-Y_desc-longiseg_dseg.nii.gz` |
| table of run exclusions (`EXCLUDE_RUNS_FILE`) | `code/babofet_dwi/exclude_runs.tsv` (see [Run exclusions](#run-exclusions)) |

When the brain-only T2 is missing, step 4 builds it from
`..._rec-niftymic_desc-brainbg_T2w.nii.gz` and the mask, and writes it next to them.

## Outputs

| file | step | content |
|---|---|---|
| `derivatives/svrtk/sub-X/ses-Y/dwi/sub-X_ses-Y_dir-AP_run-NN_desc-brain_mask.nii.gz` | 1 | nnU-Net brain mask of each raw stack |
| `derivatives/svrtk/sub-X/ses-Y/dwi/sub-X_ses-Y_dir-AP_rec-svrtk_SH.nii.gz` | 5 | spherical-harmonic coefficients of the reconstructed signal |
| `derivatives/svrtk/sub-X/ses-Y/dwi/sub-X_ses-Y_rec-svrtk_dwi.{nii.gz,bvec,bval,json}` | 6 | reconstructed DWI, b=0 first, 0.5 mm; the JSON sidecar gives the code version |
| `derivatives/svrtk/sub-X/ses-Y/dwi/sub-X_ses-Y_dir-AP_from-T2w_to-dwi_mode-image_xfm.txt` | 6 | rigid T2 → DWI transform, an FSL `flirt` matrix (input T2, reference mean DWI) |
| `derivatives/svrtk/sub-X/ses-Y/dwi/sub-X_ses-Y_desc-tissue_segmentation.{nii.gz,json}` | 7 | tissue segmentation of the T2 in DWI space; the sidecar says which segmentation (`TissueSegmentationSource`, `TissueSegmentationFile`) |
| `derivatives/mrtrix/sub-X/ses-Y/dwi/sub-X_ses-Y_{FA,MD,AD,RD}.nii.gz` | 6 | tensor metrics |
| `derivatives/mrtrix/sub-X/ses-Y/dwi/sub-X_ses-Y_colFA.nii.gz` | 6 | principal eigenvector modulated by FA |
| `derivatives/mrtrix/sub-X/ses-Y/dwi/sub-X_ses-Y_tensor.nii.gz` | 6 | diffusion tensor |
| `derivatives/csd/sub-X/ses-Y/dwi/sub-X_ses-Y_model-csd_param-fod_dwimap.{nii.gz,json}` | 6 | fibre orientation distribution (FOD) from constrained spherical deconvolution: spherical-harmonic coefficients (MRtrix3 basis, lmax 6, 28 volumes) on the grid of the reconstructed DWI; the sidecar gives the basis, the response, the mask and the versions |
| `derivatives/csd/sub-X/ses-Y/dwi/sub-X_ses-Y_model-csd_param-fod_response.txt` | 6 | single-fibre response (`dwi2response tournier`) in MRtrix text format: zonal coefficients of degree 0, 2, 4 and 6 at b=1000 |
| `derivatives/{svrtk,mrtrix,csd}/sub-X/ses-Y/sub-X_ses-Y_desc-babofetdwi_provenance.json` | all | provenance record of the run (see [Provenance](#provenance)) |

**CSD outputs.** Their names follow BEP016, the BIDS extension proposal for diffusion
derivatives (a draft: [diffusion derivatives](https://bids-specification.readthedocs.io/en/bep016/derivatives/diffusion-derivatives.html)).
The JSON sidecar of the FOD holds the fields it defines (`Model`, `OrientationEncoding` with
the basis `mrtrix3` and the degree, `NonNegativity`, and `ResponseFunction`: type `zsh`, one
list of zonal coefficients per shell), plus the mask of the fit (`Mask`) and the versions of
this code and of MRtrix (`GeneratedBy`). MRtrix reads the FOD as it is (`tckgen`, `fod2fixel`,
...), and `dwi2fod` reads the response file. The reconstructed signal is a spherical-harmonic
series of order 4 (step 5), so the coefficients of degree 6 of the FOD come only from the
non-negativity constraint of the deconvolution. The FOD is in the space of the DWI, like the
tensor maps. In the working folder, step 6 writes the FOD as NIfTI only (`*_fod_csd.nii.gz`,
no `.mif`; deleted at the end of the run by default, see [Pipeline steps](#pipeline-steps)) and
the response as `*_response_tournier.txt`.

## Requirements

- Linux, bash. One session takes several hours and uses the CPUs it is given (64 by default
  with the Slurm scripts); the Slurm scripts ask for 300 GB of memory (peaks of up to
  263 GiB were measured with 64 CPUs).
- Free space on the node's local disk (`BABOFET_LOCAL_DIR`, see
  [Pipeline steps](#pipeline-steps)): for step 6, 18 times the size of the compressed DWI
  reconstruction, about 25 GB for the largest sessions; for step 5, about 12 GB for a large
  session; for step 1, under 1 GB (one stack at a time). The steps run one after the other, so
  the largest of these is what a session needs. On the INT cluster, `$TMPDIR` is `/tmp`, on the
  node's local disk (760 GB free on the node tested for #19).
- Space on the shared storage: the working folder of a session grows to about 15 GB during the
  run, and keeps about 4 GB after it (with `BABOFET_KEEP_TEMPORARIES=0`, the default).
- Tools on the `$PATH` (at INT, through the modules of `config/env_setup.sh`). The run stops if
  a version differs from the one below (see [Configuration](#configuration)):

  | tool | version | INT module |
  |---|---|---|
  | [MRtrix3](https://www.mrtrix.org/download/) | 3.0.8 | `mrtrix/3.0.8` |
  | [FSL](https://fsl.fmrib.ox.ac.uk/fsl/docs/install/) (incl. eddy, topup, eddy_quad) | 6.0.7.19 (`$FSLDIR/etc/fslversion`) | `FSL/0.6.0.7.18` |
  | [ANTs](https://github.com/ANTsX/ANTs) | 2.6.4 | `ANTS/0.2.6.4` |
  | [Singularity](https://docs.sylabs.io/) | 3.11 tested | `singularity` |
  | `jq`, `git`, `wget`, `unzip` | any | system |

- [conda](https://docs.conda.io/) (or mamba) to create the Python environment.
- The pipeline must run from a git clone (the provenance record reads the commit).

## Installation

### 1. Clone the repository

```bash
git clone https://github.com/MecaLab/Babofet_DWI.git
cd Babofet_DWI
```

### 2. Containers, nnU-Net weights and c3d tool

The MIRTK and SVRTK Singularity images (`sif_images/`) and the nnU-Net weights
(`tools/nnunet/.../fold_*/checkpoint_final.pth`) are not in git. Download them with:

```bash
bash scripts/download_dependencies.sh
```

The download links currently point to a personal AMU cloud folder; moving them to a team
location with checksums is [#6](https://github.com/MecaLab/Babofet_DWI/issues/6).

### 3. Python environment

All the Python code of the pipeline (nnU-Net, stack selection, padding, provenance) runs in one
conda environment, `babofet_dwi`, defined in `environment.yml` with exact versions (Python 3.12,
PyTorch 2.6.0 CPU build, nnU-Net v2 2.6.4). Create it either for yourself, by name:

```bash
conda env create -f environment.yml
```

or once for the whole team, in a shared folder, by path:

```bash
conda env create -f environment.yml -p /path/to/shared/envs/babofet_dwi
```

then give that path to the pipeline with `export BABOFET_DWI_ENV=/path/to/shared/envs/babofet_dwi`
(in your `~/.bashrc`, for example). Editing `config/config.sh` instead works too, but it leaves the
clone with an uncommitted change, and runs from such a clone are refused unless
`BABOFET_ALLOW_DIRTY=1` (see [Provenance](#provenance)). There is nothing to activate by
hand: `00_run_pipeline.sh` activates the environment itself.

If `environment.yml` changes in a later version, update the environment:

```bash
conda env update -f environment.yml --prune
```

### 4. Modules (HPC clusters)

`config/env_setup.sh` loads the modules of the tools. The version shipped is the one of the INT
cluster:

```bash
module purge
module load all
module load ANTS/0.2.6.4
module load mrtrix/3.0.8
module load singularity
module load FSL/0.6.0.7.18
```

Adapt it to your cluster, or delete it if the tools are already on the `$PATH`.

### 5. Check the installation

```bash
source scripts/setup_environment.sh && bash scripts/check_environment.sh
```

`scripts/setup_environment.sh` loads the modules, then activates the conda environment of
`BABOFET_DWI_ENV` and puts it first on the `$PATH` (the INT FSL module ships its own `python3`,
which must not run the pipeline's scripts). `scripts/check_environment.sh` checks the commands,
the tool versions, the Python packages (against `environment.yml`) and the downloaded files,
and prints what is missing. Every run does both before the first step.

## Configuration

`config/config.sh`, read by every step:

| variable | meaning | default |
|---|---|---|
| `BABOFET_BIDS_DIR` | root of the BIDS dataset | `/envau/work/meca/data/BaboFet_BIDS` |
| `RAWDATA_DIR` | raw data | `${BABOFET_BIDS_DIR}/sourcedata/raw` |
| `DERIVATIVES_DIR` | derivatives (inputs and outputs) | `${BABOFET_BIDS_DIR}/derivatives` |
| `OUTPUT_TMP_DIR` | working folder of each session | `${DERIVATIVES_DIR}/intermediate/svrtk` |
| `BABOFET_LOCAL_DIR` | where steps 1, 5 and 6 create their local work folders; empty: they work in the working folder. Can be set from the shell | `$TMPDIR`, or `/tmp` |
| `LOCAL_SPACE_FACTOR` | free space step 6 needs there, in multiples of the size of the compressed DWI reconstruction (with less, step 6 works in the working folder) | 18 |
| `LOCAL_SPACE_FACTOR_STEP1` | free space step 1 needs there for one stack, in multiples of the stack in 32-bit floats (with less, step 1 stops) | 20 |
| `LOCAL_SPACE_FACTOR_STEP5` | free space step 5 needs there, in multiples of its reconstruction in 64-bit floats (with less, step 5 stops) | 2 |
| `BABOFET_KEEP_TEMPORARIES` | large temporaries of the working folder (see [Pipeline steps](#pipeline-steps)): `0` deletes them at the end of a successful run, `1` keeps them. Can be set from the shell | `0` |
| `SVR_B0_RESOLUTION`, `SVR_B0_ITERATIONS` | b=0 super-resolution | 0.5 mm, 6 |
| `SVR_B1000_RESOLUTION`, `SVR_B1000_ITERATIONS` | b=1000 super-resolution | 0.5 mm, 6 |
| `SVR_DWI_RESOLUTION`, `SVR_DWI_ITERATIONS`, `SVR_DWI_SH_ORDER`, `SVR_DWI_BVAL` | DWI super-resolution | 0.5 mm, 10, 4, 1000 |
| `mirtk_path`, `svrtk_path`, `C3D_TOOL_PATH` | containers and c3d tool | under the clone |
| `BABOFET_DWI_ENV` | conda environment: a name or a path | `babofet_dwi` |
| `EXPECTED_MRTRIX_VERSION`, `EXPECTED_FSL_VERSION`, `EXPECTED_ANTS_VERSION` | versions required at start | 3.0.8, 6.0.7.19, 2.6.4 |
| `NTHR` | threads of the MRtrix commands of step 6 (the other tools use the CPUs the job may use): `BABOFET_THREADS`, which `submit_batch.sh` sets from `--cpus` | 64 |
| `EXCLUDE_RUNS_FILE` | table of the raw runs left out (see [Run exclusions](#run-exclusions)); empty: none | `${BABOFET_BIDS_DIR}/code/babofet_dwi/exclude_runs.tsv` |
| `TISSUE_SEGMENTATION_SOURCE` | segmentation of the T2 brought into DWI space by step 7: `manualseg` (manually corrected, `derivatives/manualseg`) or `longiseg` (automatic, `derivatives/longiseg`) | `manualseg` |

`config/config.sh` is part of the code: a change must be committed before a run (see
[Provenance](#provenance)), and its full text is kept in the provenance record of every run.

**Tissue segmentation.** The two segmentations have the same grid and labels (the manual one is
the automatic one corrected by hand). The run looks for the chosen one at its start: if the
session has none (or, for `manualseg`, two different files under the two spellings), the log
warns at the start and step 7 stops with the error, after steps 1 to 6.

### Run exclusions

The raw runs left out of the reconstruction are listed in a table kept with the data, not in
this repository, since it names subjects: `EXCLUDE_RUNS_FILE`, by default
`code/babofet_dwi/exclude_runs.tsv` under the BIDS root. Tab-separated, with a header line:

| column | content |
|---|---|
| `run` | the run, as the raw file name without `_dwi.nii.gz`: `sub-X_ses-Y_dir-AP_run-NN` |
| `reason` | why it is left out |
| `date` | when it was decided, `YYYY-MM-DD` |
| `decided_by` | who decided |

```
run	reason	date	decided_by
sub-X_ses-Y_dir-AP_run-03	motion in most volumes	2026-12-07	A. Name
```

Other columns are allowed and ignored. At the start of every run, `scripts/exclude_runs.py`
checks the whole table (header, a valid run name, a non-empty reason and author, a valid date,
no run listed twice) and the run stops if the table is missing or invalid. The provenance
record keeps the full text of the table and, under `Runs`, each excluded run of the session
with its reason, date and author. The log warns when an excluded run has no raw file (a typo
in the name, for example). To check the table by hand:
`python3 scripts/exclude_runs.py /path/to/exclude_runs.tsv`.

## Usage

Run every command from the root of the clone. There is no need to load modules or activate
the environment beforehand.

### One session

```bash
bash 00_run_pipeline.sh sub-Aziza ses-01
```

### On a Slurm cluster

```bash
sbatch sbatch_run.sh sub-Aziza ses-01
```

`sbatch_run.sh` submits one session (partition, memory and time are set in its header); the
logs go to `logs2/<job id>.out` and `.err`.

### One run at a time per session

Two runs of the same session would write the same working folder and the same provenance
record. A run therefore takes the **lock of the session's working folder** before it writes
anything there (`derivatives/intermediate/svrtk/sub-X/ses-Y/.babofet_dwi_lock/`,
`scripts/session_lock.py`), and gives it back when it ends: finished, failed or stopped by
SIGTERM. The lock records who holds it (`holder.json`): Slurm job and array task, host, PID of
the pipeline, user, start.

A run that finds the session held by a live run **stops at once with exit code 75**, without
writing anything, and its log names the holder:

```
ERROR: session sub-X ses-Y is being processed by another run, which holds the lock
.../.babofet_dwi_lock: sub-X ses-Y, Slurm job 1234_5, host node16, PID 4321, user me, since
2026-01-01T10:17:29+01:00 (Slurm job 1234_5 on node16 is RUNNING). This run stops without
writing anything.
```

It also stops if the session's provenance record was left at `running` by a run that is still
alive, which covers runs of earlier versions of the pipeline (they take no lock).

A lock whose holder has ended without giving it back (a job killed at once by a plain `scancel`,
a node failure) is **stale**: the next run breaks it and says so in its log. The holder has
ended when its Slurm job is no longer in `squeue` (or has ended), when it is the very job that
runs again (requeue), or, outside Slurm, when its PID no longer exists on the same host. Its
provenance record, left at `running`, is kept under `PreviousRuns` as `interrupted`.

When the holder cannot be checked (another host and no Slurm job, or `squeue` not answering),
the run stops too. If you know that run has ended, delete the lock, or run with
`BABOFET_BREAK_LOCK=1`:

```bash
python3 scripts/session_lock.py status --dir derivatives/intermediate/svrtk/sub-X/ses-Y   # who holds it
rm -r derivatives/intermediate/svrtk/sub-X/ses-Y/.babofet_dwi_lock
```

A holder known to be alive is never overridden, even with `BABOFET_BREAK_LOCK=1`. Moving a
working folder aside moves its lock with it.

### A batch of sessions

`submit_batch.sh` submits a list of sessions as one Slurm job array, with at most a given
number running at once (the sessions share the storage), and writes a summary when they have
all ended. The list has one session per line, subject and session separated by spaces or a tab;
empty lines and lines starting with `#` are ignored:

```
# sessions.txt
sub-01 ses-01
sub-01 ses-02
sub-02 ses-01
```

```bash
bash submit_batch.sh sessions.txt
bash submit_batch.sh --dry-run --max-running 2 --exclude node17 sessions.txt
```

| option | meaning | default |
|---|---|---|
| `--name NAME` | name of the batch, in its folder and job names | the list's file name without extension |
| `--max-running N` | at most N sessions at once | 4, or 1 with `--nodelist` |
| `--partition NAME` | Slurm partition | `interactive` |
| `--mem SIZE` | memory per session | `300GB` |
| `--cpus N` | CPUs per session (`--cpus-per-task`); step 6 uses N threads | 64 |
| `--time LIMIT` | time limit per session | `150:00:00` |
| `--exclude NODES` | nodes not to use, as for `sbatch --exclude` | none |
| `--nodelist NODE` | run the sessions on this one node only (`sbatch --nodelist`); see below | any node |
| `--exclusive` | give each session a whole node (`sbatch --exclusive`); refused where the partition forces node sharing; see below | off |
| `--dry-run` | check the list and show what would be submitted; create nothing | |

Before submitting, the script checks:

- the list: format, each session once, and the inputs of each session (DWI runs, T2
  super-resolution or its `brainbg` image, T2 mask, and the tissue segmentation of
  `TISSUE_SEGMENTATION_SOURCE`). It lists every problem and submits nothing if there is one;
- that no session of the list is being processed: a lock held by a live run, or a provenance
  record left at `running` by a live run, is a problem (see
  [One run at a time per session](#one-run-at-a-time-per-session)); the dry run says it too;
- the table of run exclusions;
- the code: the clone must have no uncommitted changes, unless `BABOFET_ALLOW_DIRTY=1`;
- how the partition shares its nodes (`scontrol show partition`): `--exclusive` is refused
  where the partition is set to `OverSubscribe=FORCE`, and the script warns when sessions may
  share a node (see below). The dry run shows the setting.

**Sharing nodes.** A session needs its peak memory (up to about 265 GB with 64 CPUs) only
during step 5, about 1 to 2 h of a run of 4 to 13 h; most of the run needs a few GB. Two
sessions on the same node share its CPUs, and two sessions in step 5 at the same time can need
more memory than the node has (a node failure, or processes stalled on the shared storage).
Two Slurm settings decide whether Slurm keeps sessions apart:

- whether memory is a consumable resource: `scontrol show config | grep SelectTypeParameters`.
  It is when the value ends in `_Memory` (or is `CR_Memory`). Where it is not, `--mem` only
  leaves out the nodes that have less memory installed than asked, and does not take the jobs
  already running into account: two jobs that each ask for most of a node's memory can run on
  it together.
- how the partition shares its nodes: `scontrol show partition <name> | grep -o
  'OverSubscribe=[^ ]*'`. With `NO` or `YES`, a job can ask for a whole node with
  `--exclusive`. With `FORCE` or `FORCE:n`, Slurm runs up to n jobs on each core whatever the
  jobs ask, and the partition's setting takes precedence over a job's `--exclusive`: two
  sessions of 64 CPUs can then run on one node of 64 cores, each about half as fast, and share
  its memory.

So:

- where the partition forces sharing, give each session its own node: one batch per node with
  `--nodelist`, which runs its sessions one after the other (`--max-running` is then 1 unless
  given). Jobs of other users can still be placed on the same node; only the cluster's
  administrators can prevent that (memory as a consumable resource, or a partition that does
  not force sharing);
- elsewhere, where memory is not counted, use `--exclusive`: each session gets a whole node,
  and the node's other CPUs stay idle;
- where memory is counted and the partition does not force sharing, `--mem` is enough.

```bash
# two nodes that have the memory of a session, each running its own list
bash submit_batch.sh --nodelist node15 --name part1 part1.txt
bash submit_batch.sh --nodelist node16 --name part2 part2.txt
```

It then creates the batch folder, under `logs/batches/` of the clone (or under
`BABOFET_BATCH_DIR`), named by date, time and batch name, and submits two jobs: the job array,
one task per session (`scripts/batch_task.sh`), and a summary job that runs once every task
has ended (`sbatch --dependency afterany`). It prints the job IDs and the commands to follow,
summarise and cancel the batch.

**The tasks run a frozen copy of the code.** The batch folder holds a git worktree of the
commit of the clone at submission (`code/`, listed by `git worktree list`), with the clone's
uncommitted changes when they are allowed, and links to what git does not hold (containers,
nnU-Net weights). Every session of the batch therefore runs the same code, however long the
batch takes, and the clone can be used meanwhile (other branches, other runs).

| in the batch folder | content |
|---|---|
| `sessions.tsv` | the sessions; task n is line n + 1 |
| `batch.json` | the submission: commit, resources, options, job IDs |
| `code/` | the frozen copy of the code (and `code.diff`, the uncommitted changes, if any) |
| `logs/<sub>_<ses>_<commit>_<job id>.log` | the session's log (standard output and error) |
| `logs/slurm-<array id>_<task>.out` | the task's own lines, and Slurm's messages (time limit, memory) |
| `status/<task>.json` | the task's start, end, node, exit code, failed step and last error |
| `summary.txt`, `summary.tsv` | the outcome of each session |
| `unfinished_sessions.tsv` | the sessions that ended without finishing, as a list to submit again |

The summary can be written at any time, from anywhere:

```bash
python3 logs/batches/<batch>/code/scripts/batch.py summary logs/batches/<batch>
```

Each session is:

- `finished`;
- `failed`, with the failed step from its provenance record, or `stopped before its provenance
  record` when the run did not start (environment check, for example);
- `killed`: stopped by SIGTERM (time limit, or cancelled as below); its record is closed at the
  step it was in;
- `cancelled`: killed at once by a plain `scancel` (its record stays at `running`), or cancelled
  before it started;
- `refused`: the session was being processed by another run when the task started (exit code
  75); nothing was written. Refused sessions are not put in `unfinished_sessions.tsv`;
- `running` or `pending`, while the batch runs; `unknown` when a task left no end status and
  `sacct` says nothing either.

A task that left no end status is looked up with `sacct`. To run the unfinished sessions again,
with the same or a newer commit:

```bash
bash submit_batch.sh --name rerun logs/batches/<batch>/unfinished_sessions.tsv
```

**Stopping a batch.** On the INT cluster, neither the time limit nor a plain `scancel` sends
SIGTERM to the processes of a batch job: they are killed at once, the provenance record stays at
`running`, and the summary only knows what `sacct` says. So `submit_batch.sh` asks Slurm for
SIGTERM to each task 5 minutes before its time limit (`--signal B:TERM@300`). The task passes
it on to the pipeline, which runs in its own process group: the pipeline closes its record and
exits, and the task writes its end status. To stop a batch the same way, cancel the pending
tasks, then send SIGTERM to the running ones:

```bash
scancel --state=PENDING <array job>
scancel --signal=TERM --batch <array job>
```

A step 1, 5 or 6 killed at once leaves its folder on the node's local disk
(`$TMPDIR/babofet-step{1,5,6}-<session>-*`).

A session cannot run in two batches (or a batch and `sbatch_run.sh`) at the same time: the
second run is refused (see [One run at a time per session](#one-run-at-a-time-per-session)).
The frozen copy stays with the batch folder; to delete a batch folder, first
`git worktree remove --force logs/batches/<batch>/code`.

### Run specific steps

Comment out the steps to skip in `00_run_pipeline.sh` (this makes the working tree dirty: see
`BABOFET_ALLOW_DIRTY` below). The steps read the files of the earlier steps from the working
folder.

```bash
# Example: skip the preprocessing

#echo "STEP 1: Preprocessing individual DWI stacks..."
#run_step 01_preprocess_stacks.sh
#echo "✅ STEP 1 complete."
#echo "-----------------------------------------"

#echo "STEP 1a: Extracting brain mask..."
#run_step 01a_brain_extraction.sh
#echo "✅ STEP 1a complete."
#echo "-----------------------------------------"

echo "STEP 2: Registering stacks to reference..."
run_step 02_register_stacks.sh
...
```

Skipped steps are absent from the provenance record of the run; the steps of an earlier run
stay listed under `PreviousRuns`.

### Environment variables

| variable | effect |
|---|---|
| `BABOFET_DWI_ENV=<name or path>` | use another conda environment than the one of `config/config.sh` |
| `BABOFET_ALLOW_DIRTY=1` | run even though the clone has uncommitted changes (recorded as dirty) |
| `BABOFET_ALLOW_VERSION_MISMATCH=1` | run even though a tool or Python package differs from the expected version (recorded) |
| `BABOFET_LOCAL_DIR=<folder>` | where steps 1, 5 and 6 create their local work folders (default `$TMPDIR`, or `/tmp`); empty (`BABOFET_LOCAL_DIR=`): they work in the working folder, on the shared storage |
| `BABOFET_KEEP_TEMPORARIES=1` | keep the large temporaries of the working folder (default `0`: deleted at the end of a successful run); recorded |
| `BABOFET_THREADS=<n>` | threads of the MRtrix commands of step 6 (default 64; `submit_batch.sh` sets it from `--cpus`); recorded |
| `BABOFET_BATCH_DIR=<folder>` | where `submit_batch.sh` creates batch folders (default `logs/batches` in the clone) |
| `BABOFET_BREAK_LOCK=1` | break the lock of a session (or replace a record left at `running`) when its holder cannot be checked; never when it is alive (see [One run at a time per session](#one-run-at-a-time-per-session)) |

For example: `BABOFET_ALLOW_DIRTY=1 bash 00_run_pipeline.sh sub-Aziza ses-01`. The tasks of a
batch inherit the environment of `submit_batch.sh`.

## Provenance

Every run writes one JSON record per session (`scripts/provenance.py`, Python standard library
only):

- the code version: commit, `git describe`, branch, and whether the working tree had uncommitted
  changes (with the list of files and a hash of the diff);
- tool versions (MRtrix, FSL, ANTs, Singularity, jq), loaded modules, conda environment, Slurm
  job (and, in a batch, the array job, the task and the batch folder), CPUs, threads, host;
- the name and version of every Python package of the conda environment;
- SHA-256 of the two containers (cached next to each image in `<image>.sha256`);
- the full text of `config/config.sh`, `config/env_setup.sh` and the table of run exclusions;
- the inputs (raw DWI and fieldmaps, T2 super-resolution and its mask, tissue segmentation)
  with SHA-256;
- each step with its start, end and status, and the failed step if any;
- per run (stack), under `Runs`: the fieldmap check, the distortion correction used (`topup` or
  `t2-registration`), the sidecar entries left out, and a failed eddy QC if any; for an excluded
  run, `Excluded` with the reason, date and author from the table;
- the files of the session's derivative folders, with SHA-256 for those written by this run and
  `NotWrittenByThisRun` for the others (leftovers of earlier runs);
- the large temporaries of the working folder, under `Temporaries`: each file with its size,
  where it was (the working folder, or the node's local disk for steps 5 and 6), and whether it
  was deleted;
- a summary of earlier runs of the same session (`PreviousRuns`); a run that ended without
  closing its record (killed at once) is listed as `interrupted`, with the reason.

Where it goes:

| file | content |
|---|---|
| `derivatives/intermediate/svrtk/sub-X/ses-Y/sub-X_ses-Y_provenance.json` | the record, updated during the run |
| `derivatives/intermediate/svrtk/sub-X/ses-Y/.babofet_dwi_lock/holder.json` | the lock of the session, while a run holds it |
| `derivatives/{svrtk,mrtrix,csd}/sub-X/ses-Y/sub-X_ses-Y_desc-babofetdwi_provenance.json` | copies, written at the end (success or failure) |
| `derivatives/svrtk/sub-X/ses-Y/dwi/sub-X_ses-Y_rec-svrtk_dwi.json` | BIDS sidecar: `SkullStripped`, code version, pointer to the record |
| `derivatives/svrtk/sub-X/ses-Y/dwi/sub-X_ses-Y_desc-tissue_segmentation.json` | sidecar of the segmentation in DWI space: its source (`manualseg` or `longiseg`) and file, code version, pointer to the record |
| `derivatives/csd/sub-X/ses-Y/dwi/sub-X_ses-Y_model-csd_param-fod_dwimap.json` | BIDS sidecar (BEP016) of the FOD: model, response, mask, versions of this code and of MRtrix, pointer to the record |
| `derivatives/{svrtk,mrtrix,csd}/dataset_description.json` | `GeneratedBy` gains one entry per code version that wrote into the dataset |

The JSON files get the same permissions as the other outputs: those that the umask of the job
(or a default ACL of the folder) leaves to a new file.

The run **refuses to start when the pipeline has uncommitted changes** (file-mode changes and
untracked files are ignored), so that every output can be traced to a commit. To run anyway, set
`BABOFET_ALLOW_DIRTY=1`; the record and the version string then say `dirty`.

The run also refuses to replace a record left at `running` by a run that is still alive (see
[One run at a time per session](#one-run-at-a-time-per-session)).

## Known limitations

- Files of an earlier run stay in the working folder. Steps 1a to 5 find their stacks by
  listing the working folder, so a stack left by an earlier run (a run since excluded, for
  example) is processed again with the new ones. Run a session again from an empty working
  folder.
- The T2-based distortion correction (stacks without a usable fieldmap) failed in eddy in every
  earlier version of this repository (eddy was given TOPUP's acquisition file, which only exists
  with TOPUP), and its field was too strong by the voxel size along the phase encoding (the
  displacement in mm was used as if in voxels). Stacks corrected this way by an earlier version
  must be processed again.
- eddy (step 1) is not bit-reproducible, so two runs of a session on the same inputs give
  slightly different results in every step from eddy on. With the seed (`--initrand=1`), two
  runs of eddy are identical up to the end of its volume-to-volume stage, then drift apart in
  the slice-to-volume stage (first difference in the 7th significant digit, probably the order
  of floating-point sums across the 64 threads). Measured on one stack (one b=0, 30 b=1000
  volumes), between two runs: the diffusion-weighted volumes, as a block, placed 0.13 mm and
  0.13° apart relative to the b=0, and a median relative difference of 2.3 % in the corrected
  image. Without the seed (earlier versions): 0.49 mm, 0.66° and 5.6 %. Most of the block's
  shift comes from eddy's post-eddy alignment of shells to the b=0, which depends on the
  estimated hyperparameters. Sessions processed by an earlier version do not need to be
  processed again for this: their eddy result is one draw of the same variation.
- Sessions processed by an earlier version have their FOD and response only in the working
  folder (`*_fod_csd.{mif,nii.gz}`, `*_response_tournier.txt`). Running step 6 again writes
  them to `derivatives/csd`.
- Earlier versions wrote the JSON files (provenance records, sidecars,
  `dataset_description.json`) readable by their owner only (mode 600,
  [#22](https://github.com/MecaLab/Babofet_DWI/issues/22)). A file that a later run writes again
  gets the usual permissions; for the others, their owner can let the group read them once:
  `find /path/to/derivatives -name '*.json' -perm 600 -exec chmod g+r {} +`.
- Sessions processed by an earlier version had the automatic segmentation (LongiSeg) brought
  into DWI space, without a sidecar. Running step 7 again brings the manual one.
- The working folders of sessions processed by an earlier version keep their large temporaries
  (about 11.5 GB per session) until the session is run again.
- Steps 1, 5 and 6 work on the node's local disk; the other steps read and write their (smaller)
  files in the working folder, and the copies of the inputs and outputs of steps 1, 5 and 6 still
  go through the shared storage. When the local disk is short, step 6 works in the working
  folder, while steps 1 and 5 stop.
- A step killed at once (`SIGKILL`, a node failure) leaves its folder on the node's local disk;
  nothing removes it later.

## Tests

`tests/local_disk/run_tests.sh` checks steps 1 and 5 on the node's local disk without the
cluster, the data or the containers: it runs both steps on a synthetic session (tiny NIfTI
images), with MRtrix, FSL, ANTs, nnU-Net and singularity replaced by stand-ins
(`tests/local_disk/stub_tool.sh`) and the real Python and jq. It compares the local mode with the
working-folder mode (same files and contents, same derivatives, same provenance notes; no tool
given a path in the dataset), and checks short space, a folder that cannot be written, a failing
command, SIGTERM, excluded runs and the temporaries of step 5. It needs bash, Python with nibabel
and numpy, and jq, and takes about a minute:

```bash
bash tests/local_disk/run_tests.sh
```

## Repository layout

```
00_run_pipeline.sh         runs all steps for one session
01_ ... 07_*.sh            the steps (see Pipeline steps)
09_tractography.sh         unused, kept for reference
sbatch_run.sh              Slurm submission of one session
submit_batch.sh            Slurm submission of a batch of sessions (job array, summary)
environment.yml            conda environment of the Python code
config/config.sh           paths, parameters, choices (run exclusions table, segmentation),
                           environment name, expected tool versions
config/env_setup.sh        module loads (INT cluster)
scripts/                   helpers: nnU-Net brain mask, fieldmap check, reference-stack
                           selection, padding, provenance, session lock, run exclusions,
                           large temporaries, batches (task, list check, summary), environment check,
                           dependency download, local disk (steps 1 and 5)
tests/local_disk/          tests of steps 1 and 5 on the local disk, with stub tools
tools/                     c3d affine tool, identity transforms, nnU-Net model metadata
images/                    figures of this README
```
