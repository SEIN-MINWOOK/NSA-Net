"""fxp_model.py — NS-PUF 인코더+판정 bit-accurate 고정소수점 참조 모델 (RTL golden)

- 배포 설정 = Model(ab=18, fa=12, wb=18) : rtl/nspuf_engine.v 와 비트 단위로 같은 정수 산술
  (반올림·절삭·포화·rsqrt Newton-Raphson 포함). export_engine.py / export_golden_full.py 의 golden.
- encoder MAC 경로(scaler 출력 ~ linear 출력)의 activation/weight 비트폭은 인자로 바꿀 수 있다 (비트폭 비교용).
  정규화 내부(GN 통계·rsqrt·LN·L2·cosine)는 Q16.16 고정.
  activation : ab 비트, 소수부 fa (포화)
  weight     : wb 비트, 소수부 = tensor별 최대 (|w|max 가 들어가는 범위에서)
사용: python fxp_model.py            (배포 설정 + 비트폭 sweep, 145 test PSD × 29 claim)
"""
import os, sys, json
import numpy as np

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(os.path.dirname(HERE))          # package root
DATA = os.path.join(ROOT, "data")
HEX = os.path.join(DATA, "hex_deploy")
RUNS = os.path.join(DATA, "runs")                       # 15 training runs (fold_XX/seed_YYY)
RAW = os.path.join(DATA, "raw_psd")                     # measured PSD workbooks C01..C29
TRAIN_PY = os.path.join(ROOT, "training", "train_29class.py")
F = 16
RND = 1 << (F - 1)

# ------------------------------------------------------------------ 정수 헬퍼
def rs(a, n):
    """round-half-up arithmetic right shift (Verilog (a + 2^(n-1)) >>> n)"""
    if n > 0:  return (a + (np.int64(1) << (n - 1))) >> n
    if n == 0: return a
    return a << (-n)

def tdiv(a, b):
    """Verilog signed '/' : truncate toward zero"""
    a = np.asarray(a, np.int64)
    return np.where(a >= 0, a // b, -((-a) // b))

def wrap32(a):
    a = np.asarray(a, np.int64) & 0xFFFFFFFF
    return np.where(a >= 2**31, a - 2**32, a)

def sat(a, bits):
    lo, hi = -(1 << (bits - 1)), (1 << (bits - 1)) - 1
    return np.clip(a, lo, hi)

# ------------------------------------------------------------------ rsqrt
def rsqrt_v2(v, iters=8):
    """rsqrt.v v2 (정규화 m·4^k + Q2.30 NR). v: Q16.16 int"""
    v = int(v)
    if v <= 0: return 0x7FFFFFFF
    p = max(i for i in range(31) if (v >> i) & 1) if v > 0 else 0
    e = p - F; s = e - 1 if (e & 1) else e
    FR = 30; R = 1 << (FR - 1); C15 = 3 << (FR - 1)
    m = v << (FR - F - s)
    y = 912680550 if m < (2 << FR) else 644245094
    for _ in range(iters):
        ysq = (y * y + R) >> FR
        t = (m * ysq + R) >> FR
        term = C15 - (t >> 1)
        y = (y * term + R) >> FR
    sh = (FR - F) + (s >> 1)
    yo = (y + (1 << (sh - 1))) >> sh
    return min(yo, 0x7FFFFFFF)

def rsqrt_gn(vin, iters=10):
    """groupnorm_mp.v 내장 NR (Q16.16, 홀수지수 1/√2 보정)"""
    vin = int(vin)
    p = max((b for b in range(64) if (vin >> b) & 1), default=0)
    e = p - F; half = e >> 1; y0 = F - half
    y0 = min(max(y0, 0), 31)
    y = 1 << y0
    if e & 1: y = (y * 46341 + RND) >> F
    C15 = (1 << F) + (1 << (F - 1))
    for _ in range(iters):
        ysq = (y * y + RND) >> F
        vy2 = (vin * ysq + RND) >> F
        term = C15 - (vy2 >> 1)
        y = (y * term + RND) >> F
    return y

# ------------------------------------------------------------------ 파라미터
def load_params():
    P = np.array([int(l, 16) for l in open(os.path.join(HEX, "params.hex")).read().split()], np.int64)
    P = np.where(P >= 2**31, P - 2**32, P)
    out = {}
    for line in open(os.path.join(HEX, "params_map.txt")):
        i, n, c, o = line.split(); out[n] = P[int(o):int(o) + int(c)]
    return out          # 모두 Q16.16 int

def requant_w(wq16, wb):
    """Q16.16 weight → wb 비트, tensor별 최대 소수부. 반환 (int, frac)"""
    w = wq16.astype(np.float64) / 65536.0
    mx = np.abs(w).max()
    ib = int(np.floor(np.log2(mx))) + 1 if mx > 0 else 0      # 정수부 비트(부호 제외)
    fw = wb - 1 - ib
    q = sat(np.rint(w * 2.0**fw).astype(np.int64), wb)
    return q, fw

# ------------------------------------------------------------------ 레이어
def conv1d(x, w, b, ic, oc, k, pad, fa, fw):
    """x[ic,L](fa) · w(fw) + b → (fa). acc 소수부 fa+fw"""
    L = x.shape[1]
    xp = np.zeros((ic, L + 2 * pad), np.int64); xp[:, pad:pad + L] = x
    W = w.reshape(oc, ic, k)
    acc = np.repeat((b.astype(np.int64) << fw)[:, None], L, axis=1)
    for c in range(ic):
        for kk in range(k):
            acc += np.outer(W[:, c, kk], xp[c, kk:kk + L])
    return rs(acc, fw)

def groupnorm16(x16, g16, b16, G, rsq="gn"):
    """groupnorm_mp.v 산술 (Q16.16). rsq='gn': 구 내장 NR(현 RTL) / 'v2': rsqrt.v v2 (재설계 엔진)"""
    C, L = x16.shape; CG = C // G; N = CG * L
    y = np.empty_like(x16)
    for g in range(G):
        xs = x16[g * CG:(g + 1) * CG]
        s = int(xs.sum()); sq = int(rs(xs * xs, F).sum())
        mean = int(tdiv(s, N)); exsq = int(tdiv(sq, N))
        msq = (mean * mean + RND) >> F
        var = max(exsq - msq, 0); vin = var + 1
        inv = rsqrt_gn(vin) if rsq == "gn" else rsqrt_v2(vin, 8)
        a = rs((xs - mean) * inv, F)
        a = rs(a * g16[g * CG:(g + 1) * CG, None], F)
        y[g * CG:(g + 1) * CG] = wrap32(a + b16[g * CG:(g + 1) * CG, None])
    return y

def maxpool2(x):
    C, L = x.shape; LO = (L - 2) // 2 + 1
    return np.maximum(x[:, 0:2 * LO:2], x[:, 1:2 * LO:2])

def adapool(x, OUT):
    C, L = x.shape; y = np.empty((C, OUT), np.int64)
    for i in range(OUT):
        s = (i * L) // OUT; e = ((i + 1) * L + OUT - 1) // OUT
        y[:, i] = tdiv(x[:, s:e].sum(1), e - s)
    return y

def layernorm16(x, g, b):
    D = len(x); acc = int(x.sum()); mean = int(tdiv(acc, D))
    d = x - mean; vacc = int((d * d).sum())
    v = ((vacc // D + RND) >> F) + 1
    inv = rsqrt_v2(int(wrap32(v)))
    tmp = rs(d * inv, F)
    return wrap32(rs((b << F) + tmp * g, F))

def l2norm16(x):
    ssq = (int((x * x).sum()) + RND) >> F
    inv = rsqrt_v2(int(wrap32(ssq)) + 1)
    return wrap32(rs(x * inv, F))

# ------------------------------------------------------------------ 전체
class Model:
    def __init__(self, ab=32, fa=16, wb=32, rtl=False):
        self.ab, self.fa, self.wb, self.rtl = ab, fa, wb, rtl
        P = load_params(); self.P = P; self.W = {}
        for n in ["C1_W", "C2_W", "C3_W", "FC_W"]:
            self.W[n] = (P[n], F) if rtl else requant_w(P[n], wb)

    def act(self, a16_or_fa):  # 포화 (RTL 은 32b wrap; 실데이터선 overflow 없음)
        return wrap32(a16_or_fa) if self.rtl else sat(a16_or_fa, self.ab)

    def to16(self, a): return rs(a, self.fa - F)      # fa>16 이면 반올림 우시프트, fa<16 이면 좌시프트(정확)
    def from16(self, a): return self.act(rs(a, F - self.fa))

    def bias(self, n):  # bias: Q16.16 → fa
        b = self.P[n]; return b if self.fa == F else rs(b, F - self.fa)

    def forward(self, x16, trace=None):
        P, fa = self.P, self.fa
        # scaler (Q16.16 입력/상수) → fa
        y = self.act(rs((x16 - P["SC_MEAN"]) * P["SC_INV"], 2 * F - fa))[None, :]
        cfgs = [("C1", 1, 16, 7, 3, "G1"), ("C2", 16, 32, 5, 2, "G2"), ("C3", 32, 64, 5, 2, "G3")]
        for li, (cn, ic, oc, k, pad, gn) in enumerate(cfgs):
            w, fw = self.W[cn + "_W"]
            y = self.act(conv1d(y, w, self.bias(cn + "_B"), ic, oc, k, pad, fa, fw))
            if trace is not None: trace[cn] = max(trace.get(cn, 0), np.abs(y).max() / 2.0**fa)
            y = self.from16(groupnorm16(self.to16(y), P[gn + "_G"].astype(np.int64), P[gn + "_B"].astype(np.int64), 8,
                                        "gn" if self.rtl else "v2"))
            if trace is not None: trace[gn] = max(trace.get(gn, 0), np.abs(y).max() / 2.0**fa)
            y = np.maximum(y, 0)
            if trace is not None and "dump" in trace: trace["dump"][f"L{li}"] = y.copy()
            if li < 2: y = maxpool2(y)
            if trace is not None and "dump" in trace: trace["dump"][f"P{li}"] = y.copy()
        y = adapool(y, 32).reshape(-1)
        w, fw = self.W["FC_W"]
        acc = (self.bias("FC_B").astype(np.int64) << fw) + w.reshape(64, 2048) @ y
        y = self.act(rs(acc, fw))
        if trace is not None: trace["FC"] = max(trace.get("FC", 0), np.abs(y).max() / 2.0**fa)
        z = l2norm16(layernorm16(self.to16(y), P["LN_G"].astype(np.int64), P["LN_B"].astype(np.int64)))
        T = P["T"].reshape(29, 64)
        s = rs(T @ z, F)                       # Q16.16 scores
        return z, s

# ------------------------------------------------------------------ 평가
def load_tests():
    X = np.array([int(l, 16) for l in open(os.path.join(HEX, "test_x.hex")).read().split()], np.int64)
    X = np.where(X >= 2**31, X - 2**32, X).reshape(-1, 2363)
    sel = json.load(open(os.path.join(HERE, "deploy_run.json")))["selected"]
    run = os.path.join(RUNS, f"fold_{sel['fold']:02d}", f"seed_{sel['seed']:03d}")
    e = np.load(os.path.join(run, "embeddings.npz"))
    tau = int(open(os.path.join(HEX, "tau.hex")).read().split()[0], 16)
    return X, e["test_labels"].astype(int), e["test_scores"].astype(np.float64), tau

def decisions(S, tau):
    """S[n,29] → accept[n, claim] (rank + τ)"""
    top = S.argmax(1); n, K = S.shape
    A = np.zeros((n, K), bool)
    A[np.arange(n), top] = S[np.arange(n), top] >= tau
    return A

def evaluate(model, X, y, Sfp, tau_q, n=None):
    n = n or len(X); Sq = np.zeros((n, 29)); tr = {}
    for i in range(n):
        _, s = model.forward(X[i], trace=tr); Sq[i] = s / 65536.0
    tau = tau_q / 65536.0
    Afp, Aq = decisions(Sfp[:n], tau), decisions(Sq, tau)
    gen = Aq[np.arange(n), y[:n]]
    return dict(n=n, decisions=int(Afp.size), dec_mismatch=int((Afp != Aq).sum()),
                argmax_mismatch=int((Sfp[:n].argmax(1) != Sq.argmax(1)).sum()),
                genuine_accept=f"{int(gen.sum())}/{n}",
                false_accept=int(Aq.sum() - gen.sum()),
                max_score_err=float(np.abs(Sq - Sfp[:n]).max()),
                min_best_minus_tau=float(np.abs(Sq.max(1) - tau).min()),
                min_top1_top2=float(np.min(np.diff(np.sort(Sq, 1)[:, -2:], axis=1)))), Sq, tr

if __name__ == "__main__":
    X, y, Sfp, tau_q = load_tests()
    # --- 1) 배포 설정 (RTL golden): A18 Q5.12 / W18 ---
    r, Sq, tr = evaluate(Model(ab=18, fa=12, wb=18), X, y, Sfp, tau_q)
    print("activation |max| (real):", {k: round(v, 2) for k, v in tr.items()})
    print("A18(Q5.12)/W18 (deployed):", r)
    # --- 2) 비트폭 sweep ---
    configs = [("A32/W32 Q16.16 generic", 32, 16, 32), ("A27(Q6.20)/W18 (DSP 27x18)", 27, 20, 18),
               ("A16(Q6.9)/W16", 16, 9, 16), ("A16(Q5.10)/W16", 16, 10, 16), ("A16(Q4.11)/W16", 16, 11, 16),
               ("A12(Q5.6)/W12", 12, 6, 12), ("A8(Q4.3)/W8", 8, 3, 8)]
    res = {}
    for name, ab, fa, wb in configs:
        r, _, _ = evaluate(Model(ab=ab, fa=fa, wb=wb), X, y, Sfp, tau_q)
        res[name] = r; print(f"{name:30s}", r)
    json.dump(res, open(os.path.join(HERE, "bitwidth_sweep.json"), "w"), indent=1)
