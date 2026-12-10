// nspuf_engine.v — NS-PUF 인증 엔진 (합성 가능 RTL)
// =============================================================================
//  인코더 + 인증 판정 전부 PL. golden = scripts/deploy/fxp_model.Model(ab=18, fa=12, wb=18) (bit-exact)
//
//  수치형식
//    MAC 경로 activation : 18b Q5.12 (포화)       weight : 18b, layer별 소수부 fw (CFG)
//    누산                : 48b                     정규화(GN/LN/L2)·cosine 내부 : Q16.16 (32b)
//
//  구조
//    - feature map 핑퐁 BRAM 2개 (A/B, 37808×18b, 동기 read)
//    - MAC 엔진 1개 : P=8 레인 (출력채널 병렬, 같은 입력을 공유), weight 8 bank BRAM
//      conv1/conv2/conv3/Linear 를 같은 엔진으로 실행 (Linear = IC2048,K1,L1 conv)
//    - GroupNorm 통계(Σx, Σx²)는 conv write-back 중 누산 → 그룹별 mean(÷N 순차나눗셈)·rsqrt
//    - GN 적용 + ReLU + MaxPool 은 B→A 스트리밍 1패스 (4단 파이프라인)
//    - AdaptiveAvgPool(32) : A→B, 창 합 ÷ 창길이(순차나눗셈, 0방향 절삭)
//    - LayerNorm / L2 / cosine+argmax+판정 : 검증된 layernorm_mp / l2norm_mp / cosauth_mp 재사용
//
//  실행 순서
//    SCALER(scx→A) → [CONV(A→B, GN통계) → GNSTAT → GNAPPLY(B→A, ReLU, Pool)] ×3
//    → ADAPOOL(A→B) → FC(B→LN) → LN → L2 → COS → done
//
//  파라미터 적재 (busy=0 일 때만): p_sel 0~19 (export_engine.py params_map.txt 순서)
//    weight 그룹(2/6/10/14)은 p_addr 0 부터 순서대로 연속 기록해야 함 (bank 분배용 내부 카운터)
//    19 = CFG: addr 0..3 = fw(conv1, conv2, conv3, fc)
// =============================================================================
`timescale 1ns/1ps
module nspuf_engine #(
    // [2026-11-10] USE_INIT=1: 학습된 파라미터를 INIT_DIR 의 hex (deploy/export_init.py) 로 초기화 (비트스트림 내장)
    parameter integer USE_INIT = 0,
    parameter         INIT_DIR = "none"
) (
    input  wire               clk,
    input  wire               rst,
    input  wire               start,
    output reg                done,
    output wire               busy,
    // PSD 입력 (log10 PSD, Q16.16) → scaler 입력 메모리
    input  wire               in_we,
    input  wire [19:0]        in_addr,
    input  wire signed [31:0] in_data,
    // 판정 입력
    input  wire [19:0]        claim,
    input  wire signed [31:0] tau,
    // 결과
    output wire [4:0]         argmax,
    output wire               accept,
    output wire signed [31:0] s_claim,
    output wire signed [31:0] s_best,
    // 파라미터 적재
    input  wire               p_we,
    input  wire [4:0]         p_sel,
    input  wire [19:0]        p_addr,
    input  wire signed [31:0] p_data
);
    localparam integer NX = 2363, P = 8, FMD = 37808, WBD = 17998;

    // ------------------------------------------------------------ 헬퍼
    function signed [63:0] rsh;            // round-half-up arithmetic right shift
        input signed [63:0] a; input [5:0] n;
        begin rsh = (n == 0) ? a : ((a + (64'sd1 <<< (n - 1))) >>> n); end
    endfunction
    function signed [17:0] sat18;
        input signed [63:0] a;
        begin
            if (a > 64'sd131071)       sat18 = 18'sh1FFFF;
            else if (a < -64'sd131072) sat18 = 18'sh20000;
            else                       sat18 = a[17:0];
        end
    endfunction

    // ------------------------------------------------------------ 상태
    localparam [4:0] S_IDLE=0, S_SC=1, S_CV_IS=2, S_CV_FL=3, S_CV_WR=4,
                     S_GS_D1=5, S_GS_D1W=6, S_GS_D2=7, S_GS_D2W=8, S_GS_RS=9, S_GS_RSW=10,
                     S_GA=11, S_GA_FL=12, S_AD_IS=13, S_AD_FL=14, S_AD_DV=15, S_AD_DW=16, S_AD_WR=17,
                     S_LN=18, S_LNW=19, S_CP1=20, S_L2=21, S_L2W=22, S_CP2=23, S_CO=24, S_COW=25, S_FIN=26;
    reg [4:0] st;
    assign busy = (st != S_IDLE) && (st != S_FIN);
    wire p_ok  = p_we  && !busy;
    wire in_ok = in_we && !busy;

    reg [1:0] li;                          // 0..2 conv 층, 3 = FC
    reg [19:0] claim_q; reg signed [31:0] tau_q;

    // ------------------------------------------------------------ 층 설정
    reg [11:0] cIC; reg [6:0] cOC; reg [2:0] cK; reg [1:0] cPAD; reg [11:0] cL;
    reg [14:0] cWB; reg [7:0] cBB; reg [6:0] cGB; reg [1:0] cCGSH; reg [15:0] cNGN, cICK;
    reg [10:0] cLO; reg cPOOL;
    always @* begin
        case (li)
        2'd0: begin cIC=1;    cOC=16; cK=7; cPAD=3; cL=2363; cWB=0;    cBB=0;   cGB=0;  cCGSH=1; cNGN=4726; cICK=7;    cLO=1181; cPOOL=1; end
        2'd1: begin cIC=16;   cOC=32; cK=5; cPAD=2; cL=1181; cWB=14;   cBB=16;  cGB=16; cCGSH=2; cNGN=4724; cICK=80;   cLO=590;  cPOOL=1; end
        2'd2: begin cIC=32;   cOC=64; cK=5; cPAD=2; cL=590;  cWB=334;  cBB=48;  cGB=48; cCGSH=3; cNGN=4720; cICK=160;  cLO=590;  cPOOL=0; end
        default: begin cIC=2048; cOC=64; cK=1; cPAD=0; cL=1;  cWB=1614; cBB=112; cGB=0;  cCGSH=0; cNGN=1;    cICK=2048; cLO=1;    cPOOL=0; end
        endcase
    end

    // ------------------------------------------------------------ 소형 파라미터 (레지스터)
    reg signed [17:0] biasm [0:175];        // conv1 0, conv2 16, conv3 48, fc 112  (Q5.12)
    reg signed [31:0] gam [0:111], bet [0:111];   // GN γ/β  (Q16.16)
    reg [4:0]         fwr [0:3];            // weight 소수부 (conv1, conv2, conv3, fc)
    generate if (USE_INIT != 0) begin : INI
        initial begin
            $readmemh({INIT_DIR, "biasm.hex"}, biasm);
            $readmemh({INIT_DIR, "gam.hex"},   gam);
            $readmemh({INIT_DIR, "bet.hex"},   bet);
            $readmemh({INIT_DIR, "fwr.hex"},   fwr);
        end
    end endgenerate

    // ------------------------------------------------------------ 메모리
    // scaler 입력 / mean / 1/std (Q16.16)
    wire [11:0] sc_ra; wire [31:0] scx_rd, scm_rd, sci_rd;
    sdp_ram #(32, NX, 12, 1) u_scx(.clk(clk), .we(in_ok), .waddr(in_addr[11:0]), .wdata(in_data), .raddr(sc_ra), .rdata(scx_rd));
    sdp_ram #(32, NX, 12, 1, USE_INIT, {INIT_DIR, "scm"}) u_scm(.clk(clk), .we(p_ok && p_sel==5'd0), .waddr(p_addr[11:0]), .wdata(p_data), .raddr(sc_ra), .rdata(scm_rd));
    sdp_ram #(32, NX, 12, 1, USE_INIT, {INIT_DIR, "sci"}) u_sci(.clk(clk), .we(p_ok && p_sel==5'd1), .waddr(p_addr[11:0]), .wdata(p_data), .raddr(sc_ra), .rdata(sci_rd));

    // feature 핑퐁
    reg a_we; reg [15:0] a_wa; reg [17:0] a_wd; wire [15:0] a_ra; wire [17:0] a_rd;
    reg b_we; reg [15:0] b_wa; reg [17:0] b_wd; wire [15:0] b_ra; wire [17:0] b_rd;
    sdp_ram #(18, FMD, 16) u_bufA(.clk(clk), .we(a_we), .waddr(a_wa), .wdata(a_wd), .raddr(a_ra), .rdata(a_rd));
    sdp_ram #(18, FMD, 16) u_bufB(.clk(clk), .we(b_we), .waddr(b_wa), .wdata(b_wd), .raddr(b_ra), .rdata(b_rd));

    // weight 8 bank : bank j = 출력채널 oc%8, addr = WB + (oc/8)*ICK + r
    reg  [11:0] ld_r; reg [6:0] ld_oc;
    wire        w_ld   = p_ok && (p_sel==5'd2 || p_sel==5'd6 || p_sel==5'd10 || p_sel==5'd14);
    reg  [15:0] ld_ick; reg [14:0] ld_wb;
    always @* begin
        case (p_sel)
        5'd2:  begin ld_ick=7;    ld_wb=0;    end
        5'd6:  begin ld_ick=80;   ld_wb=14;   end
        5'd10: begin ld_ick=160;  ld_wb=334;  end
        default: begin ld_ick=2048; ld_wb=1614; end
        endcase
    end
    wire [11:0] cur_r  = (p_addr == 0) ? 12'd0 : ld_r;
    wire [6:0]  cur_oc = (p_addr == 0) ? 7'd0  : ld_oc;
    wire [14:0] ld_wa  = ld_wb + (cur_oc >> 3) * ld_ick + cur_r;
    reg  [14:0] w_ra;  wire [17:0] w_rd [0:P-1];
    genvar gj;
    generate for (gj = 0; gj < P; gj = gj + 1) begin : WB_
        localparam [7:0] BJ = 48 + gj;                          // "0".."7"
        sdp_ram #(18, WBD, 15, 0, USE_INIT, {INIT_DIR, "w", BJ}) u_w(.clk(clk), .we(w_ld && cur_oc[2:0]==gj), .waddr(ld_wa), .wdata(p_data[17:0]),
                                   .raddr(w_ra), .rdata(w_rd[gj]));
    end endgenerate

    // 적재 (소형 레지스터 + 카운터)
    always @(posedge clk) begin
        if (rst) begin ld_r <= 0; ld_oc <= 0; end
        else if (p_ok) begin
            if (w_ld) begin
                if (cur_r == ld_ick - 1) begin ld_r <= 0; ld_oc <= cur_oc + 1; end
                else begin ld_r <= cur_r + 1; ld_oc <= cur_oc; end
            end
            case (p_sel)
                5'd3:  biasm[p_addr[7:0]]        <= p_data[17:0];
                5'd7:  biasm[16  + p_addr[7:0]]  <= p_data[17:0];
                5'd11: biasm[48  + p_addr[7:0]]  <= p_data[17:0];
                5'd15: biasm[112 + p_addr[7:0]]  <= p_data[17:0];
                5'd4:  gam[p_addr[6:0]]          <= p_data;
                5'd5:  bet[p_addr[6:0]]          <= p_data;
                5'd8:  gam[16 + p_addr[6:0]]     <= p_data;
                5'd9:  bet[16 + p_addr[6:0]]     <= p_data;
                5'd12: gam[48 + p_addr[6:0]]     <= p_data;
                5'd13: bet[48 + p_addr[6:0]]     <= p_data;
                5'd19: fwr[p_addr[1:0]]          <= p_data[4:0];
                default: ;
            endcase
        end
    end

    // ------------------------------------------------------------ 백엔드 블록 (재사용)
    reg        ln_start, l2_start, co_start;
    reg        ln_we; reg [19:0] ln_wa; reg signed [31:0] ln_wd;
    reg [6:0]  cp;
    wire       ln_done, l2_done, co_done;
    wire signed [31:0] ln_out, l2_out;
    layernorm_mp #(.D(64), .USE_INIT(USE_INIT), .INIT_DIR(INIT_DIR)) u_ln(.clk(clk), .rst(rst), .start(ln_start), .done(ln_done),
        .in_we(ln_we), .in_addr(ln_wa), .in_data(ln_wd),
        .g_we(p_ok && p_sel==5'd16), .g_addr(p_addr), .g_data(p_data),
        .bt_we(p_ok && p_sel==5'd17), .bt_addr(p_addr), .bt_data(p_data),
        .out_addr({13'd0, cp}), .out_data(ln_out));
    l2norm_mp #(.D(64)) u_l2(.clk(clk), .rst(rst), .start(l2_start), .done(l2_done),
        .in_we(st==S_CP1), .in_addr({13'd0, cp}), .in_data(ln_out),
        .out_addr({13'd0, cp}), .out_data(l2_out));
    cosauth_mp #(.D(64), .NT(29), .USE_INIT(USE_INIT), .INIT_DIR(INIT_DIR)) u_co(.clk(clk), .rst(rst), .start(co_start), .done(co_done),
        .in_we(st==S_CP2), .in_addr({13'd0, cp}), .in_data(l2_out),
        .t_we(p_ok && p_sel==5'd18), .t_addr(p_addr), .t_data(p_data),
        .claim(claim_q), .tau(tau_q), .argmax(argmax), .accept(accept), .s_claim(s_claim), .s_best(s_best));

    // GN 용 rsqrt / 나눗셈기
    reg rs_start; reg signed [31:0] rs_v; wire signed [31:0] rs_y; wire rs_done;
    rsqrt #(.ITERS(8)) u_rs(.clk(clk), .rst(rst), .start(rs_start), .v(rs_v), .y(rs_y), .done(rs_done));
    reg dv_start; reg signed [63:0] dv_a; reg [15:0] dv_b; wire signed [63:0] dv_q; wire dv_done;
    seqdiv u_dv(.clk(clk), .rst(rst), .start(dv_start), .dividend(dv_a), .divisor(dv_b), .quot(dv_q), .done(dv_done));

    // ------------------------------------------------------------ 데이터패스 레지스터
    // 공통 파이프라인 태그 (단계 0: 주소 발행, 1: RAM 데이터 유효, 2..: 연산)
    reg        v0, v1, v2, v3, v4;
    reg        f0, f1, f2;                 // first (conv: 누산 시작)
    reg        l0, l1, l2, l3, l4;         // last
    reg        z0, z1;                     // pad → 0
    reg [15:0] r0, r1;                     // scaler / adapool 인덱스
    reg [6:0]  c0, c1, c2, c3, c4;         // 채널 (GN apply)
    reg [11:0] t0, t1, t2, t3, t4;         // 위치 (GN apply)
    reg [15:0] ra_reg;                     // 공용 read 주소 레지스터
    reg [11:0] sc_ra_reg; reg [12:0] sc_i;

    // MAC 레인
    reg signed [35:0] prod [0:P-1];
    reg signed [47:0] acc  [0:P-1];
    reg               macdone;

    // conv 카운터
    reg [3:0]  g;                          // oc 그룹
    reg [11:0] t, ic; reg [2:0] k; reg [15:0] in_base; reg [14:0] w_gbase; reg [3:0] j;

    // GN 통계
    reg signed [63:0] gsum [0:7], gsq [0:7];
    reg signed [31:0] gmean [0:7], ginv [0:7];
    reg [3:0] gi;
    reg signed [63:0] mean_t, exsq_t;

    // GN apply
    reg [15:0] ga_r; reg [6:0] ga_c; reg [11:0] ga_t;
    reg signed [63:0] pA, pB; reg signed [17:0] q4, hold;

    // adapool
    reg [6:0] ad_c; reg [5:0] ad_i; reg [9:0] ad_k, ad_e, ad_s; reg signed [63:0] ad_sum; reg signed [17:0] ad_q;

    // 읽기 주소 연결
    assign sc_ra = sc_ra_reg;
    // A 는 conv(li0..2)·adapool 이 읽고, B 는 GN apply·FC(li3) 가 읽음 → 같은 ra_reg 공유
    assign a_ra = ra_reg;
    assign b_ra = ra_reg;
    wire signed [17:0] src_rd = (li == 2'd3) ? $signed(b_rd) : $signed(a_rd);   // conv/FC 입력

    // conv write-back 값 (현재 레인 j)
    wire signed [17:0] wr_y = sat18(rsh({{16{acc[j][47]}}, acc[j]}, fwr[li]));
    wire [6:0]         wr_oc = {g[2:0], 3'b000} + j;       // g*8 + j  (g ≤ 7)
    wire [2:0]         wr_grp = wr_oc >> cCGSH;

    integer q;

    // ------------------------------------------------------------ 메인 FSM + 데이터패스
    always @(posedge clk) begin
        if (rst) begin
            st <= S_IDLE; done <= 0; li <= 0;
            v0 <= 0; v1 <= 0; v2 <= 0; v3 <= 0; v4 <= 0; macdone <= 0;
            ln_start <= 0; l2_start <= 0; co_start <= 0; rs_start <= 0; dv_start <= 0;
            ln_we <= 0; claim_q <= 0; tau_q <= 0;
        end else begin
            // 기본값 (펄스)
            ln_start <= 0; l2_start <= 0; co_start <= 0; rs_start <= 0; dv_start <= 0; ln_we <= 0;
            a_we <= 0; b_we <= 0;
            v0 <= 0;

            // ---------------- 파이프라인 진행 (모든 상태 공통) ----------------
            v1 <= v0; f1 <= f0; l1 <= l0; z1 <= z0; r1 <= r0; c1 <= c0; t1 <= t0;

            case (st)
            // =====================================================================
            S_IDLE, S_FIN: if (start) begin
                done <= 0; claim_q <= claim; tau_q <= tau;
                sc_i <= 0; st <= S_SC;
            end

            // ---------------- SCALER : scx/scm/sci → A  (1 원소/사이클) ----------------
            S_SC: begin : sc_blk
                reg signed [63:0] dsc, psc;
                if (sc_i < NX) begin                  // 발행: 주소 레지스터와 태그를 같은 엣지에
                    v0 <= 1; r0 <= sc_i; sc_ra_reg <= sc_i; l0 <= (sc_i == NX-1);
                    sc_i <= sc_i + 1;
                end
                if (v1) begin                         // 데이터 유효 → 계산·기록
                    dsc = $signed(scx_rd) - $signed(scm_rd);
                    psc = dsc * $signed(sci_rd);
                    a_we <= 1; a_wa <= r1;
                    a_wd <= sat18(rsh(psc, 6'd20));
                    if (l1) begin
                        li <= 0; g <= 0; t <= 0; ic <= 0; k <= 0; in_base <= 0; w_gbase <= 0;
                        for (q = 0; q < 8; q = q + 1) begin gsum[q] <= 0; gsq[q] <= 0; end
                        st <= S_CV_IS;
                    end
                end
            end

            // ---------------- CONV / FC : MAC 발행 (IC*K 사이클) ----------------
            S_CV_IS: begin : cv_issue
                reg signed [15:0] pos;
                pos = $signed({4'd0, t}) + $signed({13'd0, k}) - $signed({14'd0, cPAD});
                v0 <= 1;
                z0 <= (pos < 0) || (pos >= $signed({4'd0, cL}));
                ra_reg <= in_base + pos[15:0];
                w_ra <= w_gbase + ic * cK + k;
                f0 <= (ic == 0) && (k == 0);
                l0 <= (ic == cIC - 1) && (k == cK - 1);
                if (k == cK - 1) begin
                    k <= 0;
                    if (ic == cIC - 1) begin ic <= 0; in_base <= 0; st <= S_CV_FL; end
                    else begin ic <= ic + 1; in_base <= in_base + cL; end
                end else k <= k + 1;
            end
            S_CV_FL: if (macdone) begin j <= 0; st <= S_CV_WR; end

            // ---------------- CONV / FC : 레인 결과 기록 (P 사이클) ----------------
            S_CV_WR: begin
                if (li != 2'd3) begin : cv_wr
                    reg signed [63:0] y64, ysq;
                    y64 = wr_y;                               // 부호확장
                    ysq = y64 * y64;
                    b_we <= 1; b_wa <= wr_oc * cL + t; b_wd <= wr_y;
                    gsum[wr_grp] <= gsum[wr_grp] + (y64 <<< 4);
                    gsq[wr_grp]  <= gsq[wr_grp]  + rsh(ysq, 6'd8);
                end else begin
                    ln_we <= 1; ln_wa <= {13'd0, wr_oc}; ln_wd <= $signed(wr_y) <<< 4;
                end
                if (j == P - 1) begin
                    macdone <= 0;
                    if (t == cL - 1) begin
                        t <= 0;
                        if ({g, 3'b000} + 8 >= cOC) begin           // 마지막 그룹
                            g <= 0;
                            if (li == 2'd3) st <= S_LN;
                            else begin gi <= 0; st <= S_GS_D1; end
                        end else begin g <= g + 1; w_gbase <= w_gbase + cICK; st <= S_CV_IS; end
                    end else begin t <= t + 1; st <= S_CV_IS; end
                end else j <= j + 1;
            end

            // ---------------- GN 통계: mean, E[x²], var, rsqrt (그룹별) ----------------
            S_GS_D1:  begin dv_a <= gsum[gi]; dv_b <= cNGN; dv_start <= 1; st <= S_GS_D1W; end
            S_GS_D1W: if (dv_done) begin mean_t <= dv_q; st <= S_GS_D2; end
            S_GS_D2:  begin dv_a <= gsq[gi]; dv_b <= cNGN; dv_start <= 1; st <= S_GS_D2W; end
            S_GS_D2W: if (dv_done) begin exsq_t <= dv_q; st <= S_GS_RS; end
            S_GS_RS:  begin : gs_rs
                reg signed [63:0] msq, var_q;
                msq   = rsh(mean_t * mean_t, 6'd16);
                var_q = exsq_t - msq;
                if (var_q < 0) var_q = 0;
                rs_v <= var_q[31:0] + 32'sd1;              // + eps (1 LSB)
                rs_start <= 1; st <= S_GS_RSW;
            end
            S_GS_RSW: if (rs_done) begin
                gmean[gi] <= mean_t[31:0]; ginv[gi] <= rs_y;
                if (gi == 7) begin
                    ga_r <= 0; ga_c <= 0; ga_t <= 0; st <= S_GA;
                end else begin gi <= gi + 1; st <= S_GS_D1; end
            end

            // ---------------- GN 적용 + ReLU + MaxPool : B → A 스트리밍 ----------------
            S_GA: begin
                v0 <= 1; ra_reg <= ga_r; c0 <= ga_c; t0 <= ga_t;
                l0 <= (ga_c == cOC - 1) && (ga_t == cL - 1);
                ga_r <= ga_r + 1;
                if (ga_t == cL - 1) begin ga_t <= 0; ga_c <= ga_c + 1; end else ga_t <= ga_t + 1;
                if ((ga_c == cOC - 1) && (ga_t == cL - 1)) st <= S_GA_FL;
            end
            S_GA_FL: ;                                   // 파이프라인 배출 대기 (아래 stage4 에서 전이)

            // ---------------- AdaptiveAvgPool(32) : A(64×590) → B(2048) ----------------
            S_AD_IS: begin
                v0 <= 1; ra_reg <= ad_c * 590 + ad_k; l0 <= (ad_k == ad_e - 1);
                if (ad_k == ad_e - 1) st <= S_AD_FL; else ad_k <= ad_k + 1;
            end
            S_AD_FL: if (v1 && l1) st <= S_AD_DV;        // 마지막 원소 누산되는 엣지
            S_AD_DV: begin dv_a <= ad_sum; dv_b <= {6'd0, ad_e - ad_s}; dv_start <= 1; st <= S_AD_DW; end
            S_AD_DW: if (dv_done) begin ad_q <= sat18(dv_q); st <= S_AD_WR; end
            S_AD_WR: begin
                b_we <= 1; b_wa <= ad_c * 32 + ad_i; b_wd <= ad_q;
                if (ad_i == 31) begin
                    ad_i <= 0;
                    if (ad_c == 63) begin                // → FC
                        li <= 2'd3; g <= 0; t <= 0; ic <= 0; k <= 0; in_base <= 0; w_gbase <= 1614;
                        st <= S_CV_IS;
                    end else begin
                        ad_c <= ad_c + 1; ad_s <= 0; ad_k <= 0; ad_e <= (590 + 31) >> 5; st <= S_AD_IS;
                    end
                end else begin
                    ad_i <= ad_i + 1;
                    ad_s <= ((ad_i + 1) * 590) >> 5; ad_k <= ((ad_i + 1) * 590) >> 5;
                    ad_e <= ((ad_i + 2) * 590 + 31) >> 5;
                    st <= S_AD_IS;
                end
            end

            // ---------------- LayerNorm → L2 → cosine ----------------
            S_LN:  begin ln_start <= 1; st <= S_LNW; end
            S_LNW: if (ln_done) begin cp <= 0; st <= S_CP1; end
            S_CP1: if (cp == 63) begin l2_start <= 1; st <= S_L2W; end else cp <= cp + 1;
            S_L2W: if (l2_done) begin cp <= 0; st <= S_CP2; end
            S_CP2: if (cp == 63) begin co_start <= 1; st <= S_COW; end else cp <= cp + 1;
            S_COW: if (co_done) begin done <= 1; st <= S_FIN; end
            default: ;
            endcase

            // =================== 단계 2 이후 (상태별 해석) ===================
            // ---- MAC (conv/FC): stage2 곱, stage3 누산 ----
            if (st == S_CV_IS || st == S_CV_FL) begin
                v2 <= v1; f2 <= f1; l2 <= l1;
                if (v1) for (q = 0; q < P; q = q + 1)
                    prod[q] <= (z1 ? 18'sd0 : src_rd) * $signed(w_rd[q]);
                if (v2) begin
                    for (q = 0; q < P; q = q + 1)
                        acc[q] <= (f2 ? ($signed({{30{biasm[cBB + {g[2:0],3'b000} + q][17]}}, biasm[cBB + {g[2:0],3'b000} + q]}) <<< fwr[li])
                                      : acc[q]) + prod[q];
                    if (l2) macdone <= 1;
                end
            end

            // ---- GN apply 파이프라인: stage2 (x-mean)*inv, stage3 *γ, stage4 +β·포화·ReLU, 기록 ----
            if (st == S_GA || st == S_GA_FL) begin : ga_pipe
                reg signed [63:0] a1, a2, y16;
                reg signed [17:0] yr, mx;
                v2 <= v1; c2 <= c1; t2 <= t1; l2 <= l1;
                v3 <= v2; c3 <= c2; t3 <= t2; l3 <= l2;
                v4 <= v3; c4 <= c3; t4 <= t3; l4 <= l3;
                if (v1) pA <= (($signed(b_rd) <<< 4) - gmean[c1 >> cCGSH]) * ginv[c1 >> cCGSH];
                if (v2) begin a1 = rsh(pA, 6'd16); pB <= a1 * gam[cGB + c2]; end
                if (v3) begin
                    a2  = rsh(pB, 6'd16);
                    y16 = $signed(a2[31:0] + bet[cGB + c3]);           // wrap32
                    yr  = sat18(rsh({{32{y16[31]}}, y16[31:0]}, 6'd4));
                    q4  <= (yr < 0) ? 18'sd0 : yr;                     // ReLU
                end
                if (v4) begin
                    if (cPOOL) begin
                        if (t4[0] == 1'b0) hold <= q4;
                        else begin
                            mx = (hold > q4) ? hold : q4;
                            a_we <= 1; a_wa <= c4 * cLO + (t4 >> 1); a_wd <= mx;
                        end
                    end else begin
                        a_we <= 1; a_wa <= c4 * cL + t4; a_wd <= q4;
                    end
                    if (l4) begin
                        v2 <= 0; v3 <= 0; v4 <= 0;
                        if (li == 2'd2) begin           // → adapool
                            ad_c <= 0; ad_i <= 0; ad_s <= 0; ad_k <= 0; ad_e <= (590 + 31) >> 5; st <= S_AD_IS;
                        end else begin                   // → 다음 conv
                            li <= li + 1; g <= 0; t <= 0; ic <= 0; k <= 0; in_base <= 0;
                            w_gbase <= (li == 2'd0) ? 15'd14 : 15'd334;
                            for (q = 0; q < 8; q = q + 1) begin gsum[q] <= 0; gsq[q] <= 0; end
                            st <= S_CV_IS;
                        end
                    end
                end
            end

        end
    end

    // adapool 누산은 별도 always (읽기 지연 2단: v1 시점 a_rd 유효)
    reg ad_first;
    always @(posedge clk) begin
        if (rst) ad_first <= 1;
        else begin
            if (st == S_AD_WR) ad_first <= 1;
            if ((st == S_AD_IS || st == S_AD_FL) && v1) begin
                ad_sum   <= (ad_first ? 64'sd0 : ad_sum) + {{46{a_rd[17]}}, a_rd};
                ad_first <= 0;
            end
        end
    end
endmodule
