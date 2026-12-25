// The NCC tables (narrow channel compression) of the texture units, and the
// 256 colours that each stands for: Y + I + Q, three clocks after `index`.
module voodoo_ncc #(
    parameter bit TWO_TMUS = 0
) (
    input  wire clk,
    input  wire [1:0] we,                  // units
    input  wire [4:0] addr,                // nccTable0 has 0-11, nccTable1 12-23
    input  wire [31:0] data,
    input  wire unit, table_n,
    input  wire [7:0] index,               // YYYYIIQQ
    output logic [31:0] color
);
    wire second = addr >= 5'd12;
    wire [3:0] entry = second ? 4'(addr - 5'd12) : addr[3:0];
    logic [1:0] y_byte;
    logic unit1;
    wire [1:0][31:0] y;
    wire [1:0][26:0] i, q;
    for (genvar u = 0; u < 2; u++) begin : units
        if (u == 0 || TWO_TMUS) begin : there
            g3d_table #(.W(32), .DEPTH(8)) ys (.clk, .we(we[u] && entry[3:2] == 2'd0), .wa({second, entry[1:0]}), .d(data), .ra({table_n, index[7:6]}), .q(y[u]));
            g3d_table #(.W(27), .DEPTH(8)) is (.clk, .we(we[u] && entry[3:2] == 2'd1), .wa({second, entry[1:0]}), .d(data[26:0]), .ra({table_n, index[3:2]}), .q(i[u]));
            g3d_table #(.W(27), .DEPTH(8)) qs (.clk, .we(we[u] && entry[3:2] == 2'd2), .wa({second, entry[1:0]}), .d(data[26:0]), .ra({table_n, index[1:0]}), .q(q[u]));
        end else assign {y[u], i[u], q[u]} = '0;
    end
    logic [7:0] y1;
    logic [2:0][8:0] i1, q1;
    logic [2:0][10:0] sum2;
    always_ff @(posedge clk) begin
        y1 <= y[unit][8*index[5:4] +: 8];
        {i1, q1} <= {i[unit], q[unit]};
        for (int c = 0; c < 3; c++) begin
            sum2[c] <= 11'(y1) + 11'(signed'(i1[c])) + 11'(signed'(q1[c]));
            color[8*c +: 8] <= sum2[c][10] ? 8'h00 : sum2[c][9:8] != 0 ? 8'hff : sum2[c][7:0];
        end
        color[31:24] <= 8'hff;
    end
endmodule
