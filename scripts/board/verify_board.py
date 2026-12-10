"""verify_board.py - 보드 전수 검증 (145 test PSD x 29 claim = 4,205 판정), 중단·전송오류에 강한 버전.
demo.py --verify 와 같은 프로토콜('X' PSD 적재 -> 'S' c 즉시 판정 -> 'Z' 결과)을 쓰되:
  - 판정마다 CSV 에 즉시 기록 (중단돼도 결과 보존), 재실행 시 끝난 PSD 는 건너뜀(resume)
  - PSD 적재 후 'K' 가 안 오면(UART 바이트 손실 -> 보드가 남은 바이트 대기) 0x00 을 채워 보내 수신을 끝내고 그 PSD 재전송
    (보드는 명령 대기 상태에서 정의되지 않은 바이트를 무시하므로 남는 0x00 은 무해)
  - SW 모델과 불일치가 나오면 그 PSD 를 1 회 재전송·재판정 (전송 오류 vs 실제 불일치 구분), 재시도 횟수 기록
사용: python board\\verify_board.py COM4          (결과: board\\verify_result.csv)
"""
import os, sys, csv, time
import serial
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from demo import load_data, expected, words, read_z, f, NX, NT, BAUD, HERE

OUT = os.path.join(HERE, "verify_result.csv")
HDR = ["psd", "label", "challenge", "fpga_accept", "fpga_s_claim", "fpga_argmax", "fpga_s_best",
       "sw_accept", "sw_s_claim", "match", "psd_retries"]


def wait_byte(ser, tag, timeout):
    t0 = time.time()
    while time.time() - t0 < timeout:
        b = ser.read(1)
        if b == tag:
            return True
    return False


def resync(ser):
    """보드가 PSD 바이트를 기다리며 멈춘 경우: 0x00 을 조금씩 보내 'K' 가 올 때까지."""
    ser.timeout = 0.05
    for _ in range(4 * NX // 64 + 4):
        ser.write(b"\x00" * 64)
        if wait_byte(ser, b"K", 0.05):
            time.sleep(0.05); ser.reset_input_buffer()
            return True
    return False


def load_psd(ser, xs, k, tries=5):
    for t in range(tries):
        ser.reset_input_buffer()
        ser.write(b"I" + k.to_bytes(2, "big"))
        if not wait_byte(ser, b"K", 2):
            resync(ser); continue
        ser.write(b"X" + NX.to_bytes(3, "big") + words(xs[k * NX:(k + 1) * NX]))
        if wait_byte(ser, b"K", 3):
            return t
        print(f"    PSD#{k}: ack 없음 -> 재동기화 후 재전송 ({t + 1}/{tries})")
        if not resync(ser):
            raise RuntimeError("재동기화 실패 - 보드 Reset 후 다시 실행 (끝난 PSD 는 건너뜀)")
    raise RuntimeError(f"PSD#{k}: {tries} 회 재전송 실패")


def judge(ser, c):
    ser.write(b"S" + bytes([c]))
    if not wait_byte(ser, b"Z", 5):
        return None
    return read_z(ser)


def main():
    port = sys.argv[1]
    _, _, xs, tau, labels, scores = load_data()
    n = len(labels)
    done = set()
    if os.path.exists(OUT):
        for r in csv.DictReader(open(OUT, encoding="utf-8")):
            done.add(int(r["psd"]))
        cnt = {}
        for r in csv.DictReader(open(OUT, encoding="utf-8")):
            cnt[int(r["psd"])] = cnt.get(int(r["psd"]), 0) + 1
        done = {k for k, v in cnt.items() if v == NT}
        if len(done) != len(cnt):     # 반쯤 끝난 PSD 행 제거
            rows = [r for r in csv.DictReader(open(OUT, encoding="utf-8")) if int(r["psd"]) in done]
            with open(OUT, "w", newline="", encoding="utf-8") as fh:
                w = csv.DictWriter(fh, HDR); w.writeheader(); w.writerows(rows)
    else:
        with open(OUT, "w", newline="", encoding="utf-8") as fh:
            csv.writer(fh).writerow(HDR)
    print(f"보드 전수 검증: {n} PSD x {NT} = {n * NT:,} 판정, 이미 완료 {len(done)} PSD")
    ser = serial.Serial(port, BAUD, timeout=0.5)
    time.sleep(0.2); ser.reset_input_buffer()
    t0 = time.time()
    for k in range(n):
        if k in done:
            continue
        for attempt in range(2):
            retries = load_psd(ser, xs, k) + attempt
            rows, nbad = [], 0
            for c in range(NT):
                r = judge(ser, c)
                if r is None:
                    raise RuntimeError(f"PSD#{k} C{c:02d}: 'Z' 결과 없음")
                e = expected(scores, tau, k, c)
                same = all(r[x] == e[x] for x in ("accept", "argmax", "s_claim", "s_best"))
                nbad += (not same)
                rows.append([k, labels[k], c, r["accept"], f(r["s_claim"]), r["argmax"], f(r["s_best"]),
                             e["accept"], f(e["s_claim"]), int(same), retries])
            if nbad == 0:
                break
            print(f"    PSD#{k}: 불일치 {nbad} 건 -> PSD 재전송 후 재판정")
        with open(OUT, "a", newline="", encoding="utf-8") as fh:
            csv.writer(fh).writerows(rows)
        print(f"  PSD#{k:3d} (C{labels[k]:02d})  {NT - nbad}/{NT} 일치" + (f"  [재전송 {retries}]" if retries else ""))
    ser.close()
    R = list(csv.DictReader(open(OUT, encoding="utf-8")))
    nb = sum(1 for r in R if r["match"] == "0")
    tar = sum(1 for r in R if r["label"] == r["challenge"] and r["fpga_accept"] == "1")
    far = sum(1 for r in R if r["label"] != r["challenge"] and r["fpga_accept"] == "1")
    print("=" * 60)
    print(f"판정 {len(R):,} 개 중 SW 모델과 불일치 : {nb}")
    print(f"TAR {tar}/{n},  FA {far}/{n * (NT - 1):,},  재전송 발생 PSD {sum(1 for r in R if r['psd_retries'] != '0') // NT}")
    print(f"소요 {time.time() - t0:.0f} s  ->  {OUT}")


if __name__ == "__main__":
    main()
