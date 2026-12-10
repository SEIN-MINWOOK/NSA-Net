"""배포 run 선택: validation 지표만 사용 (test는 선택 후 보고용으로만 계산).
사용: python select_run.py [runs_root]
"""
import sys, json, glob, os
import numpy as np

ROOT = sys.argv[1] if len(sys.argv) > 1 else os.path.join(os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__)))), "data", "runs")
Q = 2.0**-16          # Q16.16 LSB

def val_metrics(S, y):
    n = len(y); own = S[np.arange(n), y]
    oth = S.copy(); oth[np.arange(n), y] = -np.inf
    rival = oth.max(1)
    g_min, w_max = own.min(), S[~np.eye(S.shape[1], dtype=bool)[y]].max()
    tau = 0.5 * (g_min + w_max)
    # template(열)별 검증 여유: claim=k 일 때 genuine(k) 최솟값 − impostor(→k) 최댓값
    col = [S[y == k, k].min() - S[y != k, k].max() for k in range(S.shape[1]) if (y == k).any()]
    return dict(col_min=float(min(col)), col_neg=int(sum(c < 0 for c in col)),acc=float((S.argmax(1) == y).mean()),
                gap=float(g_min - w_max),               # τ 양쪽 여유의 2배
                rank_min=float((own - rival).min()),    # rank 조건 최소 여유
                rank_p05=float(np.percentile(own - rival, 5)),
                tau=float(tau), g_min=float(g_min), w_max=float(w_max))

def test_metrics(S, y, tau):
    n = len(y); own = S[np.arange(n), y]; top = S.argmax(1)
    gen = (own >= tau) & (top == y)
    wrong = 0; tot = 0
    for k in range(S.shape[1]):              # claim k != y
        m = y != k
        acc = (S[m, k] >= tau) & (top[m] == k)
        wrong += acc.sum(); tot += m.sum()
    oth = S.copy(); oth[np.arange(n), y] = -np.inf
    return dict(TAR=float(gen.mean()), FAR=float(wrong / tot), n_false_accept=int(wrong),
                min_abs_s_minus_tau=float(np.abs(S - tau).min()),
                min_top12=float(np.min(np.sort(S, 1)[:, -1] - np.sort(S, 1)[:, -2])))

rows = []
for d in sorted(glob.glob(os.path.join(ROOT, "fold_*", "seed_*"))):
    e = np.load(os.path.join(d, "embeddings.npz"))
    m = json.load(open(os.path.join(d, "run_summary.json")))["metrics"]
    v = val_metrics(e["validation_scores"], e["validation_labels"].astype(int))
    t = test_metrics(e["test_scores"], e["test_labels"].astype(int), v["tau"])
    rows.append(dict(run=f"f{m['fold']}s{m['seed']}", fold=m["fold"], seed=m["seed"],
                     best_epoch=m["best_epoch"], stop=m["stop_reason"],
                     val_score=m["best_val_T_score"], **{"val_" + k: x for k, x in v.items()},
                     **{"test_" + k: x for k, x in t.items()}))

# ---- 선택 규칙 (validation only) ----
# R1 자격: val template score == 1.0 (val 전부 정분류)
# R2 1순위: val_rank_min 최대  — query(행)별 [자기 template score − 가장 가까운 타 template score] 의 최솟값
#           (같은 query 안에서만 비교. rank 조건 여유 = 타 challenge 를 사칭한 claim 이 거부되는 여유)
# R3 2순위: val_col_min 최대   — template(열)별 [genuine 최솟값 − 그 template 을 사칭한 impostor 최댓값] 의 최솟값
#           (같은 template 안에서만 비교. τ 판정 여유)
# R4 3순위: val_gap(전역) 최대 — 단일 전역 τ_s 로 전부 분리되는지 (진단용)
# R5 4순위: early-stopping 종료 run 우선, 그다음 best_epoch 작은 것
elig = [r for r in rows if r["val_score"] >= 1.0 - 1e-12] or rows
key = lambda r: (r["val_rank_min"], r["val_col_min"], r["val_gap"], r["stop"] != "max_epochs", -r["best_epoch"])
sel = max(elig, key=key)

hdr = ["run","best_epoch","stop","val_score","val_acc","val_rank_min","val_col_min","val_col_neg","val_gap","val_tau",
       "test_TAR","test_FAR","test_n_false_accept","test_min_abs_s_minus_tau","test_min_top12"]
print(",".join(hdr))
for r in sorted(rows, key=key, reverse=True):
    print(",".join(f"{r[h]:.5f}" if isinstance(r[h], float) else str(r[h]) for h in hdr)
          + ("  <== SELECTED" if r is sel else ""))
tau_q = int(round(sel["val_tau"] / Q))
print(f"\nSELECTED {sel['run']}  tau={sel['val_tau']:.6f}  Q16.16=0x{tau_q & 0xffffffff:08X}"
      f"  val_gap={sel['val_gap']:.5f} (= {sel['val_gap']/Q:.0f} LSB)")
json.dump(dict(selected=sel, rule="R1 val_score==1 -> R2 max val_rank_min(per-query) -> R3 max val_col_min(per-template) -> R4 max global val_gap -> R5 early-stopped, smaller best_epoch",
               all_runs=rows), open(os.path.join(os.path.dirname(os.path.abspath(__file__)), "deploy_run.json"), "w"), indent=1)
