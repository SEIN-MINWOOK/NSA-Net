// cosauth_mp.v — NS-PUF 코사인 유사도 + 인증 결정  [메모리포트 버전]
// -----------------------------------------------------------------------------
// cosauth.v 와 연산 로직(Q16.16, FSM)은 100% 동일. 차이는 메모리 접근뿐:
//   원본은 테스트벤치가 dut.zmem[i]=... / dut.Tmem[i]=... 로 계층참조 로드
//   (시뮬 전용, 합성 불가).
//   이 버전은 top 모듈이 '포트'로 probe(z) 와 template(T) 를 쓴다.
//   출력은 스칼라(argmax, accept) 이므로 out_addr/out_data 는 없음.
//   -> 합성 가능 / 상위 통합 가능.
//
//   s[k]   = sum_i z[i]*T[k][i]   (Q16.16 fixed-point rescale)
//   argmax = k that maximizes s[k]
//   accept = (s[claim] >= tau) && (argmax == claim)
//
//   All signed, W=32, Q16.16 (FRAC=16), ACC=64-bit.
// -----------------------------------------------------------------------------
`timescale 1ns/1ps
module cosauth_mp #(
    parameter integer D    = 4,          // vector dimension
    parameter integer NT   = 3,          // number of templates
    parameter integer W    = 32,         // data width
    parameter integer FRAC = 16,         // fractional bits (Q16.16)
    parameter integer KW   = (NT <= 2) ? 1 : $clog2(NT), // index width
    parameter integer USE_INIT = 0,      // [2026-11-10] 1: template 를 INIT_DIR/tmpl.hex 로 초기화
    parameter         INIT_DIR = "none"
)(
    input  wire                 clk,
    input  wire                 rst,     // synchronous reset
    input  wire                 start,   // 1-cycle start pulse
    output reg                  done,    // high when result valid
    // probe unit vector z[D] 쓰기 포트 (top이 로드)
    input  wire                 in_we,
    input  wire [19:0]          in_addr,
    input  wire signed [W-1:0]  in_data,
    // template T[NT][D] 쓰기 포트 (top이 로드, 순서 k*D+i)
    input  wire                 t_we,
    input  wire [19:0]          t_addr,
    input  wire signed [W-1:0]  t_data,
    // 결정 입력
    input  wire [19:0]          claim,   // claimed template index
    input  wire signed [W-1:0]  tau,     // acceptance threshold (Q16.16)
    // 스칼라 출력
    output reg  [KW-1:0]        argmax,  // index of max similarity
    output reg                  accept,  // authentication decision
    // [ADD 2026-11-08] 판독용 score (Q16.16): 경계 마진 분석/PS 보고용
    output reg  signed [W-1:0]  s_claim, // s[claim]  (claim 범위 밖이면 0x80000000)
    output reg  signed [W-1:0]  s_best   // max_k s[k]
);

    // ---- internal memories (포트로만 접근 — 계층참조 금지) ----
    reg signed [W-1:0] zmem [0:D-1];        // probe unit vector z[D]
    reg signed [W-1:0] Tmem [0:NT*D-1];     // templates T[NT][D], row-major
    generate if (USE_INIT != 0) begin : INI
        initial $readmemh({INIT_DIR, "tmpl.hex"}, Tmem);
    end endgenerate
    reg signed [W-1:0] smem [0:NT-1];       // similarity scores s[NT]

    // --- 포트 쓰기 (동기) : top이 로드 ---
    always @(posedge clk) begin
        if (in_we) zmem[in_addr] <= in_data;
        if (t_we)  Tmem[t_addr]  <= t_data;
    end

    // ---- datapath registers ----
    reg signed [63:0]  acc;
    integer            ki;                  // template counter
    integer            ii;                  // dimension counter
    integer            jj;                  // argmax scan counter

    // ---- FSM ----
    localparam S_IDLE    = 2'd0,
               S_COMPUTE = 2'd1,
               S_ARGMAX  = 2'd2,
               S_DONE    = 2'd3;
    reg [1:0] state;

    reg signed [W-1:0] best;
    reg [KW-1:0]       amax;
    // [FIX] claim/tau 는 start 시점에 래치 (연산 중 입력 변경 영향 제거)
    reg [19:0]         claim_q;
    reg signed [W-1:0] tau_q;
    wire               claim_ok = (claim_q < NT);

    always @(posedge clk) begin
        if (rst) begin
            state  <= S_IDLE;
            done   <= 1'b0;
            accept <= 1'b0;
            argmax <= {KW{1'b0}};
            s_claim <= 0; s_best <= 0; claim_q <= 0; tau_q <= 0;
            acc    <= 64'sd0;
            ki     <= 0;
            ii     <= 0;
        end else begin
            case (state)
                //---------------------------------------------
                S_IDLE: begin
                    done <= 1'b0;
                    if (start) begin
                        claim_q <= claim;
                        tau_q   <= tau;
                        ki    <= 0;
                        ii    <= 0;
                        acc   <= 64'sd0;   // bias = 0 -> acc starts at 0
                        state <= S_COMPUTE;
                    end
                end

                //---------------------------------------------
                // one MAC per cycle:  acc += z[ii]*T[ki][ii]
                S_COMPUTE: begin
                    if (ii == D-1) begin
                        // finish row ki: rescale Q*.32 -> Q16.16 (round)
                        smem[ki] <= ($signed(acc + (zmem[ii] * Tmem[ki*D + ii]))
                                     + (64'sd1 <<< (FRAC-1))) >>> FRAC;
                        ii  <= 0;
                        acc <= 64'sd0;
                        if (ki == NT-1) begin
                            state <= S_ARGMAX;
                        end else begin
                            ki <= ki + 1;
                        end
                    end else begin
                        acc <= acc + (zmem[ii] * Tmem[ki*D + ii]);
                        ii  <= ii + 1;
                    end
                end

                //---------------------------------------------
                // argmax over smem[0..NT-1]
                S_ARGMAX: begin
                    // [FIX] 지역 변수(blocking)로 스캔 후 출력 reg 는 nonblocking 으로만 갱신
                    best = smem[0];
                    amax = {KW{1'b0}};
                    for (jj = 1; jj < NT; jj = jj + 1) begin
                        if (smem[jj] > best) begin       // 동점 → 작은 index (numpy argmax 와 동일)
                            best = smem[jj];
                            amax = jj[KW-1:0];
                        end
                    end
                    argmax  <= amax;
                    s_best  <= best;
                    // [FIX] claim 범위 검사: claim ≥ NT 이면 reject (이전: smem[claim]=X)
                    s_claim <= claim_ok ? smem[claim_q[KW-1:0]] : {1'b1, {(W-1){1'b0}}};
                    accept  <= claim_ok && (smem[claim_q[KW-1:0]] >= tau_q)
                                        && (amax == claim_q[KW-1:0]);
                    state   <= S_DONE;
                end

                //---------------------------------------------
                S_DONE: begin
                    done  <= 1'b1;
                    state <= S_IDLE;
                end

                default: state <= S_IDLE;
            endcase
        end
    end

endmodule
