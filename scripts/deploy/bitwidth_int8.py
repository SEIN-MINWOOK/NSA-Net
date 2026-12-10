"""bitwidth_int8.py — INT8 비교 (2026-11-18). fxp_model 위에 표준 INT8 weight 양자화를 추가해 판정 일치 확인.
weight 방식
  pt2 : tensor별 2의 거듭제곱 눈금 (fxp_model.requant_w, 기존 sweep 과 동일)
  pc  : 출력 채널별 실수 눈금 s_c = max|w_c|/(2^(b-1)-1) (일반적인 INT8 weight 양자화).
        정수 회로에서는 채널별 rescale 이 필요 -> 여기서는 2^-24 격자에 올려 모사 (모사 오차 <1e-7)
activation : fxp_model 과 동일 (전 층 공통 Qm.n, 포화). 정규화·cosine 내부는 Q16.16 유지.
사용: python bitwidth_int8.py [test|all]   (test = 145 test PSD, all = 725 PSD 전체)"""
import os, sys, json, time
import numpy as np
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import fxp_model as fm

FG = 24
def quant_pc(wq16, oc, wb):
    w = wq16.astype(np.float64).reshape(oc, -1) / 65536.0
    s = np.abs(w).max(1, keepdims=True) / (2 ** (wb - 1) - 1)
    q = np.clip(np.rint(w / s), -(2 ** (wb - 1) - 1), 2 ** (wb - 1) - 1) * s
    return np.rint(q * 2.0 ** FG).astype(np.int64).reshape(-1), FG

OC = {"C1_W": 16, "C2_W": 32, "C3_W": 64, "FC_W": 64}
def make(ab, fa, wb, mode):
    m = fm.Model(ab=ab, fa=fa, wb=wb)
    if mode == "pc":
        for n in OC: m.W[n] = quant_pc(m.P[n], OC[n], wb)
    return m

CFGS = [("A18(Q5.12)/W18 tensor  [현재 설계]", 18, 12, 18, "pt2"),
        ("A18(Q5.12)/W16 tensor", 18, 12, 16, "pt2"),
        ("A18(Q5.12)/W8 tensor", 18, 12, 8, "pt2"),
        ("A18(Q5.12)/W8 channel", 18, 12, 8, "pc"),
        ("A16(Q4.11)/W8 channel", 16, 11, 8, "pc"),
        ("A8(Q4.3)/W8 channel", 8, 3, 8, "pc"),
        ("A8(Q4.3)/W8 tensor", 8, 3, 8, "pt2")]

def load_all():
    import importlib.util, torch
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
    with torch.no_grad():
        Z = m.encode(torch.tensor(((X - ck["scaler_mean"]) / ck["scaler_std"])[:, None, :], dtype=torch.float32)).numpy().astype(np.float64)
    Sfp = Z @ np.asarray(ck["templates"], np.float64).T
    tau_q = int(open(os.path.join(fm.HEX, "tau.hex")).read().split()[0], 16)
    return np.rint(X.astype(np.float64) * 65536).astype(np.int64), np.asarray(Y, int), Sfp, tau_q

if __name__ == "__main__":
    which = sys.argv[1] if len(sys.argv) > 1 else "test"
    X, y, Sfp, tau_q = fm.load_tests() if which == "test" else load_all()
    tau = tau_q / 65536.0
    margin = float(np.abs(Sfp.max(1) - tau).min())
    print(f"[{which}] {len(X)} PSD, FP32 최소 판정 여유 |s_best - s_ref| = {margin:.5f}", flush=True)
    out = {}
    for name, ab, fa, wb, mode in CFGS:
        t0 = time.time()
        r, Sq, _ = fm.evaluate(make(ab, fa, wb, mode), X, y, Sfp, tau_q)
        sb = float(np.abs(Sq.max(1) - Sfp.max(1)).max())
        r["max_sbest_err"] = sb; r["safety_ratio"] = margin / sb
        out[name] = r
        print(f"{name:36s} 불일치 {r['dec_mismatch']:3d}/{r['decisions']}  TAR {r['genuine_accept']}  FA {r['false_accept']}"
              f"  max|Δs| {r['max_score_err']:.2e}  max|Δs_best| {sb:.2e}  안전비 {margin/sb:6.2f}  ({time.time()-t0:.0f}s)", flush=True)
    json.dump(out, open(os.path.join(fm.HERE, f"bitwidth_int8_{which}.json"), "w"), indent=1, ensure_ascii=False)
