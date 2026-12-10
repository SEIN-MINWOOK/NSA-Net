"""demo.py - NS-PUF 하드웨어 인증 데모 (FPGA Starter Kit III) PC 측 스크립트

PC 는 '측정 장비' 역할만 한다: FPGA 가 요청한 challenge 에 대해 측정 PSD(응답)를 보내고 결과를 기록.
인코딩·template 비교·판정은 전부 FPGA. 학습된 파라미터는 비트스트림에 내장되어 있음.

사용:
    pip install pyserial
    python board\\demo.py COM4            데모 모드 (보드 스위치 + MID 버튼으로 challenge 요청)
    python board\\demo.py COM4 --verify   전수 검증: test PSD 145 x challenge 29 = 4,205 판정 (약 10 분)
    python board\\demo.py COM4 --load     예전 비트스트림(파라미터 미내장)일 때 파라미터 먼저 UART 적재

데모 흐름:
    1) 보드: SW1(MSB)~SW5(LSB) 로 challenge 선택 -> MID 버튼 (= 검증자가 challenge 요청)
    2) PC : "[요청] challenge Cxx" 표시 -> Enter = 그 조건에서 측정한 정상 응답 / 번호 = 그 PSD 를 응답으로 전송
    3) FPGA: 응답 수신 즉시 자동 판정 -> LCD ACCEPT/REJECT, PC 에 점수·근거·소프트웨어 비교
"""
import os, sys, time, csv
import serial

HERE = os.path.dirname(os.path.abspath(__file__))
FPGA = os.path.join(os.path.dirname(os.path.dirname(HERE)), "data")   # package data/
BAUD = 460800
NX, NT = 2363, 29
LINE = "─" * 60


# ---------------------------------------------------------------- 데이터
def read_hex(path):
    return [int(l, 16) for l in open(path) if l.strip()]


def load_data():
    params = read_hex(os.path.join(FPGA, "hex_engine", "params.hex"))
    groups = []
    for l in open(os.path.join(FPGA, "hex_engine", "params_map.txt")):
        if l.strip():
            sel, name, n, off = l.split()
            groups.append((int(sel), name, int(n), int(off)))
    xs = read_hex(os.path.join(FPGA, "hex_deploy", "test_x.hex"))
    tau = read_hex(os.path.join(FPGA, "hex_deploy", "tau.hex"))[0]
    gfull = [list(map(int, l.split())) for l in open(os.path.join(FPGA, "hex_engine", "golden_full.txt")) if l.strip()]
    labels = [g[0] for g in gfull]
    scores = [g[1:] for g in gfull]            # 소프트웨어(비트 정확 모델) 29 개 점수, Q16.16
    return params, groups, xs, tau, labels, scores


def expected(scores, tau, k, c):
    """하드웨어와 같은 규칙: accept = s_c >= tau and argmax == c (동점이면 작은 번호)"""
    s = scores[k]; a = max(range(NT), key=lambda i: (s[i], -i))
    return {"accept": int(a == c and s[c] >= tau), "argmax": a, "s_claim": s[c], "s_best": s[a]}


# ---------------------------------------------------------------- UART
def words(ws):
    return b"".join((w & 0xFFFFFFFF).to_bytes(4, "big") for w in ws)


def ack(ser, what):
    b = ser.read(1)
    if b != b"K":
        raise RuntimeError(f"{what}: ack 없음 (받은 값 {b!r}) - 보드 Reset(SW23) 후 다시 실행")


def send_psd(ser, xs, k):
    ser.write(b"I" + k.to_bytes(2, "big")); ack(ser, "PSD id")
    ser.write(b"X" + NX.to_bytes(3, "big") + words(xs[k * NX:(k + 1) * NX]))


def read_until(ser, tag, timeout):
    """tag('Q' 또는 'Z') 가 올 때까지 읽음. 중간의 'K' 등은 건너뜀. timeout=None 이면 무한 대기."""
    ser.timeout = 0.5
    t0 = time.time()
    while True:
        b = ser.read(1)
        if b == tag:
            return True
        if timeout is not None and time.time() - t0 > timeout:
            return False


def read_z(ser):
    pk = ser.read(11)
    s32 = lambda b: int.from_bytes(b, "big", signed=True)
    return {"ch": pk[0], "argmax": pk[1], "accept": pk[2], "s_claim": s32(pk[3:7]), "s_best": s32(pk[7:11])}


def f(q):
    return q / 65536.0


# ---------------------------------------------------------------- 출력
def report(r, k, lab, tau, exp):
    c = r["ch"]
    cond = f"C{lab:02d} 에서 측정" + ("" if lab == c else f" → 요청 C{c:02d} 와 다른 조건")
    print(f"[응답] PSD#{k} 전송 ({cond})")
    v = "ACCEPT" if r["accept"] else "REJECT"
    print(f"[판정] {v}    s = {f(r['s_claim']):+.4f}  (tau {f(tau):.4f})   "
          f"가장 가까운 template: C{r['argmax']:02d} ({f(r['s_best']):.4f})")
    if not r["accept"]:
        why = []
        if r["s_claim"] < tau:
            why.append(f"유사도 < tau ({f(tau - r['s_claim']):.4f} 부족)" if r["argmax"] == c else "유사도 < tau")
        if r["argmax"] != c:
            why.append(f"요청한 C{c:02d} 가 1등 아님")
        print("       사유: " + ", ".join(why))
    same = all(r[x] == exp[x] for x in ("accept", "argmax", "s_claim", "s_best"))
    if same:
        print("[검증] 소프트웨어 모델과 일치 ✓")
    else:
        print(f"[검증] 불일치 ✗  기대 accept={exp['accept']} argmax=C{exp['argmax']:02d} "
              f"s={f(exp['s_claim']):+.4f}")


# ---------------------------------------------------------------- 모드
def psd_table(labels, scores, tau):
    """challenge 별 test PSD 번호 범위 + 주의할 조합"""
    print("test PSD 번호  (challenge 별, 학습에 쓰지 않은 outer-test 145 개)")
    cells = []
    for c in range(NT):
        idx = [k for k in range(len(labels)) if labels[k] == c]
        rng = f"#{idx[0]}" if len(idx) == 1 else f"#{idx[0]}~#{idx[-1]}"
        cells.append(f"C{c:02d}: {rng:<10s}")
    for i in range(0, NT, 5):
        print("  " + "  ".join(cells[i:i + 5]))
    frr = [k for k in range(len(labels)) if not expected(scores, tau, k, labels[k])["accept"]]
    fa = [(k, c) for k in range(len(labels)) for c in range(NT)
          if c != labels[k] and expected(scores, tau, k, c)["accept"]]
    print("  ※ 정상 응답인데 REJECT : " + ", ".join(f"#{k}(C{labels[k]:02d})" for k in frr))
    print("  ※ 다른 조건인데 ACCEPT : " + ", ".join(f"C{c:02d} 요청 + #{k}(C{labels[k]:02d})" for k, c in fa))


def demo(ser, xs, tau, labels, scores):
    print(f"NS-PUF 하드웨어 인증 데모  (FPGA: XC7A75T, 학습 파라미터 내장, tau = {f(tau):.4f})")
    print(LINE)
    psd_table(labels, scores, tau)
    print(LINE)
    print("보드에서 스위치로 challenge 를 고르고 MID 버튼을 누르세요.  (종료: Ctrl+C)")
    nxt = {}                                         # challenge 별 다음 정상 응답 PSD
    while True:
        read_until(ser, b"Q", None)
        c = ser.read(1)[0]
        time.sleep(0.3)                              # 버튼을 여러 번 눌렀으면 마지막 요청 사용
        while ser.in_waiting >= 2:
            if ser.read(1) == b"Q":
                c = ser.read(1)[0]
        print(LINE)
        print(f"[요청] FPGA 가 challenge C{c:02d} 을 요청했습니다.")
        if c >= NT:
            print(f"       (C{c:02d} 는 등록되지 않은 challenge - 어떤 응답이든 REJECT)")
        genu = [k for k in range(len(labels)) if labels[k] == c]
        while True:
            ans = input(f"응답 PSD 선택  [Enter = C{c:02d} 정상 응답 | 번호 = 해당 PSD 전송 | q = 종료] > ").strip()
            if ans == "q":
                return
            if ans == "":
                if not genu:
                    print("  이 challenge 의 test PSD 가 없습니다. 번호를 입력하세요."); continue
                i = nxt.get(c, 0); k = genu[i % len(genu)]; nxt[c] = i + 1
                break
            if ans.isdigit() and 0 <= int(ans) < len(labels):
                k = int(ans); break
            print(f"  0 ~ {len(labels) - 1} 사이 번호 또는 Enter")
        send_psd(ser, xs, k)
        ser.timeout = 5; ack(ser, "PSD")
        if not read_until(ser, b"Z", 5):
            print("  결과가 오지 않았습니다 (보드에서 요청이 취소됐을 수 있음). 다시 MID 버튼을 누르세요."); continue
        r = read_z(ser)
        report(r, k, labels[k], tau, expected(scores, tau, k, r["ch"]))
        print("다음: 보드에서 challenge 선택 후 MID 버튼")


def verify(ser, xs, tau, labels, scores):
    n = len(labels)
    print(f"전수 검증: test PSD {n} 개 x challenge {NT} 개 = {n * NT:,} 판정 (예상 약 10 분)")
    rows, nbad, tar, far = [], 0, 0, 0
    t0 = time.time()
    for k in range(n):
        send_psd(ser, xs, k); ser.timeout = 5; ack(ser, "PSD")
        ok, gen = 0, None
        for c in range(NT):
            ser.write(b"S" + bytes([c]))
            if not read_until(ser, b"Z", 5):
                raise RuntimeError(f"PSD#{k} C{c:02d}: 결과 없음")
            r = read_z(ser); e = expected(scores, tau, k, c)
            same = all(r[x] == e[x] for x in ("accept", "argmax", "s_claim", "s_best"))
            ok += same; nbad += (not same)
            if c == labels[k]:
                tar += r["accept"]; gen = r
            else:
                far += r["accept"]
            rows.append([k, labels[k], c, r["accept"], f(r["s_claim"]), r["argmax"], f(r["s_best"]),
                         e["accept"], f(e["s_claim"]), int(same)])
        g = "ACCEPT" if gen["accept"] else ("REJECT (tau 미달)" if gen["argmax"] == labels[k] else "REJECT (1등 아님)")
        print(f"  PSD#{k:3d} (C{labels[k]:02d})  {ok}/{NT} 일치   정상: {g}")
    out = os.path.join(HERE, "verify_result.csv")
    with open(out, "w", newline="", encoding="utf-8") as fh:
        w = csv.writer(fh)
        w.writerow(["psd", "label", "challenge", "fpga_accept", "fpga_s_claim", "fpga_argmax", "fpga_s_best",
                    "sw_accept", "sw_s_claim", "match"])
        w.writerows(rows)
    print("=" * 60)
    print(f"판정 {n * NT:,} 개 중 소프트웨어와 불일치 : {nbad}")
    print(f"정상 응답 수락 (TAR)  : {tar} / {n}  ({100 * tar / n:.2f} %)")
    print(f"사칭 응답 수락 (FAR)  : {far} / {n * (NT - 1):,}")
    print(f"소요 {time.time() - t0:.0f} s,  FPGA 결과 저장: {out}")


def main():
    if len(sys.argv) < 2 or sys.argv[1].startswith("-"):
        print(__doc__); return
    params, groups, xs, tau, labels, scores = load_data()
    ser = serial.Serial(sys.argv[1], BAUD, timeout=30)
    time.sleep(0.2); ser.reset_input_buffer()
    if "--load" in sys.argv:
        t0 = time.time()
        for sel, name, n, off in groups:
            ser.write(b"P" + bytes([sel]) + n.to_bytes(3, "big") + words(params[off:off + n])); ack(ser, name)
        ser.write(b"T" + words([tau])); ack(ser, "tau")
        ser.write(b"R"); ack(ser, "ready")
        print(f"파라미터 UART 적재 완료 ({time.time() - t0:.1f} s)")
    try:
        if "--verify" in sys.argv:
            verify(ser, xs, tau, labels, scores)
        else:
            demo(ser, xs, tau, labels, scores)
    except KeyboardInterrupt:
        print("\n종료")
    ser.close()


if __name__ == "__main__":
    main()
