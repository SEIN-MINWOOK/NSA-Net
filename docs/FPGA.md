# FPGA implementation and workflow

## Source and target

The supplied design targets Artix-7 `xc7a75tfgg484-1` (Libertron kit III) with
Vivado/xsim 2018.3. `project/nspuf_board.xdc` is specific to this board; it must be
adapted before using another board. `board_io.v` contains clock/UART/LCD support.
The board design derives the 12.5 MHz engine clock from a 100 MHz board clock.

`nspuf_engine.v` implements PSD scaling, three convolution/GroupNorm stages,
pooling and the embedding layer. `layernorm_mp.v`, `l2norm_mp.v`, and `cosauth_mp.v`
implement the final normalization and template matching. `rsqrt.v`, `seqdiv.v`, and
`sdp_ram.v` provide numerical and memory primitives. The source uses 18-bit
activations (Q5.12), 18-bit weights with tensor/layer-specific fractional scales,
and 48-bit MAC accumulation; the normalization/scoring interfaces use Q16.16.
The exact shifts, rounding, saturation, and normalization rules are defined by
the RTL and `scripts/deploy/fxp_model.py`.

The decision is `(s_claim >= s_ref) && (argmax == claim)`. The RTL maximum scan
retains the first index on an exact tie. `tau`/`tau_real` in legacy filenames or
testbench signals denotes the reference score s_ref. No decision equation is
modified by this packaging revision.

## Private training-to-hardware export

First run the training notebook with the private workbooks. Copy its completed
`runs/` directory to `data/runs/` (see `data/README.md`). Keep the raw workbooks in
`data/raw_psd/`. Then, from the repository root:

```bash
python scripts/deploy/select_run.py
python scripts/deploy/export_deploy.py
python scripts/deploy/export_engine.py
python scripts/deploy/export_golden_full.py
python scripts/deploy/export_init.py
```

The run selector uses validation metrics for selection: validation eligibility,
minimum within-query rank gap, minimum per-template gap, global validation gap,
then stopping/epoch tie-breaks. Test metrics are reported but are not used in its
selection key. The reference score is the midpoint of the minimum genuine and
maximum wrong-claim validation score for the selected run. Selection writes the
ignored `scripts/deploy/deploy_run.json`; the exporters then write private assets
under `data/`. Read each exporter header before rerunning against a new model.

`fxp_model.py` is the integer reference for the supplied hardware. `fxp_all725.py`
and `bitwidth_int8.py` are optional numerical/precision-analysis helpers, requiring
private assets. They are not prerequisites for the base RTL project.

## Vivado and testbenches

In Vivado, source `project/create_project.tcl`. The script creates a new project
in `vivado/` and rewrites `rtl/nspuf_paths.vh` to reference the local private data.
The default top is `nspuf_board_top`, and the simulation top is `nspuf_init_tb`.

| Testbench | Purpose | Private inputs |
| --- | --- | --- |
| `nspuf_init_tb.v` | Initialization and accept/reject cases | Banked initialization, exported parameters, input PSD vectors and reference score |
| `nspuf_engine_tb.v` | Engine layer/intermediate comparison | Exported parameters, PSD input and intermediate golden files |
| `nspuf_novel_tb.v` | Additional novel-input checks | `hex_init_check/` vectors/golden data plus initialized model |
| `saif_rtl_tb.v` | RTL switching activity | Initialized model and private input vectors |

`scripts/sim/sim_init_waves.tcl` configures the simulation waveform view.
Power helpers are retained in `scripts/power/`; routed checkpoints and SAIF files
are generated/private dependencies and are not provided. These scripts require
the original Vivado flow and have not been rerun in this packaging revision.

`scripts/board/demo.py` and `verify_board.py` implement the UART-side workflow.
Inspect their command-line arguments for the correct serial port and local input
directories. Actual board use requires a bitstream generated with private trained
model initialization. No programmed bitstream is distributed here.
