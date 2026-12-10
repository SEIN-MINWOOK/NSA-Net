// sdp_ram.v - simple dual-port RAM (1 write port, 1 synchronous read port, read latency 1)
// 주소를 사이클 n 에 주면 rdata 는 n+1 사이클에 유효 (READ_FIRST: 같은 사이클 쓰기 전 값).
//
// [2026-11-09] Artix-7 (XC7A75T) BRAM 절약용 타일 구조
//   Vivado 가 깊이를 2의 거듭제곱(37808 -> 64K, 17998 -> 32K)으로 올려 32Kx1 캐스케이드로
//   매핑해 BRAM 이 2배 가까이 들던 문제를 막기 위해, 메모리를 BRAM36 1개 크기 타일로 직접 나눈다.
//     - 타일 깊이: W<=18 -> 2048 (2Kx18), W<=36 -> 1024 (1Kx36)  => 타일당 RAMB36 정확히 1개
//     - 꽉 찬 타일은 BRAM, 남는 꼬리(D % 타일깊이)는 LUTRAM
//     - ALL_DIST=1 이면 전체를 LUTRAM (scaler 메모리용)
//   읽기는 각 타일 출력 레지스터(1사이클) + 등록된 타일선택으로 MUX => 지연 1사이클 동일, 값 동일.
//   mem[] 은 시뮬 전용 사본(테스트벤치 계층참조용), 합성에서는 translate_off 로 제외.
//
// [2026-11-10] 초기값 내장 (학습된 weight 를 비트스트림에 고정)
//   USE_INIT=1 이면 INIT_FILE 을 접두어로 $readmemh 초기화:
//     ALL_DIST : {INIT_FILE, ".hex"}
//     타일     : {INIT_FILE, "_tNN.hex"} (NN = 00,01,..) , 꼬리 {INIT_FILE, "_r.hex"}
//   쓰기 포트는 그대로 동작 (PC 에서 덮어쓰기 가능).
`timescale 1ns/1ps
module sdp_ram #(
    parameter integer W        = 18,
    parameter integer D        = 1024,
    parameter integer AW       = 10,
    parameter integer ALL_DIST = 0,
    parameter integer USE_INIT = 0,
    parameter         INIT_FILE = "none"
)(
    input  wire              clk,
    input  wire              we,
    input  wire [AW-1:0]     waddr,
    input  wire [W-1:0]      wdata,
    input  wire [AW-1:0]     raddr,
    output wire [W-1:0]      rdata
);
    localparam integer TB    = (W <= 18) ? 11 : 10;          // 타일 주소 비트
    localparam integer TD    = 1 << TB;                      // 타일 깊이
    localparam integer NFULL = D / TD;                       // BRAM 타일 수
    localparam integer REM   = D - NFULL * TD;               // 꼬리 깊이 (LUTRAM)
    localparam integer NT    = NFULL + ((REM > 0) ? 1 : 0);

    genvar gi;
    generate
    if (ALL_DIST != 0 || AW <= TB) begin : DS
        // ---- 전체 LUTRAM ----
        (* ram_style = "distributed" *) reg [W-1:0] m [0:D-1];
        reg [W-1:0] q;
        if (USE_INIT != 0) begin : I
            initial $readmemh({INIT_FILE, ".hex"}, m);
        end
        always @(posedge clk) begin
            if (we) m[waddr] <= wdata;
            q <= m[raddr];
        end
        assign rdata = q;
    end else begin : TL
        // ---- 타일: BRAM NFULL 개 + LUTRAM 꼬리 ----
        wire [W-1:0] tq [0:NT-1];
        reg  [AW-TB-1:0] sel_q;
        always @(posedge clk) sel_q <= raddr[AW-1:TB];
        assign rdata = tq[sel_q];

        for (gi = 0; gi < NFULL; gi = gi + 1) begin : B
            localparam [7:0] C1 = 48 + gi / 10;                             // 파일 번호 "00","01",...
            localparam [7:0] C0 = 48 + gi % 10;
            localparam [15:0] NN = {C1, C0};
            (* ram_style = "block" *) reg [W-1:0] m [0:TD-1];
            reg [W-1:0] q;
            if (USE_INIT != 0) begin : I
                initial $readmemh({INIT_FILE, "_t", NN, ".hex"}, m);
            end
            always @(posedge clk) begin
                if (we && (waddr[AW-1:TB] == gi)) m[waddr[TB-1:0]] <= wdata;
                q <= m[raddr[TB-1:0]];
            end
            assign tq[gi] = q;
        end
        if (REM > 0) begin : R
            (* ram_style = "distributed" *) reg [W-1:0] m [0:REM-1];
            reg [W-1:0] q;
            if (USE_INIT != 0) begin : I
                initial $readmemh({INIT_FILE, "_r.hex"}, m);
            end
            always @(posedge clk) begin
                if (we && (waddr[AW-1:TB] == NFULL)) m[waddr[TB-1:0]] <= wdata;
                q <= m[raddr[TB-1:0]];
            end
            assign tq[NFULL] = q;
        end
    end
    endgenerate

    // synthesis translate_off
    reg [W-1:0] mem [0:D-1];                                 // 시뮬 전용 사본 (TB 계층참조용)
    always @(posedge clk) if (we) mem[waddr] <= wdata;
    // synthesis translate_on
endmodule
