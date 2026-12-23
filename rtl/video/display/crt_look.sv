// Makes a scaled picture look like that of a tube monitor: a bright line for each source row,
// wider if it is bright, vertical stripes in the three colours, and soft edges.
//
// It works on output pixels, so it does not matter how the picture was scaled. How dark and
// how bright it is only depends on the gains, which crt.py calculates.
module crt_look (
    input  wire write_clk, write,       // Change the gains, see crt_pkg.sv
    input  wire [4:0] write_address,
    input  wire [15:0] write_data,

    input  wire clk,
    input  wire enabled,
    input  wire lines,                  // Lines and soft edges. Rows need about 3 output lines for that.
    input  wire [2:0] y_middle,         // Position of the output line in the source row, in eighths
    input  wire first,                  // With the first pixel of each line on the screen
    input  wire [23:0] rgb_in,          // Black outside of the picture
    output logic [23:0] rgb             // STAGES cycles later
);
    localparam int STAGES = 7;
    wire blur = enabled && lines;

    // Each average has the choice of two equal pixels, to leave them as they are.
    function automatic logic [23:0] average(input logic [23:0] a, b);
        for (int c = 0; c < 24; c += 8) average[c +: 8] = 8'((9'(a[c +: 8]) + b[c +: 8]) >> 1);
    endfunction
    function automatic logic [2:0] larger(input logic [2:0] a, b);
        return a > b ? a : b;
    endfunction

    logic [23:0] last, soft1, soft2, soft3, softened, delayed4, delayed5;
    logic [2:0] first_delay, stripe;            // One bit for the colour that is bright here
    logic [2:0] level;
    logic [7:0] gain [3];
    (* use_dsp = "yes" *) logic [15:0] product [3];

    // Without lines, one place with about the average gain is used for all.
    (* ram_style = "distributed" *) logic [15:0] gains [32] = crt_pkg::GAINS;
    always_ff @(posedge write_clk) if (write) gains[write_address] <= write_data;
    wire [1:0] distance = !lines ? 2'd2 : y_middle[2] ? y_middle[1:0] : ~y_middle[1:0];
    wire [7:0] other_gain, own_gain;
    assign {other_gain, own_gain} = gains[{distance, level}];

    always_ff @(posedge clk) begin
        // Over 4 pixels, from two before to one after
        last <= rgb_in;
        soft1 <= average(rgb_in, blur ? last : rgb_in);
        {soft3, soft2} <= {soft2, soft1};
        softened <= average(blur ? soft1 : soft2, blur ? soft3 : soft2);

        delayed4 <= softened;
        level <= larger(larger(softened[23:21], softened[15:13]), softened[7:5]);
        if (!lines) level <= 3'd5;
        first_delay <= {first_delay[1:0], first};
        stripe <= first_delay[2] ? 3'b100 : {stripe[0], stripe[2:1]};

        delayed5 <= delayed4;
        for (int c = 0; c < 3; c++) begin
            gain[c] <= stripe[c] ? own_gain : other_gain;
            if (!enabled) gain[c] <= 8'd128;
            product[c] <= delayed5[8*c +: 8] * gain[c];
            rgb[8*c +: 8] <= product[c][15] ? 8'hff : product[c][14:7];
        end
    end
endmodule
