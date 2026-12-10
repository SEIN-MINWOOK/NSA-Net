# Source provenance and packaging edits

This code-only first version was prepared on 2026-12-10 from the author-supplied
`NSA_Net_FPGA_Reproducibility_Package.zip`.

Source archive SHA-256:
`728ddefcb7b95468cb1f83e58e1eee8fe758853a6e3e04756cdbeb79aa50044e`.

- RTL, testbenches, board constraints, Vivado Tcl, deployment/reference scripts,
  serial-board helpers and simulation/power helpers are copied unchanged.
- The standalone CPU trainer adds optional environment paths, a clear missing-data
  error, and creates its output directory only when training starts. Its model,
  loss, split, training, checkpoint selection and template calculations are retained.
- The notebook retains original source cells 4, 6, 8, 10 and 16 for configuration,
  helper library, data/split setup, training, and Grad-CAM. Cloud-drive mounting,
  automatic package installation, personal cloud paths, unrelated figure/robustness
  analyses, unused supplementary evaluation helpers and dependent caption summaries
  are removed. Outputs, execution counters and personal notebook metadata are cleared.
- Notebook paths now resolve relative to this checkout, with optional environment
  overrides. Workbook sheet selection follows the supplied CPU trainer's fallback
  for `Sheet1` workbooks; metadata is optional but checked when present. This is an
  input-format compatibility edit; the model, training and Grad-CAM equations are unchanged.
- `README.md`, this documentation, dependency ranges, `.gitignore`, and the code/input
  preflight script are added for this release.

The original archive's measured workbooks, run artifacts, checkpoints, embeddings,
generated parameter/input/golden HEX files, result logs, bitstreams and private
deployment-selection JSON are deliberately omitted. Original manifests and review
reports that enumerate those private files are not redistributed.
