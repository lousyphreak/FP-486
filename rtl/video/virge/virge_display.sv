// Display of the ViRGE, adapted from rtl/video/vga_scanout.sv (the board's
// VGA scanout, left unchanged there). The original chip drives a CRT at the
// programmed timing; on the board the picture goes out at 1280x720 HDMI, so
// the scanout keeps the board's viewport scaler. The CRTC timing itself
// (status bits, retrace interrupt, start address latch) runs in
// virge_vga_regs.
//
// Formats (databook 16, 18-30 CR67, 20 MM8180):
//   text, 16-colour planar and CGA from the plane groups, as the VGA does;
//   256-colour VGA (each pixel two dots wide) and the enhanced modes
//   (GR5 bit 6 and CR3A bit 4) at 8, 15, 16, 24 and 32 bpp by CR67;
//   with CR67 bits 3-2 = 11b the primary stream: format MM8180[26:24],
//   frame buffer MM81C0 or MM81C4 (MM81CC bit 0), stride MM81C8 and width
//   MM81F4[26:16] + 1.
// Rows step by the CRTC offset (CR13, CR51 bits 5-4 or CR43 bit 2) times
// 8 bytes, or the stream stride, with the CRTC's scan line counter, double
// scan and line compare in every format.
//
// Each source row is fetched whole into one of two line buffers through the
// MIU stream client, in runs of up to 16 lines that never cross a 2 KiB
// DDR3 row. The buffers are split into even and odd lines so a pixel that
// straddles two lines (24 bpp) reads both at once.
//
// Text mode glyphs come from a mirror of plane 2 of the first 256 KiB,
// written from every line write the MIU issues.
//
// The hardware graphics cursor (databook 15.5) shows in the enhanced modes
// and over the primary stream. Its settings are taken once a frame, at the
// start of vertical blanking, and the rows of its pattern the frame will
// show (one 16-byte line each) are read then into a cursor RAM. Each pixel
// takes its AND and XOR bits from there: the cursor's colours replace the
// pixel before the DAC, and an inverted pixel is inverted after it.
module virge_display #(
    // A row fetch still running this many clocks after it was asked for
    // raises the stream client to high priority (databook 7.5).
    parameter int URGENT_CLOCKS = 1024
) (
    input  wire clk, reset,
    input  virge_pkg::vga_state_t vga,
    input  virge_pkg::ext_config_t cfg,
    input  wire [31:0] primary_control,    // MM8180
    input  wire [31:0] primary_fb0,        // MM81C0
    input  wire [31:0] primary_fb1,        // MM81C4
    input  wire [31:0] primary_stride,     // MM81C8
    input  wire [31:0] buffer_control,     // MM81CC
    input  wire [31:0] primary_size,       // MM81F4

    // Line writes as the MIU issues them, for the font mirror.
    input  wire font_write,
    input  virge_pkg::line_t font_line,
    input  wire [15:0] font_sel,
    input  wire [127:0] font_data,

    // MIU stream client.
    output logic req_valid,
    input  wire req_ready,
    output virge_pkg::mem_request_t req,
    input  wire rsp_valid,
    input  wire [127:0] rsp_data,
    output logic urgent,

    // Pixel clock domain: HDMI raster position in, its colour out in the next
    // clock, as hdmi.sv takes it.
    input  wire pixel_clk, pixel_reset,
    input  wire [10:0] cx,
    input  wire [9:0] cy,
    output wire [7:0] pixel_index,
    input  wire [17:0] pixel_color,
    output wire [23:0] rgb,
    output wire underrun,
    // A 15 or 16 bpp picture, for the CRTC timing.
    output wire double_clock
);
    import virge_pkg::*;
    localparam int VIEW_HEIGHT = 720, HDMI_WIDTH = 1280, HDMI_LINE = 1650;
    // The four stages from a position to its colour, less the clock hdmi.sv
    // allows.
    localparam int LOOKAHEAD = 3;

    // DAC levels to 8-bit HDMI levels, full scale to 255 and truncated
    // (a 64- or 32-entry table after synthesis).
    function automatic logic [7:0] expand6(input logic [5:0] c);
        return 8'((14'(c) * 14'd255) / 14'd63);
    endfunction
    function automatic logic [7:0] expand5(input logic [4:0] c);
        return 8'((13'(c) * 13'd255) / 13'd31);
    endfunction

    // ============================================== configuration (clk)
    display_config_t current;
    assign double_clock = current.format == FMT_P15 || current.format == FMT_P16;
    always_ff @(posedge clk) begin
        automatic display_config_t d;
        automatic logic [7:0] seq1, gr5, gr6, ar10, cr9, cr17;
        automatic logic [9:0] chars, offset;
        automatic logic graphics, streams;
        seq1 = vga.sequencer[1];
        gr5 = vga.graphics[5];
        gr6 = vga.graphics[6];
        ar10 = vga.attr[16];
        cr9 = vga.crtc[9];
        cr17 = vga.crtc[5'h17];
        streams = cfg.cr67[3:2] == 2'b11;
        graphics = gr6[0] || ar10[0];
        chars = {1'b0, cfg.cr5d[1], vga.crtc[1]} + 10'd1;
        // Offset bits 9-8: CR51 bits 5-4, or CR43 bit 2 when those are 0.
        offset = {cfg.cr51[5:4] != 2'b00 ? cfg.cr51[5:4] : {1'b0, cfg.cr43[2]}, vga.crtc[5'h13]};

        d = '0;
        if (streams)
            case (primary_control[26:24])
                3'd3: d.format = FMT_P15;
                3'd5: d.format = FMT_P16;
                3'd6: d.format = FMT_P24;
                3'd7: d.format = FMT_P32;
                default: d.format = FMT_P8;
            endcase
        else if (!graphics)
            d.format = FMT_TEXT;
        // CR3A bit 4 (enhanced 256 colour) sets the attribute controller up
        // for 8-bit pixels by itself: S3's BIOS leaves GR5 bit 6 clear in
        // its 800x600 and wider modes. (86Box sets GR5 bit 6 when CR3A bit
        // 4 is written instead.)
        else if (gr5[6] || cfg.cr3a[4]) begin
            if (!cfg.cr3a[4])
                d.format = FMT_VGA256;
            else case (cfg.cr67[7:4])
                4'h2, 4'h3: d.format = FMT_P15;
                4'h4, 4'h5: d.format = FMT_P16;
                4'h7: d.format = FMT_P24;
                4'hD: d.format = FMT_P32;
                default: d.format = FMT_P8;
            endcase
        end else if (gr5[5] || !cr17[0])
            d.format = FMT_CGA;
        else
            d.format = FMT_PLANAR;

        d.enabled = vga.enabled;
        d.wrap256k = !cfg.cr31[3] && cfg.cr32[6];
        d.eight_dots = seq1[0];
        d.double_scan = cr9[7];
        d.blink = ar10[3];
        d.line_graphics = ar10[2];
        d.cga_1bpp = !gr5[5];
        d.cga_interlace = !cr17[0];
        d.reset_split_pan = ar10[5];
        d.select_palette_high = ar10[7];
        d.columns = chars;
        // A character is 4 pixels in the enhanced 15/16 bpp modes of the
        // ViRGE and DX; CR43 bit 7 doubles the horizontal counter.
        case (d.format)
            FMT_TEXT: d.width = 12'({chars, 3'b000}) + (seq1[0] ? 12'd0 : 12'(chars));
            FMT_PLANAR, FMT_CGA: d.width = 12'({chars, 3'b000});
            FMT_VGA256: d.width = 12'({chars, 2'b00});
            FMT_P15, FMT_P16: d.width = 12'({chars, 2'b00}) << cfg.cr43[7];
            default: d.width = 12'({chars, 3'b000}) << cfg.cr43[7];
        endcase
        d.height = {cfg.cr5e[1], vga.crtc[7][6], vga.crtc[7][1], vga.crtc[5'h12]} + 11'd1;
        // Interlaced (CR42 bit 5), the CRTC counts one field's lines; the
        // picture is both fields'.
        if (cfg.cr42[5]) d.height = {d.height[9:0], 1'b0};
        d.line_compare = {cfg.cr5e[6], cr9[6], vga.crtc[7][4], vga.crtc[5'h18]};
        d.max_scan = cr9[4:0];
        d.preset_scan = vga.crtc[8][4:0];
        d.pan = vga.attr[19][3:0];
        // Byte panning moves the start address, so the split screen below
        // line compare starts unpanned.
        d.origin = {vga.origin, 2'b00} + {18'h0, vga.crtc[8][6:5], 2'b00};
        d.stride = {1'b0, offset, 3'b000};
        if (streams) begin
            d.width = 12'(primary_size[26:16]) + 12'd1;
            if (primary_size[10:0] < d.height) d.height = primary_size[10:0];
            d.origin = buffer_control[0] ? primary_fb1[21:0] : primary_fb0[21:0];
            d.stride = {2'b00, primary_stride[11:0]};
            d.pan = '0;
        end
        case (d.format)
            FMT_VGA256, FMT_P8: d.row_bytes = {2'b00, d.width};
            FMT_P15, FMT_P16: d.row_bytes = {1'b0, d.width, 1'b0};
            FMT_P24: d.row_bytes = {1'b0, d.width, 1'b0} + {2'b00, d.width};
            default: d.row_bytes = {d.width, 2'b00};
        endcase
        d.cursor = {vga.crtc[5'h0e], vga.crtc[5'h0f]};
        d.cursor_disable = vga.crtc[5'h0a][5];
        d.cursor_start = vga.crtc[5'h0a][4:0];
        d.cursor_end = vga.crtc[5'h0b][4:0];
        d.cursor_skew = vga.crtc[5'h0b][6:5];
        d.font_a = {vga.sequencer[3][3:2], vga.sequencer[3][5]};
        d.font_b = {vga.sequencer[3][1:0], vga.sequencer[3][4]};
        d.color_select = vga.attr[20][3:0];
        d.plane_enable = vga.attr[18][3:0];
        d.dac_mask = vga.dac_mask;
        for (int entry = 0; entry < 16; entry++)
            d.attribute_palette[entry*6 +: 6] = vga.attr[entry][5:0];
        d.hwc = cfg.hwc;
        d.hwc.enable = cfg.hwc.enable && d.format >= FMT_P8;
        current <= d;
    end

    display_config_t sending, received, display;
    logic config_send;
    wire config_ack;
    always_ff @(posedge clk) begin
        if (reset) begin
            sending <= '0;
            config_send <= 1'b0;
        end else if (config_ack)
            config_send <= 1'b0;
        else if (!config_send && sending != current) begin
            sending <= current;
            config_send <= 1'b1;
        end
    end
    virge_cdc_handshake #(.WIDTH($bits(display_config_t))) config_crossing (
        .src_clk(clk), .src_in(sending), .src_send(config_send), .src_rcv(config_ack),
        .dest_clk(pixel_clk), .dest_out(received), .dest_req(), .dest_ack(1'b0)
    );

    // =================================================== rows (pixel_clk)
    wire packed_format = display.format >= FMT_VGA256;
    wire direct_color = display.format >= FMT_P15;
    wire [2:0] pixel_bytes = display.format == FMT_P32 ? 3'd4 : display.format == FMT_P24 ? 3'd3 :
                             display.format >= FMT_P15 ? 3'd2 : 3'd1;
    wire full_width = packed_format && display.width == 12'(HDMI_WIDTH);
    wire [10:0] view_left = full_width ? 11'd0 : 11'd160;
    wire [11:0] view_width = full_width ? 12'(HDMI_WIDTH) : 12'd960;
    wire [10:0] view_end = full_width ? 11'(HDMI_WIDTH) : 11'd1120;

    // The CRTC row address and scan line counter, stepped by up to two
    // source rows per HDMI line when scaling.
    typedef struct packed {
        logic [21:0] addr;
        logic [10:0] y;
        logic [10:0] fraction;
        logic [4:0] scan;
        logic split, bank;
    } raster_row_t;
    raster_row_t next_row, row, advancing;

    function automatic logic [21:0] wrap_add(input logic [21:0] base, input logic [21:0] step,
                                             input logic wrap256k);
        logic [21:0] sum;
        sum = base + step;
        return wrap256k ? {base[21:18], sum[17:0]} : sum;
    endfunction

    function automatic raster_row_t source_step(input raster_row_t r, input display_config_t d);
        raster_row_t n;
        n = r;
        n.y = r.y + 1'b1;
        if (r.y == d.line_compare) begin
            n.addr = '0;
            n.scan = '0;
            n.split = 1'b1;
        end else if (!d.double_scan || r.y[0]) begin
            if (r.scan == d.max_scan) begin
                n.addr = wrap_add(r.addr, {8'h00, d.stride}, d.wrap256k);
                n.scan = '0;
            end else
                n.scan = r.scan + 1'b1;
        end
        return n;
    endfunction

    // Byte address of a row's first pixel, with the CGA odd scan line bank
    // (8 KiB of CPU address, in plane groups).
    function automatic logic [21:0] row_start(input raster_row_t r, input display_config_t d);
        logic [21:0] offset;
        offset = '0;
        if (d.format < FMT_VGA256 && d.cga_interlace && r.y[1])
            offset = d.cga_1bpp ? 22'h8000 : 22'h4000;
        return wrap_add(r.addr, offset, d.wrap256k);
    endfunction

    wire [11:0] vertical_sum = {1'b0, next_row.fraction} + {1'b0, display.height};
    wire [11:0] vertical_rest = vertical_sum - 12'(VIEW_HEIGHT);
    wire [1:0] vertical_steps = vertical_sum < 12'(VIEW_HEIGHT) ? 2'd0 :
                                vertical_rest < 12'(VIEW_HEIGHT) ? 2'd1 : 2'd2;
    always_comb begin
        advancing = next_row;
        if (cy == 749) begin
            advancing = '0;
            advancing.addr = display.origin;
            advancing.scan = display.preset_scan;
        end else begin
            if (vertical_steps != 2'd0) advancing = source_step(advancing, display);
            if (vertical_steps == 2'd2) advancing = source_step(advancing, display);
            advancing.fraction = 11'(vertical_sum - (vertical_steps == 2'd0 ? 12'd0 :
                                                     vertical_steps == 2'd1 ? 12'(VIEW_HEIGHT) :
                                                                              12'(2 * VIEW_HEIGHT)));
        end
        // A new row start goes to the other buffer.
        advancing.bank = row_start(advancing, display) == row_start(next_row, display) && cy != 749 ?
                         next_row.bank : !next_row.bank;
    end

    wire [21:0] current_start = row_start(row, display);
    wire [21:0] fetch_start = row_start(advancing, display);
    // Bytes of the row buffer one scan line needs, from the first line's
    // start: packed pixels with their pan, or the character clocks plus one
    // group for the pixel pan.
    wire [14:0] fetch_end = {11'h0, fetch_start[3:0]} +
                            (packed_format ? {1'b0, display.row_bytes} + 15'(display.pan[2:1]) :
                                             {3'b0, display.columns, 2'b00} + 15'd4);
    wire [10:0] fetch_lines_full = 11'((fetch_end + 15'd15) >> 4);
    wire [8:0] fetch_lines = fetch_lines_full > 11'd511 ? 9'd511 : fetch_lines_full[8:0];
    wire row_has_pixels = packed_format ? display.row_bytes != 0 : display.columns != 0;

    // The next row is worked out in the clock where cx is 0, from next_row,
    // display and cy, which change only on that clock, and acted on in the
    // next one.
    raster_row_t advanced;
    logic [21:0] advanced_start;
    logic [8:0] advanced_lines;
    always_ff @(posedge pixel_clk) begin
        advanced <= advancing;
        advanced_start <= fetch_start;
        advanced_lines <= fetch_lines;
    end

    // Look ahead of the HDMI position for the buffer, font and DAC pipeline.
    wire wraps_line = cx >= 11'(HDMI_LINE - LOOKAHEAD);
    wire [10:0] render_x = wraps_line ? cx - 11'(HDMI_LINE - LOOKAHEAD) : cx + 11'(LOOKAHEAD);
    wire render_y_visible = wraps_line ? cy < 719 || cy == 749 : cy < 10'(VIEW_HEIGHT);
    wire pixel_start = render_x == view_left;

    logic line_send;
    logic [29:0] line_command;          // {cursor, bank, wrap, first line, lines}
    logic [1:0] valid_banks;
    // The cursor of the frame being shown, and the rows of its pattern read:
    // from row CR4F on, as many as fit above the bottom of the picture.
    hwc_config_t hwc;
    logic hwc_want, hwc_ready;
    logic [6:0] hwc_rows;
    wire [11:0] hwc_below = {1'b0, received.height} - {1'b0, received.hwc.y};
    wire [6:0] hwc_left = 7'd64 - {1'b0, received.hwc.yoff};
    wire [6:0] hwc_need = hwc_below < 12'(hwc_left) ? hwc_below[6:0] : hwc_left;
    logic [21:0] bank_start [2];
    logic underrun_pixel;
    wire line_ack;
    wire row_ready = valid_banks[row.bank] && bank_start[row.bank] == current_start;
    always_ff @(posedge pixel_clk) begin
        if (pixel_reset) begin
            display <= '0;
            hwc <= '0;
            hwc_want <= 1'b0;
            hwc_ready <= 1'b0;
            hwc_rows <= '0;
            next_row <= '0;
            row <= '0;
            valid_banks <= '0;
            line_send <= 1'b0;
            underrun_pixel <= 1'b0;
        end else begin
            if (line_ack && line_send) begin
                if (!line_command[29]) valid_banks[line_command[28]] <= 1'b1;
                line_send <= 1'b0;
            end
            // The cursor for the next frame, read while nothing else is.
            if (cx == 0 && cy == 720) begin
                hwc <= received.hwc;
                hwc_ready <= 1'b0;
                hwc_want <= received.enabled && received.hwc.enable && received.hwc.y < received.height &&
                            12'(received.hwc.x) < received.width;
                hwc_rows <= hwc_need;
            end else if (hwc_want && !line_ack && !line_send && cy >= 720 && cy < 740) begin
                line_command <= {1'b1, 1'b0, 1'b0, hwc.base, hwc.yoff, 9'(hwc_rows)};
                line_send <= 1'b1;
                hwc_want <= 1'b0;
                hwc_ready <= 1'b1;
            end
            if (cx == 11'(HDMI_LINE - LOOKAHEAD - 1))
                row <= next_row;
            if (cx == 0 && cy == 748) begin
                display <= received;
                valid_banks <= '0;
            end
            if (cx == 1 && (cy < 719 || cy == 749)) begin
                next_row <= advanced;
                if (!line_ack && !line_send && display.enabled && row_has_pixels &&
                    (!valid_banks[advanced.bank] || bank_start[advanced.bank] != advanced_start)) begin
                    line_command <= {1'b0, advanced.bank, display.wrap256k, advanced_start[21:4], advanced_lines};
                    bank_start[advanced.bank] <= advanced_start;
                    valid_banks[advanced.bank] <= 1'b0;
                    line_send <= 1'b1;
                end
            end
            if (pixel_start && render_y_visible && display.enabled && !row_ready)
                underrun_pixel <= 1'b1;
        end
    end
    virge_cdc_single underrun_crossing (.src_in(underrun_pixel), .dest_clk(clk), .dest_out(underrun));

    // ================================================== row fetch (clk)
    wire fetch_cursor, fetch_bank, fetch_wrap, request_received;
    line_t first_line;
    wire [8:0] line_count;
    logic loaded;
    logic [8:0] issued, returned;
    logic [10:0] waiting;
    virge_cdc_handshake #(.WIDTH(30), .EXT_ACK(1'b1)) line_crossing (
        .src_clk(pixel_clk), .src_in(line_command), .src_send(line_send), .src_rcv(line_ack),
        .dest_clk(clk), .dest_out({fetch_cursor, fetch_bank, fetch_wrap, first_line, line_count}),
        .dest_req(request_received), .dest_ack(loaded)
    );

    // Runs of up to 16 lines, cut at 2 KiB rows (and so at the 256 KiB wrap).
    wire [17:0] line_sum = first_line + 18'(issued);
    wire [17:0] issue_line = fetch_wrap ? {first_line[17:14], line_sum[13:0]} : line_sum;
    wire [8:0] lines_left = line_count - issued;
    wire [7:0] to_row_end = 8'd128 - {1'b0, issue_line[6:0]};
    logic [4:0] run;
    always_comb begin
        run = 5'd16;
        if (lines_left < 9'd16) run = lines_left[4:0];
        if (to_row_end < 8'(run)) run = to_row_end[4:0];
    end
    assign req_valid = request_received && !loaded && issued != line_count;
    assign req = '{we: 1'b0, line: issue_line, count: run, sel: '0, data: '0};
    assign urgent = request_received && !loaded && waiting >= 11'(URGENT_CLOCKS);

    // Even and odd lines of both row buffers.
    (* ram_style = "block" *) logic [127:0] even_lines [512];
    (* ram_style = "block" *) logic [127:0] odd_lines [512];
    always_ff @(posedge clk)
        if (rsp_valid && !fetch_cursor) begin
            if (returned[0]) odd_lines[{fetch_bank, returned[8:1]}] <= rsp_data;
            else even_lines[{fetch_bank, returned[8:1]}] <= rsp_data;
        end
    // The cursor pattern by row: the AND and XOR words of 16 pixels in each
    // doubleword, high byte first. Written in vertical blanking only.
    (* ram_style = "distributed" *) logic [127:0] hwc_lines [64];
    always_ff @(posedge clk)
        if (rsp_valid && fetch_cursor) hwc_lines[first_line[5:0] + returned[5:0]] <= rsp_data;
    always_ff @(posedge clk) begin
        if (reset || !request_received) begin
            issued <= '0;
            returned <= '0;
            loaded <= 1'b0;
            waiting <= '0;
        end else begin
            if (req_valid && req_ready)
                issued <= issued + 9'(run);
            if (rsp_valid) begin
                returned <= returned + 1'b1;
                if (returned + 1'b1 == line_count)
                    loaded <= 1'b1;
            end
            if (waiting != '1) waiting <= waiting + 1'b1;
        end
    end

    // ======================================================= font mirror
    // Plane 2 of plane groups 0-FFFFh, for glyph lookup at the pixel clock.
    wire [15:0] glyph_addr;
    logic [31:0] font_word;
    wire font_region = font_write && font_line[17:14] == 4'h0;
    for (genvar lane = 0; lane < 4; lane++) begin : font_bytes
        (* ram_style = "block" *) logic [7:0] glyphs [16384];
        always_ff @(posedge clk)
            if (font_region && font_sel[4*lane+2])
                glyphs[font_line[13:0]] <= font_data[32*lane+16 +: 8];
        always_ff @(posedge pixel_clk)
            font_word[lane*8 +: 8] <= glyphs[glyph_addr[15:2]];
    end

    // ================================================ pixels (pixel_clk)
    // Source pixels advance by a fractional ratio, 0-2 per HDMI pixel.
    // Character and plane positions are counters, so no pixel-rate divide.
    wire [3:0] char_dots = display.eight_dots ? 4'd8 : 4'd9;
    wire [4:0] dots_per_group = display.format == FMT_TEXT ? {1'b0, char_dots} : 5'd8;
    wire [4:0] start_dot = row.split && display.reset_split_pan ? 5'd0 :
                           display.format == FMT_TEXT && !display.eight_dots ?
                           (display.pan == 8 ? 5'd0 : {1'b0, display.pan} + 1'b1) :
                           {2'b0, display.pan[2:0]};
    wire [12:0] packed_start = 13'(current_start[3:0]) +
                               (packed_format && !(row.split && display.reset_split_pan) ?
                                13'(display.pan[2:1]) : 13'd0);
    wire [12:0] legacy_start = 13'(current_start[3:0]);

    function automatic logic [1:0] steps(input logic [11:0] sum, input logic [11:0] view);
        return sum < view ? 2'd0 : sum - view < view ? 2'd1 : 2'd2;
    endfunction
    wire [11:0] init_steps_sum = display.width;
    wire [1:0] init_steps = steps(init_steps_sum, view_width);

    logic [11:0] fraction;
    logic [11:0] source_x;              // the next pixel's source column
    logic [9:0] column;
    logic [4:0] column_dot;
    logic [12:0] packed_offset;
    wire [11:0] horizontal_sum = fraction + display.width;
    wire [1:0] advance = steps(horizontal_sum, view_width);

    // Move the character/plane counter on by n dots.
    function automatic logic [14:0] legacy_step(input logic [9:0] col, input logic [4:0] dot,
                                                input logic [1:0] n, input logic [4:0] per_group);
        logic [5:0] d;
        d = {1'b0, dot} + 6'(n);
        if (d >= {1'b0, per_group}) return {col + 1'b1, 5'(d - {1'b0, per_group})};
        return {col, d[4:0]};
    endfunction
    wire [12:0] init_packed = 13'(init_steps) * 13'(pixel_bytes);
    wire [14:0] init_legacy = legacy_step(10'd0, start_dot, init_steps, dots_per_group);
    wire [14:0] next_legacy = legacy_step(column, column_dot, advance, dots_per_group);

    always_ff @(posedge pixel_clk) begin
        if (pixel_start) begin
            fraction <= display.width - (init_steps == 2'd0 ? 12'd0 :
                                         init_steps == 2'd1 ? view_width : {view_width[10:0], 1'b0});
            packed_offset <= init_packed;
            source_x <= 12'(init_steps);
            {column, column_dot} <= init_legacy;
        end else if (render_x > view_left && render_x < view_end) begin
            fraction <= horizontal_sum - (advance == 2'd0 ? 12'd0 :
                                          advance == 2'd1 ? view_width : {view_width[10:0], 1'b0});
            packed_offset <= packed_offset + 13'(advance) * 13'(pixel_bytes);
            source_x <= source_x + 12'(advance);
            {column, column_dot} <= next_legacy;
        end
    end

    // Stage 0: buffer position of this pixel; read the line and the next.
    wire [9:0] fetch_column = pixel_start ? 10'd0 : column;
    wire [4:0] fetch_dot = pixel_start ? start_dot : column_dot;
    wire [12:0] position = packed_format ? packed_start + (pixel_start ? 13'd0 : packed_offset) :
                                           legacy_start + {1'b0, fetch_column, 2'b00};
    wire [8:0] buffer_line = position[12:4];
    wire [8:0] even_index = buffer_line + {8'h00, buffer_line[0]};
    logic [127:0] even_q, odd_q;
    logic [3:0] byte_q;
    logic odd_first_q;
    logic [4:0] dot_q, row_scan_q;
    logic cursor_q;
    // The hardware cursor: the pattern column and row this pixel shows.
    wire [11:0] pixel_x = pixel_start ? 12'd0 : source_x;
    // (Left of or above the cursor, the differences wrap past 2047.)
    wire [11:0] hwc_dx = pixel_x - 12'(hwc.x);
    wire [11:0] hwc_dy = 12'(row.y) - 12'(hwc.y);
    wire hwc_in = hwc.enable && hwc_ready && hwc_dx < 12'd64 - 12'(hwc.xoff) && hwc_dy < 12'd64 - 12'(hwc.yoff);
    logic [127:0] hwc_q;
    logic [5:0] hwc_col_q;
    logic hwc_in_q;
    always_ff @(posedge pixel_clk) begin
        hwc_q <= hwc_lines[hwc_dy[5:0] + hwc.yoff];
        hwc_col_q <= hwc_dx[5:0] + hwc.xoff;
        hwc_in_q <= hwc_in;
    end
    always_ff @(posedge pixel_clk) begin
        even_q <= even_lines[{row.bank, even_index[8:1]}];
        odd_q <= odd_lines[{row.bank, buffer_line[8:1]}];
        byte_q <= position[3:0];
        odd_first_q <= buffer_line[0];
        dot_q <= fetch_dot;
        row_scan_q <= row.scan;
        cursor_q <= !display.cursor_disable &&
                    current_start[17:2] + 16'(fetch_column) == display.cursor + 16'(display.cursor_skew) &&
                    row.scan >= display.cursor_start && row.scan <= display.cursor_end;
    end

    // Stage 1: the four bytes from the pixel's position on.
    wire [255:0] window = odd_first_q ? {even_q, odd_q} : {odd_q, even_q};
    logic [31:0] planes;
    logic [4:0] dot_r, row_scan_r;
    logic cursor_r;
    logic hwc_and, hwc_xor, hwc_in_r;
    always_ff @(posedge pixel_clk) begin
        hwc_and <= hwc_q[{hwc_col_q[5:4], 1'b0, hwc_col_q[3], ~hwc_col_q[2:0]}];
        hwc_xor <= hwc_q[{hwc_col_q[5:4], 1'b1, hwc_col_q[3], ~hwc_col_q[2:0]}];
        hwc_in_r <= hwc_in_q;
    end
    always_ff @(posedge pixel_clk) begin
        planes <= 32'(window >> {byte_q, 3'b000});
        dot_r <= dot_q;
        row_scan_r <= row_scan_q;
        cursor_r <= cursor_q;
    end

    // Stage 2: glyph lookup, palette index or direct colour.
    wire [7:0] character = planes[7:0], attribute = planes[15:8];
    wire [2:0] font = attribute[3] ? display.font_a : display.font_b;
    assign glyph_addr = {font, character, row_scan_r};
    logic [1:0] glyph_lane;
    logic [7:0] attr_q, index_q;
    logic [23:0] direct_q, direct_rgb;
    logic invert_rgb;
    logic [4:0] glyph_dot;
    logic line_graphic, cursor_d;
    logic [4:0] blink_frames;
    logic [3:0] visible;
    wire [2:0] bit_in_plane = ~dot_r[2:0];
    wire [3:0] planar_color = {planes[{2'd3, bit_in_plane}], planes[{2'd2, bit_in_plane}],
                               planes[{2'd1, bit_in_plane}], planes[{2'd0, bit_in_plane}]};
    wire [7:0] cga_byte = (!display.cga_1bpp && dot_r[2]) ? planes[15:8] : planes[7:0];
    // MS-Windows: AND 0 shows a cursor colour, AND and XOR 1 the inverted
    // pixel. X11: AND 1 shows a cursor colour.
    wire hwc_paint = hwc_in_r && (hwc.x11 ? hwc_and : !hwc_and);
    wire hwc_invert = hwc_in_r && !hwc.x11 && hwc_and && hwc_xor;
    wire [23:0] hwc_color = hwc_xor ? hwc.fg : hwc.bg;
    wire [23:0] direct_in = hwc_paint ? hwc_color : planes[23:0];
    logic invert_q;
    always_ff @(posedge pixel_clk) begin
        invert_q <= hwc_invert;
        glyph_lane <= glyph_addr[1:0];
        cursor_d <= cursor_r;
        glyph_dot <= dot_r;
        attr_q <= attribute;
        line_graphic <= display.line_graphics && character[7:5] == 3'b110;
        case (display.format)
            FMT_CGA: index_q <= display.cga_1bpp ? {7'b0, cga_byte[~dot_r[2:0]]} :
                                                  {6'b0, cga_byte[{~dot_r[1:0], 1'b0} +: 2]};
            FMT_PLANAR, FMT_TEXT: index_q <= {4'b0, planar_color};
            default: index_q <= hwc_paint ? hwc_color[7:0] : planes[7:0];
        endcase
        case (display.format)
            FMT_P15: direct_q <= {expand5(direct_in[14:10]), expand5(direct_in[9:5]), expand5(direct_in[4:0])};
            FMT_P16: direct_q <= {expand5(direct_in[15:11]), expand6(direct_in[10:5]), expand5(direct_in[4:0])};
            default: direct_q <= direct_in;
        endcase
    end

    // Stage 3: attribute controller and DAC lookup.
    wire [7:0] glyph = font_word[glyph_lane*8 +: 8];
    wire ink = glyph_dot == 8 ? line_graphic && glyph[0] : glyph[~glyph_dot[2:0]];
    // Blinking characters change every 16 frames, the cursor every 8
    // (IBM VGA).
    wire foreground = (ink && !(display.blink && attr_q[7] && blink_frames[4])) ||
                      (cursor_d && !blink_frames[3]);
    wire font_intensity = display.font_a == display.font_b && attr_q[3];
    wire [3:0] text_color = foreground ? {font_intensity, attr_q[2:0]} :
                                         {attr_q[7] && !display.blink, attr_q[6:4]};
    wire [3:0] attr_index = (display.format == FMT_TEXT ? text_color : index_q[3:0]) & display.plane_enable;
    wire [5:0] mapped_color = display.attribute_palette[6*attr_index +: 6];
    assign pixel_index = display.dac_mask & (packed_format ? index_q :
        {display.color_select[3:2],
         display.select_palette_high ? display.color_select[1:0] : mapped_color[5:4],
         mapped_color[3:0]});
    always_ff @(posedge pixel_clk) begin
        direct_rgb <= direct_q;
        invert_rgb <= invert_q;
        if (pixel_reset) begin
            visible <= '0;
            blink_frames <= '0;
        end else begin
            visible <= {visible[2:0], display.enabled && row_ready && render_y_visible &&
                        render_x >= view_left && render_x < view_end};
            if (cx == 0 && cy == 0)
                blink_frames <= blink_frames + 1'b1;
        end
    end

    // Stage 4: out.
    wire [23:0] palette_rgb = {expand6(pixel_color[17:12]), expand6(pixel_color[11:6]),
                               expand6(pixel_color[5:0])};
    assign rgb = visible[3] ? (direct_color ? direct_rgb : palette_rgb) ^ {24{invert_rgb}} : 24'b0;
endmodule
