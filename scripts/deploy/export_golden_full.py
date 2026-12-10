"""export_golden_full.py - 145 test PSD x 29 challenge 전체 점수 golden (bit-accurate fxp_model, RTL 과 비트 일치).
출력: hex_engine/golden_full.txt   행 = PSD,  "label s_C00 ... s_C28"  (Q16.16 정수)
판정 규칙(하드웨어와 동일): accept(c) = (s_c >= tau) and (argmax(s) == c), 동점이면 작은 번호가 1등.
"""
import os, sys
import numpy as np
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import fxp_model as fm
X, y, _, tau = fm.load_tests()
m = fm.Model(ab=18, fa=12, wb=18)
out = os.path.join(fm.DATA, "hex_engine", "golden_full.txt")
lines = []
for i in range(len(X)):
    _, s = m.forward(X[i])
    lines.append(f"{int(y[i])} " + " ".join(str(int(v)) for v in s))
open(out, "w").write("\n".join(lines) + "\n")
print("golden_full:", len(lines), "PSD x 29 ->", out)
