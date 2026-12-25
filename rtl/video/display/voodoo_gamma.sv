// The Voodoo's colour table: 33 entries for each colour. The upper 5 bits of
// a colour pick two neighbours, the lower 3 the place between them.
module voodoo_gamma (
    input  wire write_clk, write,
    input  wire [5:0] write_address,    // 0 to 32, others do nothing
    input  wire [23:0] write_data,

    input  wire clk,
    input  wire enabled,
    input  wire [23:0] rgb_in,
    input  wire [23:0] plain,           // The same colour 4 cycles later, for enabled = 0
    output logic [23:0] rgb             // 5 cycles later
);
    // Entry i is the lower neighbour of place i and the upper one of place i - 1.
    function automatic logic [31:0][7:0] ramp(input int first);
        for (int i = 0; i < 32; i++) ramp[i] = i + first == 32 ? 8'hff : 8'(8 * (i + first));
    endfunction
    localparam logic [31:0][7:0] LOWER = ramp(0), UPPER = ramp(1);
    wire [4:0] place_above = write_address[4:0] - 1'b1;

    for (genvar c = 0; c < 3; c++) begin : color
        (* ram_style = "distributed" *) logic [7:0] lower_table [32];
        (* ram_style = "distributed" *) logic [7:0] upper_table [32];
        initial for (int i = 0; i < 32; i++) begin
            lower_table[i] = LOWER[i];
            upper_table[i] = UPPER[i];
        end
        always_ff @(posedge write_clk) if (write) begin
            if (!write_address[5]) lower_table[write_address[4:0]] <= write_data[8*c +: 8];
            if (write_address != 0 && write_address <= 32) upper_table[place_above] <= write_data[8*c +: 8];
        end

        wire [4:0] place = rgb_in[8*c+3 +: 5];
        logic [7:0] lower1, lower2, lower3, upper1;
        logic [2:0] part1, part2;
        logic signed [8:0] step2;
        logic signed [10:0] some3;              // One and two eighths of the step
        logic signed [10:0] rest3;              // Four eighths
        logic signed [11:0] sum4;
        logic [7:0] lower4;
        always_ff @(posedge clk) begin
            lower1 <= lower_table[place];
            upper1 <= upper_table[place];
            part1 <= rgb_in[8*c +: 3];
            step2 <= signed'({1'b0, upper1}) - signed'({1'b0, lower1});
            {lower2, part2} <= {lower1, part1};
            some3 <= (part2[0] ? 11'(step2) : 11'sd0) + (part2[1] ? 11'(step2) <<< 1 : 11'sd0);
            rest3 <= part2[2] ? 11'(step2) <<< 2 : 11'sd0;
            lower3 <= lower2;
            sum4 <= 12'(some3) + 12'(rest3);
            lower4 <= lower3;
            rgb[8*c +: 8] <= enabled ? 8'(12'({1'b0, lower4}) + (sum4 >>> 3)) : plain[8*c +: 8];
        end
    end
endmodule
