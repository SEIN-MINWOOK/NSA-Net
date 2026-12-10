// seqdiv.v — 순차 나눗셈 (restoring, 64 사이클). quot = trunc(dividend / divisor)  (Verilog '/' 와 동일, 0방향 절삭)
//   dividend: signed 64b, divisor: unsigned 16b (>0). 곱셈기 없음.
`timescale 1ns/1ps
module seqdiv (
    input  wire               clk,
    input  wire               rst,
    input  wire               start,
    input  wire signed [63:0] dividend,
    input  wire [15:0]        divisor,
    output reg  signed [63:0] quot,
    output reg                done
);
    reg [63:0] mag; reg [15:0] rem; reg [15:0] dv; reg neg; reg [6:0] cnt; reg run;
    wire [16:0] rs  = {rem, mag[63]};
    wire        ge  = (rs >= {1'b0, dv});
    wire [16:0] rsn = ge ? (rs - {1'b0, dv}) : rs;
    always @(posedge clk) begin
        if (rst) begin run <= 0; done <= 0; quot <= 0; cnt <= 0; end
        else begin
            done <= 0;
            if (start) begin
                neg <= dividend[63];
                mag <= dividend[63] ? -dividend : dividend;
                dv  <= divisor; rem <= 0; cnt <= 7'd64; run <= 1;
            end else if (run) begin
                rem <= rsn[15:0];
                mag <= {mag[62:0], ge};
                cnt <= cnt - 1;
                if (cnt == 7'd1) begin
                    run  <= 0; done <= 1;
                    quot <= neg ? -$signed({mag[62:0], ge}) : $signed({mag[62:0], ge});
                end
            end
        end
    end
endmodule
