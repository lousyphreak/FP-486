// Takes one bit from another clock domain.
module display_sync (
    input  wire clk, in,
    output wire out
);
    (* ASYNC_REG = "TRUE" *) logic [1:0] bits = '0;
    always_ff @(posedge clk) bits <= {bits[0], in};
    assign out = bits[1];
endmodule

module display_delay #(
    parameter int WIDTH = 1, CYCLES = 1
) (
    input  wire clk,
    input  wire [WIDTH-1:0] in,
    output wire [WIDTH-1:0] out
);
    logic [WIDTH-1:0] values [CYCLES];
    always_ff @(posedge clk) begin
        values[0] <= in;
        for (int i = 1; i < CYCLES; i++) values[i] <= values[i-1];
    end
    assign out = values[CYCLES-1];
endmodule
