`timescale 1ns/1ps
//============================================================================
// rsqrt : fixed-point reciprocal square root  y ~= 1/sqrt(v)   [멀티사이클판 v2]
//   IO     : clk, rst(sync), start(1-cyc pulse), done(1-cyc pulse: y valid)
//            input v (signed Q16.16, v>0), output y (signed Q16.16).
//   구조   : 곱셈기 1개를 FSM이 재사용 (반복당 3곱 → 3사이클), 총 ~3*ITERS+2 사이클.
//
//   [v2, 2026-11-08] 버그 수정 + 정밀도 개선
//   - 이전판: y0 = 2^-floor(e/2) 씨앗에 홀수 지수 보정이 없어 v ∈ [0.75,1)·4^m
//     (예: 0.8, 3.5, 14, 60) 에서 term≤0 → 음의 근/0 으로 수렴 (l2norm ssq≈64 경계 위험).
//     또한 NR을 Q16.16에서 돌려 v>~500 에서 y² 정밀도 부족으로 오차 >1e-3.
//   - 현재판: 범위 정규화.  v = m · 4^k,  m ∈ [1,4)   (shift만, 정확)
//       NR은 m 에 대해 Q2.30 고정소수점에서 수행 (y_m ∈ (0.5,1])
//       씨앗: m<2 → 0.85,  m≥2 → 0.60   (초기 상대오차 ≤ 20% → 4회면 ~1e-9)
//       출력: y = y_m · 2^-k  → Q16.16 로 반올림 shift.
//     전 범위(2^-16 ~ 2^15)에서 Q16.16 LSB 수준 오차 (rsqrt_sweep_tb.v 참조).
//   - v ≤ 0 : y = 0x7FFFFFFF (포화) 반환. 호출부는 eps 가산을 전제.
//============================================================================
module rsqrt #(
    parameter integer W     = 32,
    parameter integer FRAC  = 16,
    parameter integer ITERS = 5
)(
    input  wire                clk,
    input  wire                rst,
    input  wire                start,
    input  wire signed [W-1:0] v,
    output reg  signed [W-1:0] y,
    output reg                 done
);
    localparam integer FR   = 30;                                       // 내부 소수부 (Q2.30)
    localparam signed [63:0] RND  = 64'sd1 <<< (FR-1);
    localparam signed [63:0] C1P5 = (64'sd3) <<< (FR-1);                 // 1.5
    localparam signed [63:0] SEED_LO = 64'sd912680550;                  // 0.85 * 2^30
    localparam signed [63:0] SEED_HI = 64'sd644245094;                  // 0.60 * 2^30

    localparam [2:0] S_IDLE=3'd0, S_A=3'd1, S_B=3'd2, S_C=3'd3, S_DONE=3'd4;
    reg [2:0] state;
    integer   iter;
    integer   i, p, e, s, sh;
    reg       neg;

    reg signed [63:0] yq, mq, ysq, term;

    // ---- 공유 곱셈기 1개 ----
    reg  signed [63:0] ma, mb;
    always @* begin
        case (state)
            S_A:     begin ma = yq; mb = yq;   end  // y^2
            S_B:     begin ma = mq; mb = ysq;  end  // m*y^2
            S_C:     begin ma = yq; mb = term; end  // y*term
            default: begin ma = 64'sd0; mb = 64'sd0; end
        endcase
    end
    wire signed [63:0] scaled = (ma*mb + RND) >>> FR;

    // 출력 변환용
    reg signed [63:0] yout;

    always @(posedge clk) begin
        if (rst) begin
            state <= S_IDLE; done <= 1'b0; y <= 0; iter <= 0; neg <= 1'b0;
        end else begin
            done <= 1'b0;
            case (state)
                S_IDLE: if (start) begin
                    // v = raw·2^-FRAC, raw ∈ [2^p, 2^(p+1))  →  e = p - FRAC
                    p = 0;
                    for (i = 0; i < W-1; i = i + 1) if (v[i]) p = i;
                    e = p - FRAC;
                    s = (e & 1) ? (e - 1) : e;           // 짝수 s, m = v·2^-s ∈ [1,4)
                    // m (Q2.30) = raw << (FR - FRAC - s)   ; FR-FRAC-s ≥ 0 (p ≤ W-2)
                    mq = $signed({{32{1'b0}}, v}) <<< (FR - FRAC - s);
                    yq = (mq < (64'sd2 <<< FR)) ? SEED_LO : SEED_HI;
                    neg <= (v <= 0);
                    iter <= 0; state <= S_A;
                end
                S_A: begin ysq <= scaled; state <= S_B; end                 // y^2
                S_B: begin term <= C1P5 - (scaled >>> 1); state <= S_C; end // 1.5 - 0.5*m*y^2
                S_C: begin yq <= scaled;                                    // y = y*term
                           if (iter == ITERS-1) state <= S_DONE;
                           else begin iter <= iter + 1; state <= S_A; end end
                S_DONE: begin
                    // y = y_m · 2^(-s/2) ; Q2.30 → Q16.16 : >> (FR-FRAC + s/2)
                    sh   = (FR - FRAC) + (s >>> 1);        // s/2 ∈ [-8,7] → sh ∈ [6,21]
                    yout = (yq + (64'sd1 <<< (sh-1))) >>> sh;
                    if (neg)                          y <= {1'b0, {(W-1){1'b1}}};
                    else if (yout > 64'sh7FFFFFFF)    y <= {1'b0, {(W-1){1'b1}}};
                    else                              y <= yout[W-1:0];
                    done <= 1'b1; state <= S_IDLE;
                end
                default: state <= S_IDLE;
            endcase
        end
    end
endmodule
