"""export_engine.py — 재설계 엔진(nspuf_engine.v, A18 Q5.12 / W18)용 파라미터 + bit-exact golden.
값은 전부 fxp_model.Model(ab=18, fa=12, wb=18) 이 실제로 쓰는 정수 그대로 (golden 과 일치 보장).
출력: fpga/hex_engine/params.hex, params_map.txt, golden.txt, dump_psd0_*.hex
"""
import os, sys
import numpy as np
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import fxp_model as fm

OUT = os.path.join(fm.DATA, "hex_engine"); os.makedirs(OUT, exist_ok=True)
m = fm.Model(ab=18, fa=12, wb=18); P = m.P
order = [("SC_MEAN", P["SC_MEAN"]), ("SC_INV", P["SC_INV"])]
for b in (1, 2, 3):
    order += [(f"C{b}_W", m.W[f"C{b}_W"][0]), (f"C{b}_B", m.bias(f"C{b}_B")),
              (f"G{b}_G", P[f"G{b}_G"]), (f"G{b}_B", P[f"G{b}_B"])]
order += [("FC_W", m.W["FC_W"][0]), ("FC_B", m.bias("FC_B")), ("LN_G", P["LN_G"]), ("LN_B", P["LN_B"]),
          ("T", P["T"]), ("CFG", np.array([m.W[n][1] for n in ["C1_W", "C2_W", "C3_W", "FC_W"]], np.int64))]
vals, mp, off = [], [], 0
for i, (n, a) in enumerate(order):
    a = np.asarray(a, np.int64).ravel(); vals.append(a); mp.append(f"{i} {n} {len(a)} {off}"); off += len(a)
allv = np.concatenate(vals)
open(os.path.join(OUT, "params.hex"), "w").write("\n".join(f"{int(v) & 0xFFFFFFFF:08x}" for v in allv) + "\n")
open(os.path.join(OUT, "params_map.txt"), "w").write("\n".join(mp) + "\n")
print("fw (C1,C2,C3,FC) =", order[-1][1].tolist(), " params words =", off)

X, y, Sfp, tau_q = fm.load_tests()
lines = []
for i in range(len(X)):
    tr = {"dump": {}} if i == 0 else None
    z, s = m.forward(X[i], trace=tr)
    a = int(np.argmax(s)); sb = int(s[a]); sc = int(s[y[i]])
    acc = int(a == y[i] and sb >= tau_q)
    lines.append(f"{y[i]} {a} {sb} {sc} {acc}")
    if i == 0:
        for k, v in tr["dump"].items():
            open(os.path.join(OUT, f"dump_psd0_{k}.hex"), "w").write("\n".join(f"{int(q) & 0x3FFFF:05x}" for q in v.ravel()) + "\n")
        open(os.path.join(OUT, "dump_psd0_z.hex"), "w").write("\n".join(f"{int(q) & 0xFFFFFFFF:08x}" for q in z) + "\n")
open(os.path.join(OUT, "golden.txt"), "w").write("\n".join(lines) + "\n")
print("golden lines:", len(lines), " first:", lines[0])
