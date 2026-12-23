// Mixes each output pixel from the source pixel it lies in and three neighbours of it, for
// sharp bilinear scaling or hq4x.
//
// Sharp bilinear only blends output pixels that lie in more than one source pixel, so whole
// steps stay exact. hq4x (by Maxim Stepin) compares each source pixel with its neighbours, and
// divides it into 4x4 parts with smoothed edges. The nearest part is used, so other scales
// need no second step.
module pixel_filter #(
    parameter bit WITH_HQ4X = 1
) (
    input  wire clk,
    // Source pixels, from the row above, the row itself and the row below. A step moves
    // next_column on to the left, and changes next_column at the same time. For hq4x, it is two
    // pixels to the right of the centre, steps must be at least 4 cycles apart, and rgb takes
    // 4 cycles longer. Otherwise, it is three pixels to the right.
    input  wire step,
    input  wire [2:0][23:0] next_column,

    // For the current centre
    input  wire direct,                 // Use the lowest pixel of next_column instead
    input  wire use_hq4x,               // Changes only between frames
    input  wire [2:0] x_part,           // As from view_scan.sv, centered for hq4x
    input  wire [2:0] y_part,           // Changes only between lines
    input  wire visible,                // One cycle before rgb. If not, that is black.
    output logic [23:0] rgb             // 3 or 7 cycles after the centre and its position
);
    import scaler_pkg::*;
    wire hq4x_on = WITH_HQ4X && use_hq4x;

    // For hq4x, the pixels move 4 cycles later, to be there at the same time as the results of
    // the comparisons. Until then, newest is still the column next to next_column.
    logic [3:0] step_delay, right_delay;
    always_ff @(posedge clk) begin
        step_delay <= {step_delay[2:0], step};
        right_delay <= {right_delay[2:0], x_part[2]};
    end
    wire move = hq4x_on ? step_delay[3] : step;

    // Sharp bilinear shares pixels with the right and the lower neighbour. For hq4x, the four
    // quarters of a source pixel are mirrored.
    wire at_right = !hq4x_on || right_delay[3];
    wire at_bottom = !hq4x_on || y_part[2];
    logic [2:0][23:0] newest;
    logic [1:0][23:0] left, centre, right;      // The row itself, and the neighbour above or below
    logic [3:0][23:0] pixels;
    logic [7:0] hq4x_picks, picks;
    always_ff @(posedge clk) begin
        if (move) {left, centre, right, newest} <= {centre, right, newest[1], newest[at_bottom ? 2 : 0], next_column};
        pixels <= {at_right ? right[1] : left[1], centre[0], at_right ? right[0] : left[0],
                   direct ? next_column[2] : centre[1]};
        picks <= hq4x_on ? hq4x_picks : SHARP[{y_part, x_part}];
        if (direct) picks <= '0;
    end

    if (WITH_HQ4X) begin : hq4x
        // The comparisons for a centre are all between pixels next to each other. So only 7 are
        // new with each column, two per cycle. The others move along with the columns.
        logic [1:0] count, count1;
        logic [23:0] first [2], second [2];
        logic [1:0] differ;
        always_comb begin
            first = '{newest[1], next_column[1]};
            second[0] = count[1] ? next_column[2] : next_column[count[0]];
            case (count)
                0: second[1] = newest[0];
                1: second[1] = newest[2];
                2: second[1] = next_column[0];
                default: second[1] = next_column[2];
            endcase
        end
        // Five bits of each colour are enough: more do not get closer to the original.
        for (genvar i = 0; i < 2; i++) begin : comparison
            logic signed [5:0] red, green, blue;
            always_ff @(posedge clk) begin
                red <= {1'b0, first[i][23:19]} - {1'b0, second[i][23:19]};
                green <= {1'b0, first[i][15:11]} - {1'b0, second[i][15:11]};
                blue <= {1'b0, first[i][7:3]} - {1'b0, second[i][7:3]};
            end
            wire signed [6:0] sum = red + blue, u = red - blue;
            wire signed [7:0] y = sum + green, v = (green <<< 1) - sum;
            assign differ[i] = y >= 24 || y <= -24 || u >= 4 || u <= -4 || v >= 6 || v <= -6;
        end
        // Of a column with the one to its left
        typedef struct packed {
            logic middle_bottom, top_middle;                    // Within the column
            logic from_bottom, from_top;                        // To the middle of the column
            logic to_bottom, to_middle, to_top;                 // From the middle of the left one
        } edges_t;
        edges_t next_edges, right_edges, centre_edges;
        // The neighbours that differ from the centre, from the bottom right to the top left
        wire [7:0] around = {right_edges.to_bottom, centre_edges.middle_bottom, centre_edges.from_bottom,
                             right_edges.to_middle, centre_edges.to_middle,
                             right_edges.to_top, centre_edges.top_middle, centre_edges.from_top};
        wire right_half = right_delay[1];
        wire [7:0] mirrored = !right_half ? around :
            {around[5], around[6], around[7], around[3], around[4], around[0], around[1], around[2]};
        // Neighbours that touch the same corner of the centre: {bottom, right}
        wire [3:0] corners = {right_edges.from_bottom, centre_edges.to_bottom, right_edges.from_top, centre_edges.to_top};
        logic x_inner [2];                      // In the inner half of the quarter
        logic [9:0] address;
        logic [2:0] pairs, pairs1;
        (* rom_style = "block" *) logic [17:0] rules [1024];
        initial rules = HQ4X;
        logic [17:0] rule;
        always_ff @(posedge clk) begin
            count <= step ? '0 : count == 3 ? count : count + 1'b1;
            count1 <= count;
            case (count1)
                0: {next_edges.from_top, next_edges.to_top} <= differ;
                1: {next_edges.from_bottom, next_edges.to_middle} <= differ;
                2: {next_edges.top_middle, next_edges.to_bottom} <= differ;
                default: next_edges.middle_bottom <= differ[1];
            endcase
            if (step_delay[1]) {centre_edges, right_edges} <= {right_edges, next_edges};

            x_inner <= '{x_part[2] ^ x_part[1], x_inner[0]};
            address <= {at_bottom ? {mirrored[2:0], mirrored[4:3], mirrored[7:5]} : mirrored,
                        y_part[2] ^ y_part[1], x_inner[1]};
            pairs <= {corners[{at_bottom, right_half}], corners[{!at_bottom, right_half}],
                      corners[{at_bottom, !right_half}]};
            rule <= rules[address];
            pairs1 <= pairs;
        end
        assign hq4x_picks = pairs1[rule[17:16]] ? rule[15:8] : rule[7:0];
    end else
        assign hq4x_picks = '0;

    logic [23:0] part [4];                      // Shares of 1, 1, 2 and 4 eighths
    always_ff @(posedge clk) begin
        for (int i = 0; i < 4; i++) part[i] <= pixels[picks[2*i +: 2]];
        for (int c = 0; c < 24; c += 8)
            rgb[c +: 8] <= 8'(({1'b0, part[3][c +: 8], 2'b0} + {part[2][c +: 8], 1'b0} + part[1][c +: 8] + part[0][c +: 8]) >> 3);
        if (!visible) rgb <= '0;
    end
endmodule
