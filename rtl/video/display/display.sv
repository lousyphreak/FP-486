// Displays a picture in any of the formats in display_pkg.sv from memory, scaled to the active
// video mode.
module display
    import display_pkg::*;
#(
    parameter bit WITH_HQ4X = 1, WITH_CRT = 1, WITH_VOODOO = 0
) (
    input  wire clk,
    // Must be high while the pixel clock domain is in reset, and at any other reset of clk. It
    // must last until all replies to earlier requests have come.
    input  wire restart,
    input  wire hdmi_pkg::video_mode_t mode,    // Only changes during restart
    input  wire settings_t settings,    // Taken once per frame, shortly before the picture starts
    output wire view_pkg::view_t view,  // Where the picture is
    output wire vblank,                 // The vertical blanking of the output
    output wire taken,                  // High for a while after the settings were taken
    output wire underrun,               // A row came too late. Stays high until a restart.

    // Reads up to 16 blocks of 16 bytes that follow each other. They never cross a 2 KiB
    // border. The replies come in order.
    output wire request,
    input  wire request_ready,
    output wire [22:4] request_address,
    output wire [4:0] request_count,
    input  wire reply,
    input  wire [127:0] reply_data,
    output wire urgent,                 // The reads are late
    output wire read_voodoo,            // The request is for the Voodoo's picture

    // All writes to the first 256 KiB: bytes 2, 6, 10 and 14 of a block. Fonts are there.
    input  wire font_write,
    input  wire [17:4] font_address,
    input  wire [3:0] font_select,
    input  wire [31:0] font_data,

    input  wire crt_write,              // See crt_pkg.sv
    input  wire [4:0] crt_address,
    input  wire [15:0] crt_data,

    input  wire gamma_write,            // See voodoo_gamma.sv
    input  wire [5:0] gamma_address,
    input  wire [23:0] gamma_data,

    input  wire pixel_clk, pixel_reset,
    input  wire [12:0] cx,
    input  wire [11:0] cy,
    output wire [23:0] rgb,             // For cx and cy in the same cycle
    output logic [15:0] frame,          // Changes shortly before the picture starts
    output logic [7:0] palette_index,
    input  wire [17:0] palette_color    // RGB666, one cycle later
);
    // The memory side on clk, and the pixel side on pixel_clk. See display_rows.sv for what goes
    // between them.
    settings_t active;
    pointer_t pointer;
    row_t row;
    view_pkg::raster_t raster;
    wire [10:0] last_column, last_row;
    wire direct, hq4x, crt, crt_lines;
    wire vblank_pixel, take_pixel, row_request_pixel, row_first, row_done;
    wire urgent_pixel, underrun_pixel;
    wire [4:0] row_steps;
    wire [9:0] fill_address;

    display_rows #(.WITH_HQ4X(WITH_HQ4X), .WITH_CRT(WITH_CRT), .WITH_VOODOO(WITH_VOODOO)) rows (.*);
    display_pixels #(.WITH_HQ4X(WITH_HQ4X), .WITH_CRT(WITH_CRT), .WITH_VOODOO(WITH_VOODOO)) pixels (.*);
    display_sync urgent_sync (.clk(clk), .in(urgent_pixel), .out(urgent));
    display_sync underrun_sync (.clk(clk), .in(underrun_pixel), .out(underrun));
endmodule
