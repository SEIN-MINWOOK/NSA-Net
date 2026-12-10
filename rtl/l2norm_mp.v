`timescale 1ns/1ps
//============================================================================
// l2norm_mp : vector L2 normalization with synthesizable memory-port interface
//   Same unit-vectorization math as l2norm.v (Q16.16, embedded rsqrt instance,
//   identical FSM). The ONLY change vs l2norm.v is the memory access path:
//   internal reg arrays are loaded/read through ports instead of via testbench
//   hierarchical references, so the block is synthesizable and can be
//   integrated into a top module.
//
//     y[i] = x[i] * rsqrt( sum_j x[j]^2 + eps_small )
//
//   Write port (top loads, synchronous on clk):
//     in_we/in_addr/in_data  -> xmem[D]   (input vector x)
//   Read port (top reads, combinational):
//     out_addr               -> out_data = ymem[out_addr]
//
//   IO : clk, rst(sync), start(1-cyc pulse), done(1 when ymem valid)
//   Note : instantiates rsqrt.v for the reciprocal square root.
//============================================================================
module l2norm_mp #(
    parameter integer        W    = 32,                 // data width
    parameter integer        FRAC = 16,                 // fractional bits (Q16.16)
    parameter integer        D    = 4,                  // vector dimension
    parameter signed [31:0]  EPS  = 32'sd1              // eps_small in Q16.16 (~1.5e-5)
)(
    input  wire                 clk,
    input  wire                 rst,                    // synchronous reset
    input  wire                 start,                  // 1-cycle start pulse
    output reg                  done,                   // high when ymem valid
    // input vector memory write port (top loads)
    input  wire                 in_we,
    input  wire [19:0]          in_addr,
    input  wire signed [W-1:0]  in_data,
    // output vector memory read port (top reads)
    input  wire [19:0]          out_addr,
    output wire signed [W-1:0]  out_data
);

    // rounding half-LSB for Q*.32 -> Q16.16 reconversion
    localparam signed [63:0] RND = 64'sd1 <<< (FRAC-1);

    // ---- internal memories (loaded/read via ports) ----
    reg signed [W-1:0] xmem [0:D-1];    // input  vector x[D]  (Q16.16)
    reg signed [W-1:0] ymem [0:D-1];    // output vector y[D]  (Q16.16)

    // ---- memory write port (synchronous) ----
    always @(posedge clk) begin
        if (in_we) xmem[in_addr] <= in_data;
    end

    // ---- output memory read port (combinational) ----
    assign out_data = ymem[out_addr];

    // ---- datapath registers ----
    reg signed [63:0]  acc;             // running sum of squares (Q*.32)
    reg signed [63:0]  acc_full;        // acc incl. last term
    reg signed [63:0]  ssq;             // sum of squares (Q16.16)
    reg signed [W-1:0] inv;             // 1/sqrt(ssq+eps) (Q16.16)
    integer            ii;              // element counter

    // ---- rsqrt instance wiring ----
    reg  signed [W-1:0] rs_v;           // input to rsqrt (Q16.16)
    reg                 rs_start;
    wire signed [W-1:0] rs_y;
    wire                rs_done;

    rsqrt #(.W(W), .FRAC(FRAC), .ITERS(8)) u_rsqrt (
        .clk(clk), .rst(rst), .start(rs_start),
        .v(rs_v), .y(rs_y), .done(rs_done)
    );

    // ---- FSM ----
    localparam S_IDLE  = 3'd0,
               S_SUMSQ = 3'd1,
               S_WAIT  = 3'd2,
               S_SCALE = 3'd3,
               S_DONE  = 3'd4;
    reg [2:0] state;

    always @(posedge clk) begin
        if (rst) begin
            state    <= S_IDLE;
            done     <= 1'b0;
            rs_start <= 1'b0;
            acc      <= 64'sd0;
            ii       <= 0;
            inv      <= {W{1'b0}};
        end else begin
            case (state)
                //---------------------------------------------
                S_IDLE: begin
                    done     <= 1'b0;
                    rs_start <= 1'b0;
                    if (start) begin
                        ii    <= 0;
                        acc   <= 64'sd0;
                        state <= S_SUMSQ;
                    end
                end

                //---------------------------------------------
                // one square-accumulate per cycle: acc += x[ii]^2
                S_SUMSQ: begin
                    if (ii == D-1) begin
                        // include the final term, rescale Q*.32 -> Q16.16
                        acc_full = acc + (xmem[ii] * xmem[ii]);
                        ssq      = (acc_full + RND) >>> FRAC;
                        rs_v     <= ssq[W-1:0] + EPS;   // add eps_small
                        rs_start <= 1'b1;               // launch rsqrt (1-cyc)
                        state    <= S_WAIT;
                    end else begin
                        acc <= acc + (xmem[ii] * xmem[ii]);
                        ii  <= ii + 1;
                    end
                end

                //---------------------------------------------
                // wait for rsqrt to finish, latch inverse-norm
                S_WAIT: begin
                    rs_start <= 1'b0;                   // single-cycle pulse
                    if (rs_done) begin
                        inv   <= rs_y;
                        ii    <= 0;
                        state <= S_SCALE;
                    end
                end

                //---------------------------------------------
                // scale each element: y[i] = x[i]*inv (Q16.16 rescale)
                S_SCALE: begin
                    ymem[ii] <= (($signed(xmem[ii]) * $signed(inv)) + RND) >>> FRAC;
                    if (ii == D-1) begin
                        state <= S_DONE;
                    end else begin
                        ii <= ii + 1;
                    end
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
