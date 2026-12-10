// nspuf_board_top.v - FPGA Starter Kit III (XC7A75T-1FGG484) 보드 데모 top
// =============================================================================
//  인증 흐름 (2026-11-11, PUF challenge-response 순서)
//    1) 검증자(보드): DIP SW1(MSB)~SW5(LSB) 로 challenge 선택 → MID 버튼 = challenge 요청
//       FPGA 가 PC 로 'Q' ch 를 보냄  (LCD: CHALLENGE Cxx / WAIT RESPONSE)
//    2) 응답(PC = 측정 장비): 그 조건에서 측정한 PSD 를 'X' 로 전송
//    3) PSD 수신이 끝나면 FPGA 가 요청한 challenge 로 자동 판정 → LCD 에 ACCEPT / REJECT
//  학습된 파라미터(weight·template·tau)는 비트스트림에 내장 (USE_INIT=1). 엔진 클럭 12.5 MHz.
//
//  UART 명령 (PC -> FPGA, 정수는 big-endian)
//    'X' N[3] word[4]*N     : 응답 PSD (log10 PSD, Q16.16). 요청 대기 중이면 끝나자마자 자동 판정  -> 'K'
//    'S' ch[1]              : (자동 검증용) 현재 PSD 로 challenge ch 즉시 판정
//    'I' id[2]              : PSD 번호 (PC 기록용, LCD 표시 안 함)                                 -> 'K'
//    'P' sel N[3] word[4]*N / 'T' tau[4] / 'R' : 파라미터 덮어쓰기 (예전 방식, 보통 미사용)        -> 'K'
//  FPGA -> PC : 'K' ack,  'Q' ch (challenge 요청),
//               'Z' ch argmax accept s_claim[4] s_best[4] (판정 결과, 12 bytes)
//
//  LCD (16x2):  대기   "  NS-PUF READY  " / " CHALLENGE  C07 "   (스위치 실시간)
//               요청   " CHALLENGE  C07 " / "WAIT RESPONSE   "
//               판정중 " CHALLENGE  C07 " / "AUTHENTICATING  "
//               결과   "     ACCEPT     " / (빈 줄)  → 3 초 뒤 자동으로 대기 화면 복귀
//  LED: 사용 안 함 (전부 꺼짐)
// =============================================================================
`timescale 1ns/1ps
`include "nspuf_paths.vh"
module nspuf_board_top #(
    parameter integer UART_CPB = 27,      // 12.5 MHz / 460800 baud (오차 0.5%)
    parameter integer SIM      = 0,       // 1: 시뮬용 (LCD 대기·디바운스 단축)
    parameter integer USE_INIT = 1,       // 학습된 파라미터 비트스트림 내장 (deploy/export_init.py -> hex_init/)
    parameter         INIT_DIR = {`NSPUF_DATA_DIR, "hex_init/"},
    parameter [31:0]  TAU_INIT = 32'h0000B2C0  // tau_s = 0.698242 (hex_deploy/tau.hex)
)(
    input  wire        sys_clk,           // 100 MHz
    input  wire        sys_rstb,          // reset 스위치 (active low)
    input  wire        uart_rxd,
    output wire        uart_txd,
    input  wire [7:0]  sw,                // DIP: sw[4:0] = challenge = {SW1(MSB),SW2,SW3,SW4,SW5(LSB)}
    input  wire        btn_start,         // MID push 버튼 = challenge 요청
    output wire [15:0] led,
    output wire        lcd_rs, lcd_rw, lcd_en,
    output wire [7:0]  lcd_d
);
    // ------------------------------------------------------------ 클럭 / 리셋
    wire clk, locked;
    clk_gen u_clk (.clk_in(sys_clk), .clk_out(clk), .locked(locked));
    reg [2:0] rsync = 3'b000;
    always @(posedge clk) rsync <= {rsync[1:0], sys_rstb & locked};
    wire rst = ~rsync[2];

    // ------------------------------------------------------------ UART
    wire [7:0] rx_b; wire rx_v;
    reg  [7:0] tx_b; reg tx_go; wire tx_busy;
    uart_rx #(UART_CPB) u_rx (.clk(clk), .rst(rst), .rxd(uart_rxd), .data(rx_b), .valid(rx_v));
    uart_tx #(UART_CPB) u_tx (.clk(clk), .rst(rst), .data(tx_b), .send(tx_go), .txd(uart_txd), .busy(tx_busy));

    // ------------------------------------------------------------ 엔진
    reg eng_start; wire eng_done, eng_busy;
    reg p_we, in_we; reg [4:0] p_sel; reg [19:0] w_addr; reg [31:0] w_data;
    reg [31:0] tau_r; reg [4:0] claim_r;
    wire [4:0] argmax; wire accept; wire signed [31:0] s_claim, s_best;
    nspuf_engine #(.USE_INIT(USE_INIT), .INIT_DIR(INIT_DIR)) u_eng (
        .clk(clk), .rst(rst), .start(eng_start), .done(eng_done), .busy(eng_busy),
        .in_we(in_we), .in_addr(w_addr), .in_data(w_data),
        .claim({15'd0, claim_r}), .tau(tau_r),
        .argmax(argmax), .accept(accept), .s_claim(s_claim), .s_best(s_best),
        .p_we(p_we), .p_sel(p_sel), .p_addr(w_addr), .p_data(w_data));

    // ------------------------------------------------------------ 버튼 디바운스
    localparam integer DEB = SIM ? 16 : 250_000;             // 20 ms @12.5 MHz
    reg [2:0] bsync = 3'b000; reg b_st = 1'b0; reg [20:0] bcnt = 0; reg btn_p;
    always @(posedge clk) begin
        bsync <= {bsync[1:0], btn_start};
        btn_p <= 1'b0;
        if (bsync[2] == b_st) bcnt <= 0;
        else if (bcnt == DEB) begin b_st <= bsync[2]; bcnt <= 0; if (bsync[2]) btn_p <= 1'b1; end
        else bcnt <= bcnt + 1;
    end

    // ------------------------------------------------------------ 명령 처리 / challenge / 판정
    localparam [2:0] L_CMD = 0, L_SEL = 1, L_N = 2, L_W = 3, L_T = 4, L_I = 5, L_S = 6;
    reg [2:0]  ls; reg [7:0] cmd; reg [1:0] bc;
    reg [23:0] nw, wi, wsh;
    reg        params_ok; reg [15:0] psd_id;
    reg        chal_pend; reg [4:0] chal_r;          // 요청한 challenge, 응답 대기 중
    reg        start_pend, go1; reg [4:0] claim_next;
    reg        done_q, res_valid, res_acc;
    localparam integer HOLD = SIM ? 50_000 : 37_500_000;      // 결과 표시 시간 3 s @12.5 MHz
    reg [25:0] hold_cnt;
    reg [7:0]  txq [0:11]; reg [3:0] tx_len, tx_idx;
    wire       rx_psd = (cmd == "X") && (ls == L_N || ls == L_W);   // PSD 수신 중

    always @(posedge clk) begin
        p_we <= 1'b0; in_we <= 1'b0; eng_start <= 1'b0; tx_go <= 1'b0;
        if (rst) begin
            ls <= L_CMD; bc <= 0; cmd <= 0; claim_r <= 0; psd_id <= 0; chal_r <= 0; chal_pend <= 1'b0;
            params_ok <= (USE_INIT != 0);
            tau_r     <= (USE_INIT != 0) ? TAU_INIT : 32'd0;
            start_pend <= 1'b0; go1 <= 1'b0; done_q <= 1'b0; res_valid <= 1'b0; res_acc <= 1'b0; hold_cnt <= 0;
            tx_len <= 0; tx_idx <= 0;
        end else begin
            // ---- UART 송신 큐
            if (!tx_busy && !tx_go && tx_idx < tx_len) begin
                tx_b <= txq[tx_idx]; tx_go <= 1'b1; tx_idx <= tx_idx + 1;
            end
            // ---- UART 명령 해석
            if (rx_v) begin
                case (ls)
                L_CMD: begin
                    cmd <= rx_b; bc <= 0;
                    case (rx_b)
                        "P": ls <= L_SEL;
                        "X": ls <= L_N;
                        "T": ls <= L_T;
                        "I": ls <= L_I;
                        "S": ls <= L_S;
                        "R": begin params_ok <= 1'b1; txq[0] <= "K"; tx_len <= 1; tx_idx <= 0; end
                        default: ;
                    endcase
                end
                L_SEL: begin p_sel <= rx_b[4:0]; bc <= 0; ls <= L_N; end
                L_N: begin
                    nw <= {nw[15:0], rx_b}; bc <= bc + 1;
                    if (bc == 2) begin bc <= 0; wi <= 0; ls <= L_W; end
                end
                L_W: begin
                    wsh <= {wsh[15:0], rx_b}; bc <= bc + 1;
                    if (bc == 3) begin
                        bc <= 0; w_addr <= wi[19:0]; w_data <= {wsh, rx_b};
                        if (cmd == "X") in_we <= 1'b1; else p_we <= 1'b1;
                        wi <= wi + 1;
                        if (wi + 1 == nw) begin
                            ls <= L_CMD; txq[0] <= "K"; tx_len <= 1; tx_idx <= 0;
                            // 응답 PSD 수신 완료 + 요청 대기 중 → 요청한 challenge 로 자동 판정
                            if (cmd == "X" && chal_pend) begin
                                claim_next <= chal_r; start_pend <= 1'b1; chal_pend <= 1'b0;
                            end
                        end
                    end
                end
                L_T: begin
                    wsh <= {wsh[15:0], rx_b}; bc <= bc + 1;
                    if (bc == 3) begin tau_r <= {wsh, rx_b}; ls <= L_CMD; txq[0] <= "K"; tx_len <= 1; tx_idx <= 0; end
                end
                L_I: begin
                    psd_id <= {psd_id[7:0], rx_b}; bc <= bc + 1;
                    if (bc == 1) begin ls <= L_CMD; txq[0] <= "K"; tx_len <= 1; tx_idx <= 0; end
                end
                default: begin                                       // L_S: 자동 검증용 즉시 판정
                    claim_next <= rx_b[4:0]; chal_r <= rx_b[4:0]; start_pend <= 1'b1; ls <= L_CMD;
                end
                endcase
            end
            // ---- MID 버튼 = challenge 요청 (판정 중이 아닐 때)
            if (btn_p && params_ok && !start_pend && !go1 && !eng_busy && !rx_psd) begin
                chal_r <= sw[4:0]; chal_pend <= 1'b1; res_valid <= 1'b0;
                txq[0] <= "Q"; txq[1] <= {3'd0, sw[4:0]}; tx_len <= 2; tx_idx <= 0;
            end
            // ---- 판정 시작: challenge 고정 후 다음 사이클에 start 펄스
            if (start_pend && !go1) begin
                if (params_ok && !eng_busy) begin claim_r <= claim_next; go1 <= 1'b1; res_valid <= 1'b0; end
                else start_pend <= 1'b0;
            end
            if (go1) begin eng_start <= 1'b1; go1 <= 1'b0; start_pend <= 1'b0; end
            // ---- 결과 화면 유지 시간이 지나면 대기 화면으로
            if (res_valid) begin
                if (hold_cnt == 0) res_valid <= 1'b0; else hold_cnt <= hold_cnt - 1;
            end
            // ---- 결과 래치 + PC 로 결과 패킷
            done_q <= eng_done;
            if (eng_done && !done_q) begin
                res_valid <= 1'b1; res_acc <= accept; hold_cnt <= HOLD;
                txq[0] <= "Z"; txq[1] <= {3'd0, claim_r}; txq[2] <= {3'd0, argmax}; txq[3] <= {7'd0, accept};
                txq[4] <= s_claim[31:24]; txq[5] <= s_claim[23:16]; txq[6] <= s_claim[15:8]; txq[7] <= s_claim[7:0];
                txq[8] <= s_best[31:24];  txq[9] <= s_best[23:16];  txq[10] <= s_best[15:8]; txq[11] <= s_best[7:0];
                tx_len <= 12; tx_idx <= 0;
            end
        end
    end

    // ------------------------------------------------------------ LCD 문자열 (16 x 2)
    function [7:0] dg; input [3:0] v; dg = 8'd48 + v; endfunction
    wire [4:0] ch_show = (chal_pend || start_pend || go1 || eng_busy || rx_psd) ? chal_r : sw[4:0];
    wire [3:0] c_t = ch_show / 10, c_o = ch_show % 10;
    wire [7:0] c_q = (ch_show >= 5'd29) ? "?" : " ";          // 등록 안 된 번호 (C29~C31)

    reg [127:0] L1, L2;
    always @* begin
        if (!params_ok) begin
            L1 = "  NS-PUF AUTH   ";  L2 = "WAIT PARAM (PC) ";
        end else if (start_pend || go1 || eng_busy || (chal_pend && rx_psd)) begin
            L1 = {" CHALLENGE  C", dg(c_t), dg(c_o), c_q};  L2 = "AUTHENTICATING  ";
        end else if (chal_pend) begin
            L1 = {" CHALLENGE  C", dg(c_t), dg(c_o), c_q};  L2 = "WAIT RESPONSE   ";
        end else if (res_valid) begin
            L1 = res_acc ? "     ACCEPT     " : "     REJECT     ";  L2 = "                ";
        end else begin
            L1 = "  NS-PUF READY  ";  L2 = {" CHALLENGE  C", dg(c_t), dg(c_o), c_q};
        end
    end

    wire [4:0] cidx;
    wire [7:0] ch = (cidx < 16) ? L1[127 - 8*cidx -: 8] : L2[127 - 8*(cidx - 16) -: 8];
    lcd_hd44780 #(
        .T_PWR (SIM ? 200 : 625_000),   .T_INIT(SIM ? 100 : 62_500),   // 50 ms / 5 ms
        .T_CMD (SIM ? 40  : 625),       .T_EN  (SIM ? 4   : 7), .T_AS(SIM ? 2 : 2)   // 50 us / 560 ns / 160 ns
    ) u_lcd (.clk(clk), .rst(rst), .cidx(cidx), .ch(ch), .rs(lcd_rs), .en(lcd_en), .d(lcd_d));
    assign lcd_rw = 1'b0;

    // ------------------------------------------------------------ LED (사용 안 함)
    assign led = 16'd0;
endmodule
