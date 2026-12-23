// Fits a picture into the screen: as large as possible, centered, with the right shape.
//
// Also calculates how many different rows the picture has, and how view_scan.sv steps through
// it. The steps are exact, so the last output pixel never reads past the source.
//
// Takes about 170 cycles. The inputs must be stable from start to done, the outputs are
// valid from done until the next start.
module view_geometry
    import view_pkg::*;
(
    input  wire clk, reset,
    input  wire start,
    output logic done,
    input  wire [12:0] screen_width,            // In output pixels
    input  wire [11:0] screen_height,
    input  wire [11:0] screen_lines,            // With vertical blanking
    input  wire [12:0] screen_aspect_width,     // Same as above if the pixels are square
    input  wire [11:0] screen_aspect_height,
    input  wire [11:0] source_width,
    input  wire [10:0] scan_lines,
    input  wire [5:0] repeats,                  // How often scan lines are repeated
    input  wire square_pixels,                  // Otherwise the picture is 4:3
    output logic [10:0] rows,
    output view_t view,
    output raster_t raster
);
    localparam int BITS = 38;
    typedef enum logic [2:0] {IDLE, ROWS, SHAPES, SCALE, ROUND, VIEW, X_STEP, Y_STEP} state_t;
    state_t state;

    logic [24:0] picture_shape, screen_shape, larger_shape;     // Width to height, over a common divisor
    logic [37:0] scaled;
    logic letterbox;
    wire [11:0] aspect_width = square_pixels ? source_width : 12'd4;

    // Restoring divider, one bit per cycle
    logic [5:0] bits_left;
    logic [BITS-1:0] quotient;                  // The dividend moves out at the top
    logic [24:0] remainder, divisor;
    wire [25:0] shifted = {remainder, quotient[BITS-1]};
    wire fits = shifted >= {1'b0, divisor};
    wire [10:0] aspect_height = square_pixels ? quotient[10:0] : 11'd3;     // Of rows

    always_ff @(posedge clk) begin
        done <= 1'b0;
        if (reset) begin
            state <= IDLE;
            bits_left <= '0;
        end else if (bits_left != 0) begin
            bits_left <= bits_left - 1'b1;
            quotient <= {quotient[BITS-2:0], fits};
            remainder <= 25'(fits ? shifted - {1'b0, divisor} : shifted);
        end else begin
            case (state)
                IDLE: if (start) state <= ROWS;
                ROWS: begin
                    divide(BITS'(scan_lines) + BITS'(repeats), 25'(repeats) + 1'b1);
                    state <= SHAPES;
                end
                SHAPES: begin
                    rows <= quotient[10:0];
                    picture_shape <= aspect_width * screen_aspect_height;
                    screen_shape <= aspect_height * screen_aspect_width;
                    state <= SCALE;
                end
                SCALE: begin
                    letterbox <= picture_shape >= screen_shape;
                    larger_shape <= picture_shape >= screen_shape ? picture_shape : screen_shape;
                    scaled <= picture_shape >= screen_shape ? screen_height * screen_shape
                                                            : screen_width * picture_shape;
                    state <= ROUND;
                end
                ROUND: begin
                    divide(scaled + larger_shape[24:1], larger_shape);
                    state <= VIEW;
                end
                VIEW: begin
                    view.width <= letterbox ? screen_width : quotient[12:0];
                    view.height <= letterbox ? quotient[11:0] : screen_height;
                    view.left <= letterbox ? '0 : (screen_width - quotient[12:0]) >> 1;
                    view.top <= letterbox ? (screen_height - quotient[11:0]) >> 1 : '0;
                    divide(BITS'(source_width), 25'(letterbox ? screen_width : quotient[12:0]));
                    state <= X_STEP;
                end
                X_STEP: begin
                    raster.left <= view.left;
                    raster.right <= view.left + view.width;
                    raster.x_step <= quotient[2:0];
                    raster.x_rest <= remainder[12:0];
                    raster.width <= view.width;
                    divide(BITS'(rows), 25'(view.height));
                    state <= Y_STEP;
                end
                default: begin
                    raster.before_top <= (view.top == 0 ? screen_lines : view.top) - 1'b1;
                    raster.last_line <= view.top + view.height - 1'b1;
                    raster.y_step <= quotient[2:0];
                    raster.y_rest <= remainder[11:0];
                    raster.height <= view.height;
                    done <= 1'b1;
                    state <= IDLE;
                end
            endcase
        end
    end

    task automatic divide(input logic [BITS-1:0] dividend, input logic [24:0] by);
        quotient <= dividend;
        divisor <= by;
        remainder <= '0;
        bits_left <= 6'(BITS);
    endtask
endmodule
