// nspuf_init_tb.v - accept / reject cases on the deployed configuration
//   Engine built with USE_INIT=1: weights, templates and scaler come from data/hex_init/
//   (the same memory-initialisation files that are embedded in the bitstream). Only PSDs are written.
//   Engine clock 12.5 MHz (80 ns), as on the board.
// =============================================================================
//  Feeds outer-test PSDs into the engine and shows ACCEPT / REJECT for a claimed challenge.
//  Decision rule: accept = (s_claim >= s_ref) AND (claim == argmax)   (tau = s_ref, Q16.16)
//  Challenge / claim indices are 0-based: C00..C28 here = C01..C29 in the paper.
//
//  Cases (expected values = bit-accurate software model, data/hex_engine/golden_full.txt)
//    #1 PSD#0   (true C00) claim C00 -> ACCEPT  s=0.990              genuine accept
//    #2 PSD#0   (true C00) claim C07 -> REJECT  s=-0.037             wrong claim
//    #3 PSD#100 (true C19) claim C19 -> ACCEPT  s=0.998              genuine accept, another challenge
//    #4 PSD#6   (true C00) claim C00 -> REJECT  s=0.696 < s_ref      below threshold
//    #5 PSD#29  (true C05) claim C05 -> REJECT  s=0.643 < s_ref, and C00 (0.823) ranks first (both fail)
//
//  How to run (Vivado 2018.3)
//    project/create_project.tcl adds this file to sim_1 and sets it as the simulation top.
//    Run Behavioral Simulation, then  run all  in the Tcl console (default run stops at 1000 ns).
//    One case = 1,657,763 cycles = 132.6 ms simulated time.
//    Waveform helpers: case_no, stage, verdict (ASCII), s_claim_real, s_best_real, tau_real (Real)
//    -> scripts/sim/sim_init_waves.tcl adds exactly these signals.
//  Data location: rtl/nspuf_paths.vh (NSPUF_DATA_DIR).
// =============================================================================
`timescale 1ns/1ps
`include "nspuf_paths.vh"
`define HEXDIR `NSPUF_DATA_DIR

module nspuf_init_tb;
    localparam integer NPAR = 151098, NX = 2363, NMAX = 145, NCASE = 5;
    localparam integer TIMEOUT_CYC = 2_000_000;      // 1.66M cycles + margin

    // ---------------------------------------------------------------- DUT
    reg clk = 0, rst = 1, start = 0; wire done, busy;
    reg [19:0] claim = 0; reg signed [31:0] tau = 0;
    wire [4:0] argmax; wire accept; wire signed [31:0] s_claim, s_best;
    reg in_we = 0; reg [19:0] in_addr = 0; reg signed [31:0] in_data = 0;
    reg p_we = 0; reg [4:0] p_sel = 0; reg [19:0] p_addr = 0; reg signed [31:0] p_data = 0;

    nspuf_engine #(.USE_INIT(1), .INIT_DIR({`HEXDIR, "hex_init/"})) dut(.clk(clk), .rst(rst), .start(start), .done(done), .busy(busy),
        .in_we(in_we), .in_addr(in_addr), .in_data(in_data), .claim(claim), .tau(tau),
        .argmax(argmax), .accept(accept), .s_claim(s_claim), .s_best(s_best),
        .p_we(p_we), .p_sel(p_sel), .p_addr(p_addr), .p_data(p_data));
    always #40 clk = ~clk;                            // 12.5 MHz (= board engine clock, 80 ns)

    // ---------------------------------------------------------------- data
    reg [31:0] params [0:NPAR-1];
    reg [31:0] xs     [0:NMAX*NX-1];
    reg [31:0] tauh   [0:0];
    integer cnt [0:19];

    // case table: PSD index, true label, claim, expected accept, expected argmax
    integer c_psd [1:NCASE], c_lab [1:NCASE], c_claim [1:NCASE], c_acc [1:NCASE], c_arg [1:NCASE];

    // ---------------------------------------------------------------- waveform helpers
    integer      case_no = 0;                         // current case number (0 = loading parameters)
    reg [8*8-1:0] verdict = "--------";               // ASCII: "ACCEPT" / "REJECT"
    real s_claim_real, s_best_real, tau_real;
    always @* begin
        s_claim_real = $itor(s_claim) / 65536.0;
        s_best_real  = $itor(s_best)  / 65536.0;
        tau_real     = $itor(tau)     / 65536.0;
    end
    // engine internal state -> stage name (ASCII)
    reg [8*8-1:0] stage;
    always @* begin
        case (dut.st)
            5'd0:  stage = "IDLE";
            5'd1:  stage = "SCALER";
            5'd2, 5'd3, 5'd4:
                   stage = (dut.li == 2'd3) ? "FC" : (dut.li == 2'd0) ? "CONV1" : (dut.li == 2'd1) ? "CONV2" : "CONV3";
            5'd5, 5'd6, 5'd7, 5'd8, 5'd9, 5'd10:
                   stage = "GN_STAT";
            5'd11, 5'd12:
                   stage = "GN_RELU";
            5'd13, 5'd14, 5'd15, 5'd16, 5'd17:
                   stage = "ADAPOOL";
            5'd18, 5'd19:          stage = "LAYERNRM";
            5'd20, 5'd21, 5'd22:   stage = "L2NORM";
            5'd23, 5'd24, 5'd25:   stage = "COSINE";
            5'd26: stage = "FINISH";
            default: stage = "?";
        endcase
    end

    // ---------------------------------------------------------------- run one case
    integer i, k, sel, off, nbad, cyc0;
    task run_case(input integer n);
        integer w;
        begin
            case_no = n; verdict = "--------";
            @(negedge clk) claim = c_claim[n];          // 1) verifier issues the challenge
            for (i = 0; i < NX; i = i + 1) begin
                @(negedge clk); in_we = 1; in_addr = i; in_data = xs[c_psd[n]*NX + i];
            end
            @(negedge clk) in_we = 0;                   // 2) response PSD written (above), 3) authenticate
            @(negedge clk) start = 1; cyc0 = $time / 80;
            @(negedge clk) start = 0;
            w = 0;
            while (!done && w < TIMEOUT_CYC) begin @(negedge clk); w = w + 1; end
            if (!done) begin
                $display("[case %0d] TIMEOUT - engine did not finish within %0d cycles", n, TIMEOUT_CYC);
                $finish;
            end
            @(negedge clk);
            verdict = accept ? "ACCEPT" : "REJECT";
            $display("[case %0d] PSD#%0d (true C%02d) claim C%02d -> %s | s_claim=%.4f  s_best=%.4f (argmax C%02d)  tau=%.4f | %0d cycles",
                     n, c_psd[n], c_lab[n], c_claim[n], accept ? "ACCEPT" : "REJECT",
                     s_claim_real, s_best_real, argmax, tau_real, $time/80 - cyc0);
            if (accept !== c_acc[n][0] || argmax !== c_arg[n][4:0]) begin
                nbad = nbad + 1;
                $display("          !! golden mismatch: expected %s, argmax C%02d", c_acc[n] ? "ACCEPT" : "REJECT", c_arg[n]);
            end else if (accept)
                $display("          -> claimed template ranks first and s_claim >= tau");
            else if (argmax != c_claim[n] && s_claim < tau)
                $display("          -> both conditions fail: s_claim < tau, and C%02d is closer than claimed C%02d", argmax, c_claim[n]);
            else if (argmax != c_claim[n])
                $display("          -> rank condition fails: s_claim >= tau, but C%02d is closer than claimed C%02d", argmax, c_claim[n]);
            else
                $display("          -> ranks first, but s_claim < tau (short by %.4f)", tau_real - s_claim_real);
        end
    endtask

    // ---------------------------------------------------------------- main
    initial begin
        // case definitions
        c_psd[1]=0;   c_lab[1]=0;  c_claim[1]=0;  c_acc[1]=1; c_arg[1]=0;
        c_psd[2]=0;   c_lab[2]=0;  c_claim[2]=7;  c_acc[2]=0; c_arg[2]=0;
        c_psd[3]=100; c_lab[3]=19; c_claim[3]=19; c_acc[3]=1; c_arg[3]=19;
        c_psd[4]=6;   c_lab[4]=0;  c_claim[4]=0;  c_acc[4]=0; c_arg[4]=0;
        c_psd[5]=29;  c_lab[5]=5;  c_claim[5]=5;  c_acc[5]=0; c_arg[5]=0;

        // word count per parameter group (order of hex_engine/params_map.txt)
        cnt[0]=2363; cnt[1]=2363; cnt[2]=112;  cnt[3]=16;  cnt[4]=16;  cnt[5]=16;  cnt[6]=2560; cnt[7]=32;
        cnt[8]=32;   cnt[9]=32;   cnt[10]=10240; cnt[11]=64; cnt[12]=64; cnt[13]=64; cnt[14]=131072;
        cnt[15]=64;  cnt[16]=64;  cnt[17]=64; cnt[18]=1856; cnt[19]=4;

        $readmemh({`HEXDIR, "hex_engine/params.hex"}, params);
        $readmemh({`HEXDIR, "hex_deploy/test_x.hex"}, xs);
        $readmemh({`HEXDIR, "hex_deploy/tau.hex"}, tauh);
        if (params[0] === 32'hxxxxxxxx || xs[0] === 32'hxxxxxxxx || tauh[0] === 32'hxxxxxxxx) begin
            $display("ERROR: cannot read hex files. Check HEXDIR (%s)", `HEXDIR);
            $finish;
        end
        tau = tauh[0];

        rst = 1; repeat (3) @(negedge clk); rst = 0;

        off = 0;   // no parameter loading: everything comes from hex_init/
        $display("Parameters: baked-in (hex_init), NOT loaded through ports. tau = %.6f", tau_real);
        $display("Decision rule: accept = (s_claim >= tau) AND (claim == argmax)");

        nbad = 0;
        for (k = 1; k <= NCASE; k = k + 1) run_case(k);

        $display("==== %0d cases done, golden mismatches: %0d ====", NCASE, nbad);
        if (nbad == 0) $display("NSPUF INIT PASS"); else $display("NSPUF INIT FAIL");
        $finish;
    end
endmodule
