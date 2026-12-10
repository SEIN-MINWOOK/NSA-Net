# NSA-Net

Source code for Noise Spectrum Authentication Neural Network (NSA-Net): CNN encoder
training with ArcFace loss, basic Grad-CAM attribution, and the FPGA authenticator.

This first version is a **code-only release**. Measured PSD workbooks, trained model
parameters, enrollment templates, test vectors, experiment outputs, and bitstreams
are not included. Consequently, this repository alone does not reproduce the measured
numerical results in the manuscript or run a programmed authenticator end to end.

## Included code

| Directory | Contents |
| --- | --- |
| `training/` | Five-fold / three-seed CNN–ArcFace notebook with basic margin Grad-CAM, and a standalone single-run CPU trainer |
| `rtl/` | CNN inference engine, normalization, cosine matching, decision logic, UART and LCD interfaces |
| `tb/` | Behavioral, initialization, novel-input, and switching-activity testbenches |
| `project/` | Vivado project creation script and board constraints |
| `scripts/deploy/` | Validation-based run selection, fixed-point reference model, HEX/golden-vector export, and precision checks |
| `scripts/board/` | UART demonstration and board verification helpers |
| `scripts/sim/`, `scripts/power/` | Simulation-waveform and power-report helper scripts |

PSD-NAT, machine-learning attack / final supplementary analysis code, and the
20-neuron synapse–neuron simulation are outside this release.

## Setup

Python 3.10 or later is recommended. Create an isolated environment and install:

```bash
python -m venv .venv
# Windows PowerShell: .venv\Scripts\Activate.ps1
# Linux/macOS: source .venv/bin/activate
python -m pip install -r requirements.txt
python scripts/check_inputs.py
```

The last command checks the code inventory and reports whether private inputs are
available. It does not train, generate data, or access the network. Use
`--require-data` when a missing private dataset should produce a nonzero exit code.

## CNN/ArcFace training and Grad-CAM

Supply the private input files in `data/raw_psd/` following [the input specification](data/README.md).
Alternatively set `NSANET_DATA_DIR` to a private directory outside the repository.
From the repository root, run:

```bash
jupyter lab training/NSPUF_final_authentication_fig3_fig4_supp.ipynb
```

Execute the notebook in order. The default `RUN_MODE="full"` uses folds 1–5 and
seeds 11, 23, and 37. `"quick"` runs one fold/seed. Outputs go to
`outputs/nspuf29_final_tsel_v1/`; set `NSANET_OUTPUT_ROOT` to override the output parent.
The source retains the original run-name and file-name conventions for compatibility.

The model transforms a 2,363-point log10 PSD into a normalized 64-dimensional
embedding. Three Conv1d–GroupNorm–ReLU blocks are followed by adaptive pooling,
a linear embedding, LayerNorm, and L2 normalization. ArcFace uses an angular margin
of 0.20 radians and scale 16 during training. Scaling and enrollment templates are
fitted using the training partition. The best checkpoint is selected on validation
data. Same-challenge interpolation is part of this base training source; PSD-NAT is
not included.

Basic Grad-CAM explains the genuine-template cosine score minus the strongest
rival-template score at the third convolutional block. The notebook exports sample
attributions, class-mean heatmaps and representative PSD/CAM panels. Output cells
have been cleared; no experimental curves are embedded in the notebook.

A simpler CPU entry point is also retained:

```bash
python training/train_29class.py
```

It trains fold 1 / seed 11 and writes `training/ckpt29/checkpoint.pt` (override with
`NSANET_TRAIN_OUTPUT`). It does not create the multi-run embeddings/summary files
expected by the deployment pipeline. Use the notebook for that pipeline.

## FPGA workflow

The supplied hardware targets the Artix-7 `xc7a75tfgg484-1` board design and Vivado
2018.3. See [FPGA implementation and private-asset workflow](docs/FPGA.md) for
the numerical formats, run-selection rule, export order, and testbench inputs.

The inference path is PSD scaling → convolutional encoder → embedding
normalization → cosine scores against 29 enrollment templates → reference-score
and rank decision. The RTL accepts a claim when its score is at least the reference
score and its ID equals the selected highest-scoring template ID.

In a Vivado Tcl console, after privately generating/restoring the required HEX files:

```tcl
source /path/to/NSA-Net/project/create_project.tcl
```

This creates `vivado/nspuf_board.xpr` and rewrites `rtl/nspuf_paths.vh` with the local
data path. The default initialization and testbenches require private files and
cannot complete from this code-only checkout alone.

## Data availability

Measured PSD spectra are presented in Supplementary Fig. S5 of the associated
manuscript. The underlying numerical data are available from the corresponding
author upon reasonable request. They are not distributed in this repository.

All private data and generated model/result directories are excluded by `.gitignore`.
Do not force-add those files. See [data/README.md](data/README.md) for the expected schema.

## Validation and provenance

[Validation](docs/VALIDATION.md) distinguishes source/synthetic smoke checks from
hardware verification. [Provenance](docs/PROVENANCE.md) records the source package
and the limited portability and scope edits. The supplied RTL is unchanged.
Vivado synthesis, implementation, timing, power analysis, and physical-board tests
have not been rerun for this packaging revision.
