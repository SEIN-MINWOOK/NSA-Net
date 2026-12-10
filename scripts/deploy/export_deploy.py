"""export_deploy.py — 배포 run(select_run.py 결과) → RTL 적재용 Q16.16 hex + τ_s + outer-test 벡터.

출력: fpga/hex_deploy/
  params.hex     : p_sel 순서대로 이어붙인 전체 파라미터 (Q16.16, fxp_model 입력)
  params_map.txt : p_sel, 개수, 시작 offset
  tau.hex        : τ_s (Q16.16)
  test_x.hex     : outer-test PSD (raw log10) N×2363
  test_meta.txt  : 행마다 "label g_argmax g_s_best_q g_s_true_q g_accept_true"  (FP32 golden, PyTorch 학습 run 저장값)
  run_info.txt   : run, τ_s, 규칙, 생성시각
사용: python export_deploy.py
"""
import os, sys, json, importlib.util, datetime
import numpy as np, torch

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(os.path.dirname(HERE))
FPGA = os.path.join(ROOT, "data")
RUNS = os.path.join(FPGA, "runs")
DATADIR = os.path.join(FPGA, "raw_psd")
OUT = os.path.join(FPGA, "hex_deploy"); os.makedirs(OUT, exist_ok=True)

sel = json.load(open(os.path.join(HERE, "deploy_run.json")))
r = sel["selected"]; run_dir = os.path.join(RUNS, f"fold_{r['fold']:02d}", f"seed_{r['seed']:03d}")
ck = torch.load(os.path.join(run_dir, "checkpoint.pt"), map_location="cpu", weights_only=False)
sd = ck["state_dict"]; emb = np.load(os.path.join(run_dir, "embeddings.npz"))
tau = float(r["val_tau"])

def q(a):
    qi = np.rint(np.asarray(a, np.float64).ravel() * 65536.0).astype(np.int64)
    return np.clip(qi, -(2**31), 2**31 - 1)
def hx(qi): return "\n".join(f"{int(v) & 0xFFFFFFFF:08x}" for v in qi) + "\n"

# ---- 파라미터: params_map.txt 순서 (p_sel 0..18) ----
P = [("SC_MEAN", ck["scaler_mean"]), ("SC_INV", 1.0 / np.asarray(ck["scaler_std"], np.float64))]
for b in (1, 2, 3):
    P += [(f"C{b}_W", sd[f"block{b}.0.weight"].numpy()), (f"C{b}_B", sd[f"block{b}.0.bias"].numpy()),
          (f"G{b}_G", sd[f"block{b}.1.weight"].numpy()), (f"G{b}_B", sd[f"block{b}.1.bias"].numpy())]
P += [("FC_W", sd["embedding.weight"].numpy()), ("FC_B", sd["embedding.bias"].numpy()),
      ("LN_G", sd["embedding_norm.weight"].numpy()), ("LN_B", sd["embedding_norm.bias"].numpy()),
      ("T", ck["templates"])]
allq, mp, off = [], [], 0
for i, (n, a) in enumerate(P):
    qi = q(a); allq.append(qi); mp.append(f"{i} {n} {len(qi)} {off}"); off += len(qi)
open(os.path.join(OUT, "params.hex"), "w").write(hx(np.concatenate(allq)))
open(os.path.join(OUT, "params_map.txt"), "w").write("\n".join(mp) + "\n")
open(os.path.join(OUT, "tau.hex"), "w").write(hx(q([tau])))

# ---- outer-test 벡터 ----
spec = importlib.util.spec_from_file_location("t", os.path.join(ROOT, "training", "train_29class.py"))
t = importlib.util.module_from_spec(spec); sys.modules["t"] = t; spec.loader.exec_module(t)
X, Y, _, cids = t.load_measured_psd(DATADIR, t.CONFIG)
ti = emb["test_indices"].astype(int); tl = emb["test_labels"].astype(int); S = emb["test_scores"]
assert (Y[ti] == tl).all(), "label mismatch: local data != run split"
open(os.path.join(OUT, "test_x.hex"), "w").write(hx(q(X[ti])))
lines = []
for n in range(len(ti)):
    s = S[n]; a = int(s.argmax()); y = int(tl[n])
    acc = int((s[y] >= tau) and (a == y))
    lines.append(f"{y} {a} {int(q([s.max()])[0])} {int(q([s[y]])[0])} {acc}")
open(os.path.join(OUT, "test_meta.txt"), "w").write("\n".join(lines) + "\n")
open(os.path.join(OUT, "run_info.txt"), "w").write(
    f"run fold={r['fold']} seed={r['seed']} ({os.path.relpath(run_dir, ROOT)})\ntau_s {tau:.8f} q16=0x{int(q([tau])[0]) & 0xffffffff:08X}\n"
    f"rule {sel['rule']}\nn_test {len(ti)}\nparams_words {off}\ncreated {datetime.datetime.now().isoformat()}\n")
print(f"exported run f{r['fold']}s{r['seed']}: tau={tau:.6f}, {len(ti)} test PSD, {off} param words -> {OUT}")
