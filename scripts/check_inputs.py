"""Read-only code inventory and private-input preflight (standard library only)."""
import argparse
from pathlib import Path
import os
import re

ROOT = Path(__file__).resolve().parents[1]

def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--require-data", action="store_true",
                        help="exit nonzero when the private measured workbooks are missing")
    args = parser.parse_args()
    required = [
        "training/train_29class.py", "training/NSPUF_final_authentication_fig3_fig4_supp.ipynb",
        "project/create_project.tcl", "project/nspuf_board.xdc",
        "rtl/nspuf_paths.vh", "data/README.md",
    ]
    tcl = (ROOT / "project/create_project.tcl").read_text(encoding="utf-8")
    required += ["rtl/" + x for x in re.search(r"set rtl \[list (.*?)\]", tcl).group(1).split()]
    required += ["tb/" + x for x in ("nspuf_init_tb.v", "nspuf_engine_tb.v", "nspuf_novel_tb.v")]
    missing = [x for x in required if not (ROOT / x).is_file()]
    print("Code inventory:", "PASS" if not missing else "FAIL: " + ", ".join(missing))
    data_dir = Path(os.environ.get("NSANET_DATA_DIR", str(ROOT / "data/raw_psd")))
    found = set()
    if data_dir.is_dir():
        for p in data_dir.iterdir():
            m = re.match(r"^(C[0-9]{2})_", p.name, re.I)
            if p.is_file() and p.suffix.lower() in {".xlsx", ".xlsm", ".xls"} and m:
                found.add(m.group(1).upper())
    absent = [f"C{i:02d}" for i in range(1, 30) if f"C{i:02d}" not in found]
    print(f"Private workbook filenames: {29-len(absent)}/29 expected challenge IDs found")
    print("This checks filenames only; the training loader validates numerical content.")
    if absent:
        print("Private data are not included in the code-only release. See data/README.md.")
    print("FPGA private directories:")
    for d in ("runs", "hex_deploy", "hex_engine", "hex_init", "hex_init_check"):
        print(f"  data/{d}: {'present' if (ROOT / 'data' / d).is_dir() else 'not supplied'}")
    return int(bool(missing) or (args.require_data and bool(absent)))

if __name__ == "__main__":
    raise SystemExit(main())
