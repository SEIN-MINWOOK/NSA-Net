# Validation of the first code-only version

The following checks passed locally on 2026-12-10:

- Code-only file inventory and exclusion of measured workbooks, trained parameters,
  test vectors, experiment results and notebook outputs.
- Python and notebook-cell syntax checks, personal absolute-path checks, and basic
  credential-signature checks.
- Byte comparison of all 29 copied RTL, testbench, project, deployment, board,
  simulation and power helper files against the supplied source package.
- AST comparison confirming unchanged model, training, split, base interpolation,
  enrollment-template and Grad-CAM calculations.
- CNN forward pass producing normalized 64-D embeddings; notebook and standalone
  CPU model outputs were identical for the same random input and weights.
- ArcFace loss backpropagation with finite, nonzero encoder gradients.
- Synthetic workbook loading, including `Data` and `Sheet1`, with matching notebook
  and CPU-loader results.
- One synthetic training epoch, checkpoint/embedding export, run reload, and the full
  retained Grad-CAM calculation, aggregation and plotting cell.
- Fixed-point arithmetic sanity checks for signed division, wrapping, saturation and
  reciprocal square root.

The temporary synthetic inputs were used only for software smoke checks and are not
experimental data or evidence of authentication accuracy. They are not included in
this repository. Measured-dataset training was not repeated for this packaging revision.

Test environment: Python 3.12.14, PyTorch 2.14.1+cpu, NumPy 2.3.5, pandas 3.0.1,
scikit-learn 1.9.1, matplotlib 3.11.2 and openpyxl 3.1.5. Dependency ranges in
`requirements.txt` are API-oriented compatibility guidance, not a claim that every
version in each range was tested. CUDA, serial-board access and Vivado were not tested
in these smoke checks.

Vivado compilation, synthesis, implementation, timing closure, power analysis and
physical-board execution have not been rerun on this cleaned checkout. The code-only
release omits the private assets needed for end-to-end hardware validation. The
copied hardware source and helper scripts retain their original behavior.
