"""
29-class 최종 모델 재현 학습 (NSPUF_final_authentication_fig3_fig4_supp.ipynb cell4/cell6 그대로).
- 로더만 시트명 관대 처리(C27-29는 'Sheet1', 내용 동일): Data/Origin/비-Metadata 첫 시트.
- 나머지(표준화·augmentation·모델·ArcFace·학습루프·best선택·checkpoint 저장)는 노트북과 동일.
- CPU 결정론; Colab GPU run과 bit-identical은 아님(양자화 결론엔 무관).
출력: ckpt29/checkpoint.pt  (state_dict/scaler_mean/scaler_std/templates/class_ids/config/fold/seed/best_epoch)
"""
import copy, math, os, random, re, glob, time
from pathlib import Path
import numpy as np, pandas as pd, torch, torch.nn as nn, torch.nn.functional as F
from sklearn.model_selection import StratifiedKFold, StratifiedShuffleSplit
from sklearn.metrics import balanced_accuracy_score, f1_score
from torch.utils.data import DataLoader, TensorDataset

PSD_EPSILON = np.finfo(np.float64).tiny
ROOT = Path(__file__).resolve().parent.parent          # package root
DATA_DIR = os.environ.get("NSANET_DATA_DIR", str(ROOT / "data" / "raw_psd"))
OUT = Path(os.environ.get("NSANET_TRAIN_OUTPUT", str(ROOT / "training" / "ckpt29")))
FOLD, SEED = 1, 11

CONFIG = dict(
    expected_points=2363, min_frequency_hz=10.0, max_frequency_hz=26600.0,
    split_seed=2026, n_splits=5, validation_fraction=0.20,
    augmentation_seed=20260901, lambda_min=0.75, lambda_max=0.95,
    channels=(16, 32, 64), pool_positions=32, embedding_dim=64, group_count=8,
    batch_size=16, max_epochs=300, min_epochs=40, early_stopping_patience=35,
    early_stopping_min_delta=1e-4, learning_rate=1e-3, weight_decay=1e-4, dropout=0.20,
    scheduler_patience=10, scheduler_factor=0.5, minimum_learning_rate=1e-6,
    cosine_scale=16.0, angular_margin=0.20,
)

# ------------------------------------------------- data loader (관대 시트명)
def discover_workbooks(data_dir):
    paths = sorted([Path(p) for p in glob.glob(os.path.join(data_dir, "*.xlsx"))
                    if not os.path.basename(p).startswith("~$")], key=lambda p: p.name.casefold())
    by = {}
    for p in paths:
        m = re.match(r"^(C\d{2})_", p.name, re.I)
        if m: by[m.group(1).upper()] = p
    return dict(sorted(by.items()))

def load_measured_psd(data_dir, config):
    by = discover_workbooks(data_dir); class_ids = list(by)
    xr, yr = [], []; fref = None
    for ci, cid in enumerate(class_ids):
        p = by[cid]
        xl = pd.ExcelFile(p); sheets = xl.sheet_names
        sheet = "Data" if "Data" in sheets else "Origin" if "Origin" in sheets \
                else [s for s in sheets if s.lower() != "metadata"][0]
        frame = pd.read_excel(p, sheet_name=sheet)
        freq = pd.to_numeric(frame["Frequency_Hz"], errors="coerce").to_numpy(float)
        assert len(freq) == config["expected_points"] and np.isfinite(freq).all() and np.all(np.diff(freq) > 0), f"{p.name} freq"
        assert np.isclose(freq[0], config["min_frequency_hz"]) and np.isclose(freq[-1], config["max_frequency_hz"]), f"{p.name} range"
        if fref is None: fref = freq.copy()
        else: assert np.allclose(fref, freq), f"{p.name} grid differs"
        psd_cols = sorted([str(c) for c in frame.columns if str(c).startswith("PSD_")], key=lambda n: int(n.split("_")[1]))
        for col in psd_cols:
            v = pd.to_numeric(frame[col], errors="coerce").to_numpy(float)
            if not np.isfinite(v).all(): continue
            fin = v[np.isfinite(v)]
            if fin.size and (fin <= 0).any(): continue
            xr.append(np.log10(v + PSD_EPSILON).astype(np.float32)); yr.append(ci)
    counts = np.bincount(np.asarray(yr), minlength=len(class_ids))
    print(f"loaded {len(xr)} PSD, {len(class_ids)} challenges, per-class {counts.tolist()}")
    return np.vstack(xr), np.asarray(yr, np.int64), fref, class_ids

# ------------------------------------------------- split / augmentation (노트북 동일)
def create_splits(y, *, split_seed, n_splits, validation_fraction):
    outer = StratifiedKFold(n_splits=n_splits, shuffle=True, random_state=split_seed)
    recs = []
    for fold, (otr, te) in enumerate(outer.split(np.zeros(len(y)), y), start=1):
        inner = StratifiedShuffleSplit(n_splits=1, test_size=validation_fraction, random_state=split_seed + fold)
        trl, val = next(inner.split(np.zeros(len(otr)), y[otr]))
        recs.append({"fold": fold, "train_idx": np.sort(otr[trl]).astype(int),
                     "validation_idx": np.sort(otr[val]).astype(int), "test_idx": np.sort(te).astype(int)})
    return recs

def same_challenge_interpolation(x, y, train_idx, *, fold, seed, lambda_min, lambda_max):
    rng = np.random.default_rng(seed + fold)
    train_idx = np.sort(np.asarray(train_idx, int))
    pools = {c: train_idx[y[train_idx] == c] for c in np.unique(y[train_idx])}
    curves, labels = [], []
    for base in train_idx:
        c = int(y[base]); cand = pools[c][pools[c] != base]
        partner = int(rng.choice(cand)); lam = float(rng.uniform(lambda_min, lambda_max))
        curves.append((lam * x[base] + (1.0 - lam) * x[partner]).astype(np.float32)); labels.append(c)
    return np.vstack(curves), np.asarray(labels, np.int64)

# ------------------------------------------------- model (노트북 verbatim)
class PSDEncoderArcFace(nn.Module):
    def __init__(self, n_classes, *, channels=(16, 32, 64), pool_positions=32, embedding_dim=64,
                 group_count=8, dropout=0.2, cosine_scale=16.0, angular_margin=0.20):
        super().__init__(); c1, c2, c3 = channels
        self.block1 = nn.Sequential(nn.Conv1d(1, c1, 7, padding=3), nn.GroupNorm(min(group_count, c1), c1), nn.ReLU(), nn.MaxPool1d(2))
        self.block2 = nn.Sequential(nn.Conv1d(c1, c2, 5, padding=2), nn.GroupNorm(min(group_count, c2), c2), nn.ReLU(), nn.MaxPool1d(2))
        self.block3 = nn.Sequential(nn.Conv1d(c2, c3, 5, padding=2), nn.GroupNorm(min(group_count, c3), c3), nn.ReLU())
        self.pool = nn.AdaptiveAvgPool1d(pool_positions); self.dropout = nn.Dropout(dropout)
        self.embedding = nn.Linear(c3 * pool_positions, embedding_dim); self.embedding_norm = nn.LayerNorm(embedding_dim)
        self.class_weight = nn.Parameter(torch.empty(n_classes, embedding_dim)); nn.init.xavier_uniform_(self.class_weight)
        self.n_classes, self.cosine_scale, self.angular_margin = n_classes, cosine_scale, angular_margin
    def embed_from_block3(self, a):
        h = self.embedding(self.dropout(torch.flatten(self.pool(a), 1)))
        return F.normalize(self.embedding_norm(h), p=2, dim=1, eps=1e-12)
    def encode(self, x): return self.embed_from_block3(self.block3(self.block2(self.block1(x))))
    def cosine_logits(self, z): return F.linear(z, F.normalize(self.class_weight, p=2, dim=1, eps=1e-12)).clamp(-1 + 1e-7, 1 - 1e-7)
    def arcface_logits(self, cosine, labels):
        cosine = cosine.float(); sine = torch.sqrt(torch.clamp(1.0 - cosine.square(), min=1e-12)); m = self.angular_margin
        phi = cosine * math.cos(m) - sine * math.sin(m)
        phi = torch.where(cosine > math.cos(math.pi - m), phi, cosine - math.sin(math.pi - m) * m)
        one_hot = F.one_hot(labels, self.n_classes).to(cosine.dtype)
        return (one_hot * phi + (1.0 - one_hot) * cosine) * self.cosine_scale
    def forward(self, x, labels=None):
        z = self.encode(x); cosine = self.cosine_logits(z)
        return (cosine * self.cosine_scale if labels is None else self.arcface_logits(cosine, labels)), z

# ------------------------------------------------- template / eval helpers
def l2n(a):
    a = np.asarray(a, np.float64); return a / np.maximum(np.linalg.norm(a, axis=1, keepdims=True), 1e-12)
def mean_templates(emb, lab, nc):
    e = l2n(emb); return l2n(np.vstack([e[lab == c].mean(0) for c in range(nc)])).astype(np.float32)
def score_matrix(emb, T): return np.clip(l2n(emb) @ l2n(T).T, -1.0, 1.0)

@torch.no_grad()
def encode_eval(model, x, device, bs=256):
    model.eval(); zs = []
    for i in range(0, len(x), bs):
        xb = torch.from_numpy(x[i:i+bs, None, :]).float().to(device)
        zs.append(model.encode(xb).float().cpu().numpy())
    return np.vstack(zs)

def diagnostics(model, xs, tr, va, y, nc, device):
    tr_z = encode_eval(model, xs[tr], device); va_z = encode_eval(model, xs[va], device)
    T = mean_templates(tr_z, y[tr], nc); va_t = score_matrix(va_z, T)
    pred = va_t.argmax(1)
    bal = balanced_accuracy_score(y[va], pred)
    f1 = f1_score(y[va], pred, labels=np.arange(nc), average="macro", zero_division=0)
    rows = np.arange(len(va)); tgt = va_t[rows, y[va]]
    m = va_t.copy(); m[rows, y[va]] = -np.inf; riv = m.max(1)
    return 0.5 * bal + 0.5 * f1, float(np.mean(tgt - riv))

def set_seed(seed):
    os.environ["PYTHONHASHSEED"] = str(seed); random.seed(seed); np.random.seed(seed); torch.manual_seed(seed)
    torch.backends.cudnn.deterministic = True; torch.backends.cudnn.benchmark = False

# ------------------------------------------------- train (train_one_run 재현)
def main():
    if not discover_workbooks(DATA_DIR):
        raise FileNotFoundError("Private PSD workbooks are required. See data/README.md; "
                                "set NSANET_DATA_DIR or use data/raw_psd/.")
    OUT.mkdir(parents=True, exist_ok=True)
    device = torch.device("cpu"); cfg = CONFIG
    X, Y, freq, class_ids = load_measured_psd(DATA_DIR, cfg)
    nc = len(class_ids); assert nc == 29, f"expected 29 classes, got {nc}"
    splits = create_splits(Y, split_seed=cfg["split_seed"], n_splits=cfg["n_splits"], validation_fraction=cfg["validation_fraction"])
    split = [s for s in splits if s["fold"] == FOLD][0]
    tr, va, te = split["train_idx"], split["validation_idx"], split["test_idx"]

    mean = X[tr].mean(0, dtype=np.float64); std = X[tr].std(0, dtype=np.float64)
    std = np.where(std < 1e-8, 1.0, std); mean, std = mean.astype(np.float32), std.astype(np.float32)
    xs = ((X - mean) / std).astype(np.float32)

    aug_x, aug_y = same_challenge_interpolation(X, Y, tr, fold=FOLD, seed=cfg["augmentation_seed"],
                                                lambda_min=cfg["lambda_min"], lambda_max=cfg["lambda_max"])
    train_x = np.vstack([xs[tr], ((aug_x - mean) / std)]).astype(np.float32)
    train_y = np.concatenate([Y[tr], aug_y]).astype(np.int64)

    set_seed(SEED)
    model = PSDEncoderArcFace(nc, channels=tuple(cfg["channels"]), pool_positions=cfg["pool_positions"],
                              embedding_dim=cfg["embedding_dim"], group_count=cfg["group_count"], dropout=cfg["dropout"],
                              cosine_scale=cfg["cosine_scale"], angular_margin=cfg["angular_margin"]).to(device)
    counts = np.bincount(Y[tr], minlength=nc).astype(np.float64)
    class_w = (len(tr) / (nc * counts)).astype(np.float32)
    criterion = nn.CrossEntropyLoss(weight=torch.tensor(class_w, device=device))
    optimizer = torch.optim.AdamW(model.parameters(), lr=cfg["learning_rate"], weight_decay=cfg["weight_decay"])
    scheduler = torch.optim.lr_scheduler.ReduceLROnPlateau(optimizer, mode="max", factor=cfg["scheduler_factor"],
                                                           patience=cfg["scheduler_patience"], min_lr=cfg["minimum_learning_rate"])
    loader = DataLoader(TensorDataset(torch.from_numpy(train_x[:, None, :]), torch.from_numpy(train_y)),
                        batch_size=cfg["batch_size"], shuffle=True,
                        generator=torch.Generator().manual_seed(SEED), num_workers=0)

    best = {"score": -np.inf, "margin": -np.inf, "epoch": 0, "state": None}
    wait, stop = 0, "max_epochs"; t0 = time.perf_counter()
    for epoch in range(1, cfg["max_epochs"] + 1):
        model.train(); total, count = 0.0, 0
        for xb, yb in loader:
            optimizer.zero_grad(set_to_none=True)
            logits, _ = model(xb, yb); loss = criterion(logits, yb)
            loss.backward(); optimizer.step()
            total += float(loss.item()) * len(yb); count += len(yb)
        score, margin = diagnostics(model, xs, tr, va, Y, nc, device)
        scheduler.step(score)
        if epoch == 1 or epoch % 10 == 0:
            print(f"  epoch {epoch:03d} loss={total/max(count,1):.4f} valT={score:.4f} margin={margin:.3f} lr={optimizer.param_groups[0]['lr']:.1e}", flush=True)
        tol = cfg["early_stopping_min_delta"]
        if score > best["score"] + tol or (abs(score - best["score"]) <= tol and margin > best["margin"] + 1e-6):
            best = {"score": float(score), "margin": float(margin), "epoch": epoch, "state": copy.deepcopy(model.state_dict())}
            wait = 0
        else:
            wait += 1
        if epoch >= cfg["min_epochs"] and wait >= cfg["early_stopping_patience"]:
            stop = "early_stopping"; break

    model.load_state_dict(best["state"])
    tr_z = encode_eval(model, xs[tr], device); T = mean_templates(tr_z, Y[tr], nc)
    # test 정확도(참고)
    te_z = encode_eval(model, xs[te], device); te_s = score_matrix(te_z, T)
    te_acc = float((te_s.argmax(1) == Y[te]).mean())
    torch.save({"state_dict": best["state"], "scaler_mean": mean, "scaler_std": std, "templates": T,
                "class_ids": class_ids, "config": cfg, "fold": FOLD, "seed": SEED, "best_epoch": best["epoch"]},
               OUT / "checkpoint.pt")
    print(f"DONE fold{FOLD} seed{SEED}: best_epoch={best['epoch']} ({stop}) valT={best['score']:.4f} "
          f"test_nearest_acc={te_acc:.4f} elapsed={(time.perf_counter()-t0)/60:.1f}min -> {OUT/'checkpoint.pt'}", flush=True)

if __name__ == "__main__":
    main()
