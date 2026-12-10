`timescale 1ns/1ps
//============================================================================
// layernorm_mp : layernorm with synthesizable memory-port interface
//   Same layer normalization math as layernorm.v (Q16.16, two-pass mean/var,
//   rsqrt instance for 1/sqrt(var+eps), affine gamma/beta). The ONLY change
//   vs layernorm.v is the memory access path: internal reg arrays are
//   loaded/read through ports instead of via testbench hierarchical
//   references, so the block is synthesizable and can be integrated into a
//   top module. The compute FSM is byte-for-byte identical to layernorm.v.
//
//   Write ports (top loads, synchronous on clk):
//     in_we/in_addr/in_data  -> xmem[D]      (input features)
//     g_we /g_addr /g_data   -> gammamem[D]  (per-element scale)
//     bt_we/bt_addr/bt_data  -> betamem[D]   (per-element shift)
//   Read port (top reads, combinational):
//     out_addr               -> out_data = ymem[out_addr]
//
//   IO : clk, rst(sync), start(1-cyc pulse), done(1 when ymem valid)
//   NOTE: rsqrt.v must be in the compile filelist (instantiated below).
//============================================================================
module layernorm_mp #(
    parameter integer D    = 4,
    parameter integer W    = 32,
    parameter integer FRAC = 16,
    parameter integer EPS  = 1,  // epsilon in Q16.16 (default ~1.5e-5, 1 LSB)
    parameter integer USE_INIT = 0,      // [2026-11-10] 1: gamma/beta 를 INIT_DIR hex 로 초기화
    parameter         INIT_DIR = "none"
) (
    input  wire                clk,
    input  wire                rst,    // synchronous reset
    input  wire                start,  // 1-clock start pulse
    output reg                 done,
    // input feature memory write port (top loads)
    input  wire                in_we,
    input  wire [19:0]         in_addr,
    input  wire signed [W-1:0] in_data,
    // gamma memory write port
    input  wire                g_we,
    input  wire [19:0]         g_addr,
    input  wire signed [W-1:0] g_data,
    // beta memory write port
    input  wire                bt_we,
    input  wire [19:0]         bt_addr,
    input  wire signed [W-1:0] bt_data,
    // output feature memory read port (top reads)
    input  wire [19:0]         out_addr,
    output wire signed [W-1:0] out_data
);

    localparam signed [63:0] RND = (64'sd1 <<< (FRAC-1)); // rounding half-LSB

    // ---- data memories (loaded/read via ports) ----
    reg signed [W-1:0] xmem     [0:D-1];
    reg signed [W-1:0] gammamem [0:D-1];
    reg signed [W-1:0] betamem  [0:D-1];
    generate if (USE_INIT != 0) begin : INI
        initial begin
            $readmemh({INIT_DIR, "ln_g.hex"}, gammamem);
            $readmemh({INIT_DIR, "ln_b.hex"}, betamem);
        end
    end endgenerate
    reg signed [W-1:0] ymem     [0:D-1];

    // ---- memory write ports (synchronous) ----
    always @(posedge clk) begin
        if (in_we) xmem[in_addr]    <= in_data;
        if (g_we)  gammamem[g_addr] <= g_data;
        if (bt_we) betamem[bt_addr] <= bt_data;
    end

    // ---- output memory read port (combinational) ----
    assign out_data = ymem[out_addr];

    // ---- rsqrt instance ----
    reg                rs_start;
    reg  signed [W-1:0] rs_v;
    wire signed [W-1:0] rs_y;
    wire               rs_done;

    rsqrt #(.W(W), .FRAC(FRAC), .ITERS(8)) u_rsqrt (
        .clk(clk), .rst(rst), .start(rs_start), .v(rs_v),
        .y(rs_y), .done(rs_done)
    );

    // ---- FSM ----
    localparam S_IDLE     = 4'd0,
               S_MEAN_ACC = 4'd1,
               S_MEAN_DIV = 4'd2,
               S_VAR_ACC  = 4'd3,
               S_VAR_DIV  = 4'd4,
               S_RS_START = 4'd5,
               S_RS_WAIT  = 4'd6,
               S_WRITE    = 4'd7,
               S_DONE     = 4'd8;

    reg [3:0]         state;
    integer           i;
    reg signed [63:0] acc;     // mean accumulator (Q16.16)
    reg signed [63:0] vacc;    // variance accumulator (Q*.32)
    reg signed [W-1:0] mean;   // mean (Q16.16)
    reg signed [W-1:0] inv;    // 1/sqrt(var+eps) (Q16.16)

    // combinational temporaries (blocking use inside states)
    reg signed [63:0] diff;    // x[i]-mean (sign-extended Q16.16)
    reg signed [63:0] tmp;     // (x[i]-mean)*inv in Q16.16
    reg signed [63:0] yacc;    // per-output accumulator (Q*.32)

    always @(posedge clk) begin
        if (rst) begin
            state    <= S_IDLE;
            done     <= 1'b0;
            rs_start <= 1'b0;
            i        <= 0;
            acc      <= 64'sd0;
            vacc     <= 64'sd0;
        end else begin
            case (state)
                S_IDLE: begin
                    done     <= 1'b0;
                    rs_start <= 1'b0;
                    if (start) begin
                        i     <= 0;
                        acc   <= 64'sd0;
                        state <= S_MEAN_ACC;
                    end
                end

                // ---- sum_i x[i]  (Q16.16, no products so no rescale) ----
                S_MEAN_ACC: begin
                    acc <= acc + $signed(xmem[i]);
                    if (i == D-1) begin
                        i     <= 0;
                        state <= S_MEAN_DIV;
                    end else begin
                        i <= i + 1;
                    end
                end

                // ---- mean = sum / D  (Q16.16) ----
                S_MEAN_DIV: begin
                    mean  <= acc / D;
                    i     <= 0;
                    vacc  <= 64'sd0;
                    state <= S_VAR_ACC;
                end

                // ---- sum_i (x[i]-mean)^2  (Q*.32) ----
                S_VAR_ACC: begin
                    diff = $signed(xmem[i]) - $signed(mean); // Q16.16
                    vacc <= vacc + diff * diff;              // Q*.32
                    if (i == D-1) begin
                        state <= S_VAR_DIV;
                    end else begin
                        i <= i + 1;
                    end
                end

                // ---- var = vacc/D (Q*.32) -> Q16.16, add eps, launch rsqrt ----
                S_VAR_DIV: begin
                    rs_v     <= (((vacc / D) + RND) >>> FRAC) + EPS;
                    rs_start <= 1'b1;
                    state    <= S_RS_START;
                end

                S_RS_START: begin
                    // hold start one cycle so rsqrt samples it, then drop
                    rs_start <= 1'b0;
                    state    <= S_RS_WAIT;
                end

                S_RS_WAIT: begin
                    rs_start <= 1'b0;
                    if (rs_done) begin
                        inv   <= rs_y;
                        i     <= 0;
                        state <= S_WRITE;
                    end
                end

                // ---- y[i] = (x[i]-mean)*inv*gamma[i] + beta[i] ----
                S_WRITE: begin
                    diff    = $signed(xmem[i]) - $signed(mean);        // Q16.16
                    tmp     = (diff * $signed(inv) + RND) >>> FRAC;     // Q16.16
                    yacc    = ($signed(betamem[i]) <<< FRAC)
                              + tmp * $signed(gammamem[i]);             // Q*.32
                    ymem[i] <= (yacc + RND) >>> FRAC;                   // Q16.16
                    if (i == D-1) begin
                        state <= S_DONE;
                    end else begin
                        i <= i + 1;
                    end
                end

                S_DONE: begin
                    done  <= 1'b1;
                    state <= S_IDLE;
                end

                default: state <= S_IDLE;
            endcase
        end
    end

endmodule
