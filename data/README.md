# Private input data and generated model assets

This directory contains documentation only in the tracked repository. No measured
data, trained weights, templates, test vectors, or exported HEX files are supplied.

## Measured PSD input schema

Place one workbook for each challenge C01–C29 in `data/raw_psd/`, or point
`NSANET_DATA_DIR` to the directory for training. Names must begin with the challenge
ID and an underscore, for example `C01_<description>.xlsx`.

- One PSD sheet: `Data` is preferred, then `Origin`, then the first non-`Metadata` sheet.
- `Frequency_Hz`: 2,363 finite, strictly increasing values spanning 10 to 26,600 Hz.
  All workbooks must share the same native frequency grid; do not regenerate a new grid.
- `PSD_1`, `PSD_2`, …: one measured normalized PSD trace per column; the original
  dataset uses 25 traces per challenge. Values must be finite and strictly positive.
  The input quantity is the normalized current-noise PSD, S_ID / I_D^2, in Hz^-1.
  Supply PSD values, not frequency-weighted f·PSD or already log-transformed values.
- An optional `Metadata` sheet stores key/value pairs without a header. If present,
  `Challenge` must match the filename. `Processed_Data_sheet`, if provided, must
  match the selected PSD sheet. `PSD_trace_count` is recorded in the audit.

The loader computes `log10(PSD + epsilon)` and rejects incomplete, nonfinite, or
nonpositive traces. Training-only mean/std standardization follows the data split.
There must be enough independent valid records per class for the configured outer
five-fold and inner validation split. The notebook enforces at least ten per class.

## Private deployment assets

These files are generated locally or restored privately; they are not part of this release:

```text
data/
  raw_psd/                      # C01...C29 workbooks
  runs/fold_XX/seed_YYY/         # checkpoint.pt, embeddings.npz, run_summary.json, etc.
  hex_deploy/                   # params.hex, tau.hex, test_x.hex, test_meta.txt
  hex_engine/                   # mixed-precision parameters and intermediate/golden files
  hex_init/                     # banked initialization files
  hex_init_check/               # additional novel-input test vectors/golden files
```

The notebook creates its `runs/` under `outputs/<RUN_NAME>/`. Copy that directory
privately to `data/runs/` before using the original deployment exporters; do not
commit either location. The deployment scripts read `data/raw_psd/` directly;
`NSANET_DATA_DIR` is a training option, not an override for every exporter.

The additional novel-input testbench requires separately prepared private assets in
`hex_init_check/`; the ordinary export chain does not create that directory.

`.gitignore` deliberately excludes numerical data and generated assets, even after
a private experiment is rerun. For access to the underlying measured data, contact
the corresponding author of the associated manuscript.
