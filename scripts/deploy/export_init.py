"""export_init.py - 학습된 파라미터를 FPGA 메모리 초기값(비트스트림 내장)용 hex 로 변환.

입력 : hex_engine/params.hex, hex_engine/params_map.txt, hex_deploy/tau.hex
출력 : hex_init/
  scm.hex, sci.hex                 scaler mean / 1/std          (2363 x 32b)
  w{j}_t{NN}.hex, w{j}_r.hex       weight bank j (oc%8==j) 의 BRAM 타일 NN(2048) / 꼬리(LUTRAM)
  biasm.hex (176x18b)  gam.hex, bet.hex (112x32b)  fwr.hex (4x5b)
  ln_g.hex, ln_b.hex (64x32b)  tmpl.hex (1856x32b)  tau.txt
배치 규칙은 nspuf_engine.v 의 p_* 적재 경로와 동일 (bank = oc%8, addr = WB + (oc/8)*ICK + r).
"""
import os

HERE = os.path.dirname(os.path.abspath(__file__))
FPGA = os.path.join(os.path.dirname(os.path.dirname(HERE)), "data")   # package data/
OUT = os.path.join(FPGA, "hex_init"); os.makedirs(OUT, exist_ok=True)

vals = [int(l, 16) for l in open(os.path.join(FPGA, "hex_engine", "params.hex")) if l.strip()]
grp = {}
for l in open(os.path.join(FPGA, "hex_engine", "params_map.txt")):
    if l.strip():
        sel, name, n, off = l.split(); grp[int(sel)] = vals[int(off):int(off) + int(n)]

def wr(name, arr, bits):
    nd = (bits + 3) // 4; m = (1 << bits) - 1
    open(os.path.join(OUT, name), "w").write("".join(f"{v & m:0{nd}x}\n" for v in arr))

# scaler
wr("scm.hex", grp[0], 32); wr("sci.hex", grp[1], 32)

# weight banks
WBD, TD = 17998, 2048
bank = [[0] * WBD for _ in range(8)]
for sel, ick, wb in [(2, 7, 0), (6, 80, 14), (10, 160, 334), (14, 2048, 1614)]:
    for i, v in enumerate(grp[sel]):
        oc, r = divmod(i, ick)
        bank[oc % 8][wb + (oc // 8) * ick + r] = v
nfull = WBD // TD
for j in range(8):
    for t in range(nfull):
        wr(f"w{j}_t{t:02d}.hex", bank[j][t * TD:(t + 1) * TD], 18)
    wr(f"w{j}_r.hex", bank[j][nfull * TD:], 18)

# 소형 레지스터
biasm = [0] * 176
for sel, base in [(3, 0), (7, 16), (11, 48), (15, 112)]:
    for a, v in enumerate(grp[sel]): biasm[base + a] = v
gam, bet = [0] * 112, [0] * 112
for sg, sb, base in [(4, 5, 0), (8, 9, 16), (12, 13, 48)]:
    for a, v in enumerate(grp[sg]): gam[base + a] = v
    for a, v in enumerate(grp[sb]): bet[base + a] = v
wr("biasm.hex", biasm, 18); wr("gam.hex", gam, 32); wr("bet.hex", bet, 32)
wr("fwr.hex", grp[19], 5)
wr("ln_g.hex", grp[16], 32); wr("ln_b.hex", grp[17], 32)
wr("tmpl.hex", grp[18], 32)

tau = int(open(os.path.join(FPGA, "hex_deploy", "tau.hex")).read().split()[0], 16)
open(os.path.join(OUT, "tau.txt"), "w").write(f"{tau:08x}\n")
print(f"hex_init: {len(os.listdir(OUT))} files, tau=0x{tau:08X}, weight bank tiles={nfull}+tail")
