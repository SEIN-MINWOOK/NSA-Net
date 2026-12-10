"""fxp_all725.py — 배포 run(f1s11) weight로 725 PSD 전체(train/val/test) FP32 vs 고정소수점 판정 일치 검사.
수치 충실도(numerical fidelity) 검사이므로 split 무관하게 모든 PSD 사용. τ 근처 샘플 수를 늘리는 목적."""
import os, sys, json, importlib.util
import numpy as np, torch
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import fxp_model as fm
sel = json.load(open(os.path.join(fm.HERE, "deploy_run.json")))["selected"]
run = os.path.join(fm.RUNS, f"fold_{sel['fold']:02d}", f"seed_{sel['seed']:03d}")
ck = torch.load(os.path.join(run, "checkpoint.pt"), map_location="cpu", weights_only=False)
spec = importlib.util.spec_from_file_location("t", fm.TRAIN_PY)
t = importlib.util.module_from_spec(spec); sys.modules["t"] = t; spec.loader.exec_module(t)
X, Y, _, _ = t.load_measured_psd(fm.RAW, t.CONFIG)
cfg = ck["config"]
m = t.PSDEncoderArcFace(len(ck["class_ids"]), channels=tuple(cfg["channels"]), pool_positions=cfg["pool_positions"],
        embedding_dim=cfg["embedding_dim"], group_count=cfg["group_count"], dropout=cfg["dropout"],
        cosine_scale=cfg["cosine_scale"], angular_margin=cfg["angular_margin"])
m.load_state_dict(ck["state_dict"]); m.eval()
xs = (X - ck["scaler_mean"]) / ck["scaler_std"]
with torch.no_grad():
    Z = m.encode(torch.tensor(xs[:, None, :], dtype=torch.float32)).numpy().astype(np.float64)
Sfp = Z @ np.asarray(ck["templates"], np.float64).T
tau_q = int(open(os.path.join(fm.HEX, "tau.hex")).read().split()[0], 16)
Xq = np.rint(X.astype(np.float64) * 65536).astype(np.int64)
print(f"725 PSD, FP32 |s_best-tau| < 0.01 : {int((np.abs(Sfp.max(1) - tau_q/65536) < 0.01).sum())}")
out = {}
for name, kw in [("RTL Q16.16", dict(rtl=True)), ("A27(Q6.20)/W18", dict(ab=27, fa=20, wb=18)),
                 ("A16(Q4.11)/W16", dict(ab=16, fa=11, wb=16)), ("A16(Q5.10)/W16", dict(ab=16, fa=10, wb=16)),
                 ("A12(Q5.6)/W12", dict(ab=12, fa=6, wb=12))]:
    r, Sq, _ = fm.evaluate(fm.Model(**kw), Xq, Y, Sfp, tau_q)
    sb_err = np.abs(Sq.max(1) - Sfp.max(1)).max()
    r["max_sbest_err"] = float(sb_err); r["safety_ratio(min margin FP32 / max sbest err)"] = float(np.abs(Sfp.max(1) - tau_q/65536).min() / sb_err)
    out[name] = r; print(f"{name:16s}", {k: (round(v, 6) if isinstance(v, float) else v) for k, v in r.items()})
json.dump(out, open(os.path.join(fm.HERE, "bitwidth_all725.json"), "w"), indent=1)
