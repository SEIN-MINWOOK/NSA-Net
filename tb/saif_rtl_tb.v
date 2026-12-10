// saif_rtl_tb.v - 전력 추정용 SAIF 기록 (RTL, 보드 top 전체 nspuf_board_top)
//  1) PSD#0 을 UART 'X' 로 적재 (UART_CPB=5 로 단축, SAIF 기록 안 함)
//  2) 'S' C00 (즉시 판정) ~ 'Z' 결과 수신 구간만 SAIF 기록 (scripts/power/02_rtl_sim.tcl)
//  -> routed 설계에 read_saif 후 report_power (scripts/power/03_power_rtl.tcl)
`timescale 1ns/1ps
`include "nspuf_paths.vh"
`define HEXDIR `NSPUF_DATA_DIR
module saif_rtl_tb;
    localparam integer NX = 2363;
    localparam real    BIT = 5 * 80.0;   // RTL: UART_CPB=5 (적재 구간만 단축, SAIF 구간 무관)
    reg sys_clk = 0, rstb = 0, rxd = 1, btn = 0; reg [7:0] sw = 0;
    wire txd, rs, rw, en; wire [15:0] led; wire [7:0] d;
    always #5 sys_clk = ~sys_clk;
    nspuf_board_top #(.UART_CPB(5)) dut (.sys_clk(sys_clk), .sys_rstb(rstb), .uart_rxd(rxd), .uart_txd(txd),
        .sw(sw), .btn_start(btn), .led(led), .lcd_rs(rs), .lcd_rw(rw), .lcd_en(en), .lcd_d(d));

    reg [31:0] xs [0:145*2363-1];
    task sb(input [7:0] b); integer i; begin
        rxd = 0; #(BIT);
        for (i = 0; i < 8; i = i + 1) begin rxd = b[i]; #(BIT); end
        rxd = 1; #(BIT);
    end endtask
    task sw32(input [31:0] w); begin sb(w[31:24]); sb(w[23:16]); sb(w[15:8]); sb(w[7:0]); end endtask

    integer nk = 0, zn = -1; reg [7:0] rb; integer rbi; reg [7:0] zpk [0:11];
    always @(negedge txd) begin
        #(BIT * 1.5);
        for (rbi = 0; rbi < 8; rbi = rbi + 1) begin rb[rbi] = txd; #(BIT); end
        if (zn >= 0 && zn < 12) begin zpk[zn] = rb; zn = zn + 1; end
        else if (rb == "Z") begin zpk[0] = rb; zn = 1; end
        else if (rb == "K") nk = nk + 1;
    end
    integer i; real t0, t1;
    initial begin
        $readmemh({`HEXDIR, "hex_deploy/test_x.hex"}, xs);
        #(200); rstb = 1; #(20000);
        sb("X"); sb(0); sb(NX >> 8); sb(NX & 255);
        for (i = 0; i < NX; i = i + 1) sw32(xs[i]);
        wait (nk == 1);
        #(10000);
        $display("[%0t] PSD loaded -> start SAIF window", $time);
        $stop;
        t0 = $realtime;
        zn = -1; sb("S"); sb(0); wait (zn == 12);
        t1 = $realtime;
        $display("[%0t] Z: claim=%0d argmax=%0d accept=%0d s_claim=%f  window=%f ms", $time, zpk[1], zpk[2], zpk[3],
                 $itor($signed({zpk[4], zpk[5], zpk[6], zpk[7]})) / 65536.0, (t1 - t0) / 1.0e6);
        $stop;
        $finish;
    end
endmodule
