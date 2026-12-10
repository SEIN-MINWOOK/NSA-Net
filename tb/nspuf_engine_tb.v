// nspuf_engine_tb.v — nspuf_engine bit-exact 검증 (golden = scripts/deploy/fxp_model.Model(ab=18,fa=12,wb=18))
//   입력: data/hex_engine/ (scripts/deploy/export_engine.py 출력), data/hex_deploy/
//   실행: Vivado xsim, sim top = nspuf_engine_tb,  xsim 인자 -testplusarg N=<PSD 수>  (기본 2, 최대 145)
//   - 파라미터 p_* 포트 적재, PSD in_* 포트 적재, reset 없이 N회 연속
//   - argmax / s_best / s_claim / accept 를 golden 정수와 **완전 일치** 비교 (허용오차 0)
//   - PSD 0: GN3 출력(bufA 64×590)·z(64) 도 비트 단위 비교
//   데이터 위치: rtl/nspuf_paths.vh (NSPUF_DATA_DIR)
`timescale 1ns/1ps
`include "nspuf_paths.vh"
`define HEXDIR `NSPUF_DATA_DIR
module nspuf_engine_tb;
    localparam integer NPAR = 151098, NX = 2363, NMAX = 145;
    reg clk=0, rst=1, start=0; wire done, busy;
    reg [19:0] claim=0; reg signed [31:0] tau=0;
    wire [4:0] argmax; wire accept; wire signed [31:0] s_claim, s_best;
    reg in_we=0; reg [19:0] in_addr=0; reg signed [31:0] in_data=0;
    reg p_we=0; reg [4:0] p_sel=0; reg [19:0] p_addr=0; reg signed [31:0] p_data=0;

    nspuf_engine dut(.clk(clk),.rst(rst),.start(start),.done(done),.busy(busy),
        .in_we(in_we),.in_addr(in_addr),.in_data(in_data),.claim(claim),.tau(tau),
        .argmax(argmax),.accept(accept),.s_claim(s_claim),.s_best(s_best),
        .p_we(p_we),.p_sel(p_sel),.p_addr(p_addr),.p_data(p_data));
    always #5 clk=~clk;

    reg [31:0] params [0:NPAR-1];
    reg [31:0] xs [0:NMAX*NX-1];
    reg [31:0] tauh [0:0];
    reg [17:0] dL2 [0:64*590-1];
    reg [31:0] dz  [0:63];
    integer cnt [0:19];
    integer fd, rc, n, N, i, sel, off, nbad, nmis, ngen, cyc0, cyc;
    integer lab, garg, gsb, gsc, gacc;

    initial begin
        cnt[0]=2363; cnt[1]=2363; cnt[2]=112; cnt[3]=16; cnt[4]=16; cnt[5]=16; cnt[6]=2560; cnt[7]=32;
        cnt[8]=32; cnt[9]=32; cnt[10]=10240; cnt[11]=64; cnt[12]=64; cnt[13]=64; cnt[14]=131072;
        cnt[15]=64; cnt[16]=64; cnt[17]=64; cnt[18]=1856; cnt[19]=4;
        if (!$value$plusargs("N=%d", N)) N = 2;
        if (N > NMAX) N = NMAX;
        $readmemh({`HEXDIR, "hex_engine/params.hex"}, params);
        $readmemh({`HEXDIR, "hex_deploy/test_x.hex"}, xs);
        $readmemh({`HEXDIR, "hex_deploy/tau.hex"}, tauh);
        $readmemh({`HEXDIR, "hex_engine/dump_psd0_L2.hex"}, dL2);
        $readmemh({`HEXDIR, "hex_engine/dump_psd0_z.hex"}, dz);
        tau = tauh[0];
        fd = $fopen({`HEXDIR, "hex_engine/golden.txt"}, "r");
        rst=1; repeat(3) @(negedge clk); rst=0;

        off = 0;
        for (sel=0; sel<20; sel=sel+1) begin
            for (i=0; i<cnt[sel]; i=i+1) begin
                @(negedge clk); p_we=1; p_sel=sel; p_addr=i; p_data=params[off+i];
            end
            off = off + cnt[sel];
        end
        @(negedge clk) p_we=0;
        $display("params loaded: %0d words, tau=%f", off, $itor(tau)/65536.0);

        nbad=0; nmis=0; ngen=0;
        for (n=0; n<N; n=n+1) begin
            rc = $fscanf(fd, "%d %d %d %d %d\n", lab, garg, gsb, gsc, gacc);
            for (i=0; i<NX; i=i+1) begin @(negedge clk); in_we=1; in_addr=i; in_data=xs[n*NX+i]; end
            @(negedge clk) in_we=0; claim=lab;
            @(negedge clk) start=1; cyc0=$time/10; @(negedge clk) start=0;
            wait(done); @(negedge clk); cyc=$time/10-cyc0;
            if (n==0) begin
                nmis=0;
                for (i=0; i<64*590; i=i+1) if (dut.u_bufA.mem[i] !== dL2[i]) begin
                    if (nmis<5) $display("  GN3 out mismatch @%0d dut=%h gold=%h", i, dut.u_bufA.mem[i], dL2[i]);
                    nmis=nmis+1; end
                $display("  PSD0 GN3-out bit mismatches: %0d / %0d", nmis, 64*590);
                nmis=0;
                for (i=0; i<64; i=i+1) if (dut.u_l2.ymem[i] !== dz[i]) nmis=nmis+1;
                $display("  PSD0 z bit mismatches: %0d / 64", nmis);
                $display("  cycles per authentication: %0d", cyc);
            end
            ngen = ngen + accept;
            if (argmax!==garg[4:0] || s_best!==gsb || s_claim!==gsc || accept!==gacc[0]) begin
                nbad=nbad+1;
                $display("[%0d] MISMATCH argmax %0d/%0d s_best %0d/%0d s_claim %0d/%0d accept %0d/%0d",
                         n, argmax, garg, s_best, gsb, s_claim, gsc, accept, gacc);
            end else
                $display("[%0d] ok label=%0d argmax=%0d s_best=%0d accept=%0d", n, lab, argmax, s_best, accept);
        end
        $display("==== %0d PSD: bit-exact mismatch=%0d, genuine accept=%0d/%0d ====", N, nbad, ngen, N);
        if (nbad==0) $display("NSPUF ENGINE BIT-EXACT PASS"); else $display("NSPUF ENGINE BIT-EXACT FAIL");
        $finish;
    end
endmodule
