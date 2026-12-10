// nspuf_novel_tb.v - "no hardcoded answers" check
//   Feeds 3 PSDs that are NOT in the data set (PSD#0 + noise, PSD#0 + gain, PSD#0 frequency-reversed;
//   data/hex_init_check/novel_x.hex, expected scores data/hex_init_check/novel_s.txt)
//   to the engine (weights baked in, USE_INIT=1) and compares ALL 29 template scores with the
//   bit-accurate software model (fxp_model). Matching on unseen inputs = the hardware really computes.
`timescale 1ns/1ps
`include "nspuf_paths.vh"
`define HEXDIR `NSPUF_DATA_DIR
module nspuf_novel_tb;
    localparam integer NX = 2363, NC = 3, NT = 29;
    reg clk = 0, rst = 1, start = 0; wire done, busy;
    reg [19:0] claim = 0; reg signed [31:0] tau = 0;
    wire [4:0] argmax; wire accept; wire signed [31:0] s_claim, s_best;
    reg in_we = 0; reg [19:0] in_addr = 0; reg signed [31:0] in_data = 0;
    nspuf_engine #(.USE_INIT(1), .INIT_DIR({`HEXDIR, "hex_init/"})) dut (
        .clk(clk), .rst(rst), .start(start), .done(done), .busy(busy),
        .in_we(in_we), .in_addr(in_addr), .in_data(in_data), .claim(claim), .tau(tau),
        .argmax(argmax), .accept(accept), .s_claim(s_claim), .s_best(s_best),
        .p_we(1'b0), .p_sel(5'd0), .p_addr(20'd0), .p_data(32'd0));
    always #5 clk = ~clk;

    reg [31:0] xs [0:NC*NX-1]; reg [31:0] tauh [0:0];
    integer exp_s [0:NT-1];
    integer fd, rc, n, i, k, nbad, nmis;
    initial begin
        $readmemh({`HEXDIR, "hex_init_check/novel_x.hex"}, xs);
        $readmemh({`HEXDIR, "hex_deploy/tau.hex"}, tauh); tau = tauh[0];
        fd = $fopen({`HEXDIR, "hex_init_check/novel_s.txt"}, "r");
        repeat (3) @(negedge clk); rst = 0;
        nbad = 0;
        for (n = 0; n < NC; n = n + 1) begin
            for (k = 0; k < NT; k = k + 1) rc = $fscanf(fd, "%d", exp_s[k]);
            for (i = 0; i < NX; i = i + 1) begin @(negedge clk); in_we = 1; in_addr = i; in_data = xs[n*NX + i]; end
            @(negedge clk) in_we = 0; claim = 0;
            @(negedge clk) start = 1; @(negedge clk) start = 0;
            wait (done); @(negedge clk);
            nmis = 0;
            for (k = 0; k < NT; k = k + 1) if ($signed(dut.u_co.smem[k]) !== exp_s[k]) nmis = nmis + 1;
            $display("novel PSD %0d: claim C00 -> %s  argmax C%02d  s_C00=%f  | 29 scores vs software model: %0d mismatches",
                     n, accept ? "ACCEPT" : "REJECT", argmax, $itor(s_claim)/65536.0, nmis);
            nbad = nbad + nmis;
        end
        if (nbad == 0) $display("NSPUF NOVEL-INPUT PASS (hardware computes, no lookup)"); else $display("NSPUF NOVEL-INPUT FAIL");
        $finish;
    end
endmodule
