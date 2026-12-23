// Steps through a scaled picture along with the raster of the video output.
//
// This knows nothing about picture formats. The display around it keeps the source
// position, and gets told when to move it:
//
//   frame_start   Take new settings now, including raster. There is one line of time for that
//                 before the one in which row_first can come.
//   row_first     Go to the first source row.
//   row_step      Go to the next source row. Several of these may come in a row.
//   row_change    The row reached is needed for the next line, so start reading it.
//   line_start    The next line begins. If row_shown is also high, it displays that row,
//                 which must be ready. The row can be a repetition of the last one.
//
// For the pixels of each line:
//
//   pixel_soon    PRIME cycles before pixel_first, to read some source pixels ahead.
//   pixel_first   Go to the first source pixel.
//   advance       Otherwise, move by this many pixels, 0 to 8.
//   inside_view   The position after these moves belongs to a visible pixel.
//
// For filters, there is also the position within the source pixel, in eighths. If centered
// is set, x_part and y_part tell where the middle of the output pixel is. If not, they are
// the share of the output pixel that lies in the next source pixel, as it starts where the
// source position says. y_middle always tells where the middle of the line is.
// x_part comes 3 cycles after the position it belongs to. y_part and y_middle change one
// cycle after line_start.
//
// The signals run ahead of cx and cy to make up for the display's pipeline. The position
// changes one cycle after pixel_first. If that register and the ones up to the colour
// output are N stages, LEAD = N gives the colour one cycle after its cx and cy, as
// hdmi.sv takes it, and LEAD = N + 1 gives it in the same cycle. The horizontal blanking
// must be longer than LEAD + PRIME. If centered is set, there can be up to 4 more stages,
// as given with MORE_LEAD.
module view_scan
    import view_pkg::raster_t;
#(
    parameter int LEAD = 3, PRIME = 1, MORE_LEAD = 0
) (
    input  wire pixel_clk, pixel_reset,
    input  wire [12:0] cx, h_total,
    input  wire [11:0] cy, v_total,
    input  wire raster_t raster,                // Changes only while enabled is low
    input  wire centered,
    input  wire enabled,

    output wire frame_start,
    output wire line_start,
    output wire row_first, row_step, row_change, row_shown,
    output logic [2:0] y_part, y_middle,
    output wire pixel_soon, pixel_first,
    output wire inside_view,
    output wire [3:0] advance,
    output wire [2:0] x_part
);
    logic [12:0] x, wrap_x;
    logic [11:0] y, last_y, frame_y;
    logic late;
    wire [5:0] lead = late ? 6'(LEAD + PRIME + MORE_LEAD) : 6'(LEAD + PRIME);
    always_ff @(posedge pixel_clk) begin
        wrap_x <= h_total - lead;
        last_y <= v_total - 1'b1;
        frame_y <= v_total - 12'd3;
        x <= cx >= wrap_x ? cx - wrap_x : cx + lead;
        y <= cx < wrap_x ? cy : cy == last_y ? 12'd0 : cy + 1'b1;
    end

    // Lines. The row for a line is worked out at the start of the line above it.

    logic visible, next_visible, stepping;
    logic [3:0] steps;
    logic signed [12:0] y_rest;                 // Position within the row, minus raster.height
    wire signed [12:0] y_past = y_rest + 13'(raster.y_rest);
    wire y_wraps = !y_past[12];
    wire signed [12:0] y_start = row_first ? (centered ? 13'(raster.y_rest >> 1) : '0) : y_past;
    assign line_start = x == 0;
    assign frame_start = line_start && y == frame_y;
    assign row_first = line_start && y == raster.before_top && enabled;
    assign row_shown = line_start && next_visible;
    assign row_step = stepping && steps != 0;
    assign row_change = stepping && steps == 0;
    always_ff @(posedge pixel_clk) begin
        if (row_step) steps <= steps - 1'b1;
        if (row_change) stepping <= 1'b0;
        if (line_start) begin
            visible <= next_visible;
            y_rest <= y_start - (row_first || y_wraps ? 13'(raster.height) : '0);
            if (row_first) begin
                next_visible <= 1'b1;
                steps <= '0;
                stepping <= 1'b1;
            end else if (y == raster.last_line)
                next_visible <= 1'b0;
            else if (next_visible) begin
                steps <= raster.y_step + 4'(y_wraps);
                stepping <= y_wraps || raster.y_step != 0;
            end
        end
        if (pixel_reset) begin
            visible <= 1'b0;
            next_visible <= 1'b0;
            stepping <= 1'b0;
        end
    end

    // Pixels

    logic inside_x;
    logic [PRIME-1:0] left_delay, right_delay;
    logic signed [13:0] x_rest;                 // Like y_rest
    wire signed [13:0] x_past = x_rest + 14'(raster.x_rest);
    wire x_wraps = !x_past[13];
    wire signed [13:0] x_start = pixel_first ? (centered ? 14'(raster.x_rest >> 1) : '0) : x_past;
    assign pixel_soon = x == raster.left && enabled;
    assign pixel_first = left_delay[PRIME-1];
    assign advance = inside_x ? raster.x_step + 4'(x_wraps) : 4'd0;
    assign inside_view = inside_x && visible;
    always_ff @(posedge pixel_clk) begin
        left_delay <= PRIME'({left_delay, pixel_soon});
        right_delay <= PRIME'({right_delay, x == raster.right});
        if (pixel_first) inside_x <= 1'b1;
        else if (right_delay[PRIME-1]) inside_x <= 1'b0;
        x_rest <= x_start - (pixel_first || x_wraps ? 14'(raster.width) : '0);
    end

    // Position in eighths. The lines use the divider for the next line in the first cycles of a
    // line, when no pixels need it: y_rest changes with the first of these.

    typedef enum logic [1:0] {X_MIDDLE, X_SHARE, Y_SHARE, Y_MIDDLE} value_t;
    value_t value;
    value_t values [3];
    logic signed [13:0] part;
    logic [12:0] size;
    logic [2:0] wrapped;                        // Without the next source pixel, nothing is shared
    logic [2:0] result, share, y_share_next, y_middle_next;
    wire is_share = value == X_SHARE || value == Y_SHARE;
    always_comb
        case (value)
            X_MIDDLE: {part, size} = {x_rest, raster.width};
            X_SHARE: {part, size} = {x_past, raster.x_rest};
            Y_SHARE: {part, size} = {14'(y_past), 13'(raster.y_rest)};
            default: {part, size} = {14'(y_rest), 13'(raster.height)};
        endcase
    // Shares are rounded. The middle of a line is half of a line further, if not there already.
    wire [12:0] more = is_share ? size >> 3 : value == Y_MIDDLE && !centered ? {1'b0, raster.y_rest[11:1], 1'b0} : '0;
    eighths divider (.clk(pixel_clk), .part(part), .below(!is_share), .size(size), .more(more), .result(result));
    assign share = wrapped[2] ? result : '0;
    assign x_part = centered ? result : share;
    always_ff @(posedge pixel_clk) begin
        value <= line_start ? Y_SHARE : value == Y_SHARE ? Y_MIDDLE : centered ? X_MIDDLE : X_SHARE;
        values <= '{value, values[0], values[1]};
        wrapped <= {wrapped[1:0], value == Y_SHARE ? y_wraps : x_wraps};
        if (values[2] == Y_SHARE) y_share_next <= share;
        if (values[2] == Y_MIDDLE) begin
            y_middle_next <= result;
            late <= centered && enabled;        // Early in a line, so x == 0 does not come again
        end
        if (line_start) {y_part, y_middle} <= {centered ? y_middle_next : y_share_next, y_middle_next};
        if (pixel_reset) late <= 1'b0;
    end
endmodule

// (part + more / 2) / size in eighths after 3 cycles, at most 7. If below is set, size gets
// added to the part, which is negative then. An exact number of eighths above one half counts
// as just below, which makes the result symmetrical.
module eighths (
    input  wire clk,
    input  wire signed [13:0] part,
    input  wire below,
    input  wire [12:0] size, more,
    output logic [2:0] result
);
    // Without restoring: a negative rest gets the size added in the next step.
    logic signed [14:0] rest1, rest2;
    logic [12:0] size1, size2;
    logic upper1, upper2, middle2;              // Bits of the result
    wire signed [14:0] over0 = {part, 1'b0} + 15'(more) + (15'(size) ^ {15{!below}}) + !below;
    wire signed [14:0] over1 = {rest1[13:0], 1'b0} + (15'(size1) ^ {15{!rest1[14]}});
    wire signed [14:0] over2 = {rest2[13:0], upper2} + (15'(size2) ^ {15{!rest2[14]}}) + !rest2[14];
    always_ff @(posedge clk) begin
        {rest2, rest1} <= {over1, over0};
        {size2, size1} <= {size1, size};
        upper1 <= !over0[14];
        {upper2, middle2} <= {upper1, !over1[14]};
        result <= {upper2, middle2, !over2[14]};
    end
endmodule
