// The ViRGE's display: turns its registers into the settings of display/display.sv, which reads the
// picture through its own port, not the MIU, and scales it to the video mode of the HDMI output.
module virge_display #(
    parameter bit WITH_VOODOO = 0
) (
    input  wire clk,
    input  virge_pkg::vga_state_t vga,
    input  virge_pkg::ext_config_t cfg,
    input  wire [31:0] primary_control,    // MM8180
    input  wire [31:0] primary_fb0,        // MM81C0
    input  wire [31:0] primary_fb1,        // MM81C4
    input  wire [31:0] primary_stride,     // MM81C8
    input  wire [31:0] buffer_control,     // MM81CC
    input  wire [31:0] primary_size,       // MM81F4
    input  wire retrace,                   // The CRTC's vertical retrace begins

    // All writes to memory, for the fonts
    input  wire font_write,
    input  virge_pkg::line_t font_line,
    input  wire [15:0] font_sel,
    input  wire [127:0] font_data,

    // See display.sv
    output wire request,
    input  wire request_ready,
    output wire [21:4] request_address,
    output wire [4:0] request_count,
    input  wire reply,
    input  wire [127:0] reply_data,
    output wire urgent,
    output wire read_voodoo,               // The address is one in the Voodoo's picture

    input  wire pixel_clk, pixel_reset,
    input  wire [12:0] cx,
    input  wire [11:0] cy,
    output wire [7:0] pixel_index,
    input  wire [17:0] pixel_color,        // One cycle after its index
    output logic [23:0] rgb,               // One cycle after cx and cy
    output wire underrun,
    output wire double_clock,              // 15 or 16 bits per pixel, for the CRTC timing

    input  wire hdmi_pkg::video_mode_t mode,        // Only changes during restart
    input  wire restart,                            // While pixel_reset is active
    input  wire display_pkg::filter_t filter,
    input  wire crt, crt_write,                     // See crt_pkg.sv
    input  wire [4:0] crt_address,
    input  wire [15:0] crt_data,
    output wire vblank,

    // The Voodoo's picture in place of the ViRGE's (WITH_VOODOO), see video_virge.sv
    input  wire voodoo_on,
    input  wire [10:0] voodoo_width, voodoo_height,
    input  wire gamma_write,
    input  wire [5:0] gamma_address,
    input  wire [23:0] gamma_data,
    output logic voodoo_vblank
);
    import display_pkg::*;

    wire [7:0] seq1 = vga.sequencer[1], gr5 = vga.graphics[5], ar10 = vga.attr[16];
    wire [7:0] cr9 = vga.crtc[9], cr17 = vga.crtc[5'h17];
    wire streams = cfg.cr67[3:2] == 2'b11;
    wire graphics = vga.graphics[6][0] || ar10[0];
    wire enhanced = streams || (graphics && cfg.cr3a[4]);
    wire [9:0] columns = {1'b0, cfg.cr5d[1], vga.crtc[1]} + 10'd1;
    // CR43 bit 2 is the old place of the ninth bit
    wire [1:0] offset_high = cfg.cr51[5:4] != 0 ? cfg.cr51[5:4] : {1'b0, cfg.cr43[2]};
    wire [10:0] scan_lines = {cfg.cr5e[1], vga.crtc[7][6], vga.crtc[7][1], vga.crtc[5'h12]} + 11'd1;

    format_t format;
    always_comb begin
        format = INDEXED;
        if (streams)
            case (primary_control[26:24])
                3: format = RGB555;
                5: format = RGB565;
                6: format = RGB888;
                7: format = XRGB8888;
                default: ;
            endcase
        else if (!graphics) format = TEXT;
        else if (cfg.cr3a[4])               // S3's BIOS does not always set GR5 bit 6 as well
            case (cfg.cr67[7:4])
                2, 3: format = RGB555;
                4, 5: format = RGB565;
                7: format = RGB888;
                13: format = XRGB8888;
                default: ;
            endcase
        else if (gr5[6]) format = INDEXED;
        else format = gr5[5] || !cr17[0] ? CGA : PLANAR;
    end

    // The primary stream's address takes effect at the vertical retrace that MM8504 reports, as the
    // VGA's start address does. The display takes its settings later, when the blanking ends.
    logic [21:0] stream_origin;
    always_ff @(posedge clk)
        if (retrace) stream_origin <= buffer_control[0] ? primary_fb1[21:0] : primary_fb0[21:0];

    settings_t next, settings;
    always_comb begin
        next = '0;
        next.enabled = vga.enabled;
        next.format = format;
        next.filter = filter;
        next.crt = crt;

        // A character is 4 pixels wide in the VGA's 256 colour modes and with 15 or 16 bits
        next.columns = columns;
        case (format)
            TEXT: next.width = {columns[8:0], 3'b0} + (seq1[0] ? 12'd0 : 12'(columns));
            PLANAR, CGA: next.width = {columns[8:0], 3'b0};
            RGB555, RGB565: next.width = {columns, 2'b0} << cfg.cr43[7];
            default: next.width = enhanced ? {columns[8:0], 3'b0} << cfg.cr43[7] : {columns, 2'b0};
        endcase
        next.height = cfg.cr42[5] ? scan_lines << 1 : scan_lines;   // Interlaced: both fields
        next.origin = {1'b0, vga.origin, 2'b0} + 23'({vga.crtc[8][6:5], 2'b0});
        next.pitch = {3'b0, offset_high, vga.crtc[5'h13], 3'b0};
        next.pan = vga.attr[19][3:0];
        if (streams) begin
            next.width = 12'(primary_size[26:16]) + 12'd1;
            if (primary_size[10:0] < next.height) next.height = primary_size[10:0];
            next.origin = {1'b0, stream_origin};
            next.pitch = {4'b0, primary_stride[11:0]};
            next.pan = '0;
        end
        next.wrap = !cfg.cr31[3] && cfg.cr32[6];
        next.square_pixels = format >= INDEXED && next.width >= 1280;

        next.double_scan = cr9[7];
        next.last_scan = cr9[4:0];
        next.first_scan = vga.crtc[8][4:0];
        next.split_line = {cfg.cr5e[6], cr9[6], vga.crtc[7][4], vga.crtc[5'h18]};
        next.split_unpanned = ar10[5];
        next.interleaved = !cr17[0];
        next.one_bit = !gr5[5];

        next.eight_dots = seq1[0];
        next.line_graphics = ar10[2];
        next.blink = ar10[3];
        next.font_a = {vga.sequencer[3][3:2], vga.sequencer[3][5]};
        next.font_b = {vga.sequencer[3][1:0], vga.sequencer[3][4]};
        next.cursor_on = !vga.crtc[5'h0a][5];
        next.cursor = {vga.crtc[5'h0e], vga.crtc[5'h0f]} + 16'(vga.crtc[5'h0b][6:5]);
        next.cursor_start = vga.crtc[5'h0a][4:0];
        next.cursor_end = vga.crtc[5'h0b][4:0];

        next.plane_enable = vga.attr[18][3:0];
        for (int entry = 0; entry < 16; entry++)
            next.attribute_palette[entry*6 +: 6] = vga.attr[entry][5:0];
        next.select_palette_high = ar10[7];
        next.color_select = vga.attr[20][3:0];
        next.dac_mask = vga.dac_mask;

        next.pointer = '{
            enable: cfg.hwc.enable && enhanced, x11: cfg.hwc.x11, x: cfg.hwc.x, y: cfg.hwc.y,
            first_column: cfg.hwc.xoff, first_row: cfg.hwc.yoff, pattern: {1'b0, cfg.hwc.base},
            foreground: cfg.hwc.fg, background: cfg.hwc.bg
        };
    end
    // Settings are taken as a whole once per frame, so either card's picture is complete.
    // Rows of the Voodoo have 2 KiB, and their addresses count from its buffer.
    settings_t voodoo;
    always_comb begin
        voodoo = '0;
        voodoo.enabled = voodoo_width != 0 && voodoo_height != 0;
        voodoo.voodoo = 1'b1;
        voodoo.format = RGB565;
        voodoo.filter = filter;
        voodoo.crt = crt;
        voodoo.width = {1'b0, voodoo_width};
        voodoo.height = voodoo_height;
        voodoo.pitch = 16'd2048;
        voodoo.split_line = '1;
        voodoo.pointer = next.pointer;      // Taken before the rest, so it may already be for the ViRGE's picture
    end
    logic double_clock_q;
    assign double_clock = double_clock_q;
    always_ff @(posedge clk) begin
        settings <= WITH_VOODOO && voodoo_on ? voodoo : next;
        double_clock_q <= format == RGB555 || format == RGB565;
    end

    // From the last line to the taking of the settings: no row is read. The
    // translator changes buffers in it.
    wire taken;
    logic last_vblank;
    always_ff @(posedge clk) begin
        last_vblank <= vblank;
        if (vblank && !last_vblank) voodoo_vblank <= 1'b1;
        else if (taken) voodoo_vblank <= 1'b0;
        if (restart) voodoo_vblank <= 1'b0;
    end

    wire unused_address;                    // The ViRGE has only 4 MiB
    wire [23:0] core_rgb;
    always_ff @(posedge pixel_clk) rgb <= core_rgb;

    display #(.WITH_VOODOO(WITH_VOODOO)) core (
        .clk, .restart, .mode, .settings, .view(), .vblank, .underrun,
        .request, .request_ready, .request_address({unused_address, request_address}), .request_count,
        .reply, .reply_data, .urgent, .taken, .read_voodoo,
        .font_write(font_write && font_line[17:14] == 0), .font_address(font_line[13:0]),
        .font_select({font_sel[14], font_sel[10], font_sel[6], font_sel[2]}),
        .font_data({font_data[112 +: 8], font_data[80 +: 8], font_data[48 +: 8], font_data[16 +: 8]}),
        .crt_write, .crt_address, .crt_data, .gamma_write, .gamma_address, .gamma_data,
        .pixel_clk, .pixel_reset, .cx, .cy, .rgb(core_rgb), .frame(),
        .palette_index(pixel_index), .palette_color(pixel_color)
    );
endmodule
