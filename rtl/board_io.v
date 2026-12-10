// board_io.v - FPGA Starter Kit III 데모용 주변 블록 (UART RX/TX, 16x2 문자 LCD, 클럭 생성)
`timescale 1ns/1ps

// ---------------------------------------------------------------- UART 수신 (8N1)
module uart_rx #(parameter integer CPB = 54)(       // CPB = clk / baud
    input  wire       clk, rst, rxd,
    output reg  [7:0] data,
    output reg        valid
);
    reg r1 = 1'b1, r2 = 1'b1;
    reg [15:0] cnt; reg [3:0] bi; reg busy;
    always @(posedge clk) begin
        r1 <= rxd; r2 <= r1;
        valid <= 1'b0;
        if (rst) begin busy <= 1'b0; cnt <= 0; bi <= 0; end
        else if (!busy) begin
            if (!r2) begin busy <= 1'b1; cnt <= CPB / 2; bi <= 0; end      // start bit 시작
        end else if (cnt != 0) cnt <= cnt - 1;
        else begin
            cnt <= CPB - 1;
            if (bi == 0) begin if (r2) busy <= 1'b0; else bi <= 1; end    // start bit 중앙 확인
            else if (bi <= 8) begin data <= {r2, data[7:1]}; bi <= bi + 1; end
            else begin busy <= 1'b0; if (r2) valid <= 1'b1; end           // stop bit
        end
    end
endmodule

// ---------------------------------------------------------------- UART 송신 (8N1)
module uart_tx #(parameter integer CPB = 54)(
    input  wire       clk, rst,
    input  wire [7:0] data,
    input  wire       send,
    output reg        txd,
    output wire       busy
);
    reg [9:0] sh; reg [3:0] n; reg [15:0] cnt; reg b;
    assign busy = b;
    always @(posedge clk) begin
        if (rst) begin txd <= 1'b1; b <= 1'b0; end
        else if (!b) begin
            if (send) begin sh <= {1'b1, data, 1'b0}; n <= 0; cnt <= 0; b <= 1'b1; end
        end else if (cnt != 0) cnt <= cnt - 1;
        else if (n == 10) b <= 1'b0;
        else begin txd <= sh[0]; sh <= {1'b1, sh[9:1]}; n <= n + 1; cnt <= CPB - 1; end
    end
endmodule

// ---------------------------------------------------------------- 16x2 문자 LCD (HD44780 호환, 8bit, 쓰기 전용)
//  초기화 후 DDRAM 0x00(1줄) / 0x40(2줄)에 32글자를 계속 다시 씀. 글자는 cidx(0~31)로 상위에서 받아옴.
module lcd_hd44780 #(
    parameter integer T_PWR  = 2_500_000,   // 전원 후 대기 (50 ms @50MHz)
    parameter integer T_INIT = 250_000,     // 초기화 명령 후 대기 (5 ms)
    parameter integer T_CMD  = 2_500,       // 일반 명령/글자 후 대기 (50 us)
    parameter integer T_EN   = 25,          // EN 펄스 폭 (500 ns)
    parameter integer T_AS   = 3            // RS/데이터 → EN 셋업
)(
    input  wire       clk, rst,
    output reg  [4:0] cidx,
    input  wire [7:0] ch,
    output reg        rs, en,
    output reg  [7:0] d
);
    reg [5:0] step; reg [1:0] ph; reg [22:0] cnt;
    reg op_rs; reg [7:0] op_d; reg [22:0] op_wait;
    always @* begin
        op_rs = 1'b0; op_d = 8'h00; op_wait = T_CMD; cidx = 5'd0;
        if (step < 6) begin
            op_wait = T_INIT;
            case (step)
                6'd0, 6'd1, 6'd2: op_d = 8'h38;     // 8bit, 2줄, 5x8
                6'd3:             op_d = 8'h0C;     // display on, cursor off
                6'd4:             op_d = 8'h01;     // clear
                default:          op_d = 8'h06;     // entry mode: 증가
            endcase
        end
        else if (step == 6)  op_d = 8'h80;           // 1줄 시작
        else if (step <= 22) begin op_rs = 1'b1; cidx = step - 6'd7; op_d = ch; end
        else if (step == 23) op_d = 8'hC0;           // 2줄 시작
        else begin op_rs = 1'b1; cidx = step - 6'd8; op_d = ch; end
    end
    always @(posedge clk) begin
        if (rst) begin step <= 0; ph <= 0; cnt <= T_PWR; en <= 1'b0; rs <= 1'b0; d <= 8'h00; end
        else if (cnt != 0) cnt <= cnt - 1;
        else case (ph)
            2'd0: begin rs <= op_rs; d <= op_d; ph <= 2'd1; cnt <= T_AS; end
            2'd1: begin en <= 1'b1; ph <= 2'd2; cnt <= T_EN; end
            2'd2: begin en <= 1'b0; ph <= 2'd3; cnt <= op_wait; end
            default: begin ph <= 2'd0; step <= (step == 39) ? 6'd6 : step + 1; end
        endcase
    end
endmodule

// ---------------------------------------------------------------- 클럭: 보드 100 MHz → 엔진 12.5 MHz (MMCM)
//  2026-11-10: 50 MHz 에서 WNS -39 ns (최악 경로 cosauth argmax 59 ns) → 12.5 MHz (80 ns) 로 낮춤
module clk_gen (
    input  wire clk_in,     // 100 MHz
    output wire clk_out,    // 12.5 MHz
    output wire locked
);
    wire fb, c0;
    MMCME2_BASE #(
        .CLKIN1_PERIOD(10.0), .DIVCLK_DIVIDE(1),
        .CLKFBOUT_MULT_F(10.0),          // VCO 1000 MHz
        .CLKOUT0_DIVIDE_F(80.0)          // 12.5 MHz
    ) u_mmcm (
        .CLKIN1(clk_in), .CLKFBIN(fb), .CLKFBOUT(fb),
        .CLKOUT0(c0), .LOCKED(locked), .PWRDWN(1'b0), .RST(1'b0)
    );
    BUFG u_bufg (.I(c0), .O(clk_out));
endmodule
