// Adapted from the validated QMTECH standalone HDMI framebuffer.
module vga_scanout (
    input  wire clk, reset, pixel_clk, pixel_reset,
    input  vga_types::display_config_t config_i,
    // The plane 2 byte of each dword in a VRAM write: the font.
    input  wire [13:0] font_block,
    input  wire [31:0] font_data,
    input  wire [3:0] font_sel,
    input  wire font_write,
    output wire [7:0] pixel_index,
    input  wire [17:0] pixel_color,
    input  wire [10:0] cx,
    input  wire [9:0] cy,
    output wire [23:0] rgb,
    output wire underrun, frame_visible,

    output wire read_cyc, read_stb,
    output wire [27:4] read_addr,
    input  wire read_stall, read_ack,
    input  wire [127:0] read_data
);
    import vga_types::*;
    import memory_map_pkg::*;
    localparam int VIEW_HEIGHT = 720, HDMI_WIDTH = 1280, HDMI_LINE = 1650;
    display_config_t sending, received, display;
    wire vesa_active = display.vesa.format != VESA_OFF;
    wire full_width = vesa_active && display.vesa.width == 11'(HDMI_WIDTH);
    wire enabled = vesa_active ? !display.vesa.blank : display.enable_display;
    wire [10:0] view_left = full_width ? 11'd0 : 11'd160;
    wire [10:0] view_width = full_width ? 11'(HDMI_WIDTH) : 11'd960;
    wire [10:0] view_end = full_width ? 11'(HDMI_WIDTH) : 11'd1120;
    wire [1:0] pixel_shift = display.vesa.format == VESA_XRGB8888 ? 2'd2 :
                             display.vesa.format == VESA_RGB565 ? 2'd1 : 2'd0;
    logic config_send;
    wire config_ack;
    always_ff @(posedge clk) begin
        if (reset) begin
            sending <= '0;
            config_send <= 1'b0;
        end else if (config_ack)
            config_send <= 1'b0;
        else if (!config_send && sending != config_i) begin
            sending <= config_i;
            config_send <= 1'b1;
        end
    end
    xpm_cdc_handshake #(.WIDTH($bits(display_config_t)), .DEST_EXT_HSK(0)) config_crossing (
        .src_clk(clk), .src_in(sending), .src_send(config_send), .src_rcv(config_ack),
        .dest_clk(pixel_clk), .dest_out(received), .dest_req(), .dest_ack(1'b0)
    );

    // Use the CRTC row address and row-scan progression while scaling the
    // display vertically. A repeated source row reuses its line buffer.
    typedef struct packed {
        logic [22:0] addr;
        logic [9:0] y;
        logic [4:0] scan;
        logic split, bank;
    } raster_row_t;
    raster_row_t next_row, row, advancing;
    // The scaling remainder belongs to the next row alone.
    logic [9:0] next_fraction, advancing_fraction;
    wire [9:0] height = vesa_active ? display.vesa.height : display.height;
    wire [10:0] vertical_sum = {1'b0, next_fraction} + {1'b0, height};
    wire step_y = vertical_sum >= 11'(VIEW_HEIGHT);
    always_comb begin
        advancing = next_row;
        advancing_fraction = next_fraction;
        if (cy == 749) begin
            advancing = '0;
            advancing_fraction = '0;
            advancing.addr = vesa_active ? display.vesa.origin : {7'b0, display.origin};
            advancing.scan = display.preset_scan;
        end else begin
            advancing_fraction = 10'(vertical_sum - (step_y ? 11'(VIEW_HEIGHT) : 11'd0));
            if (step_y) begin
                advancing.y = next_row.y + 1'b1;
                if (!vesa_active && display.cga_interlace && next_row.y[0])
                    advancing.bank = !next_row.bank;
                if (vesa_active) begin
                    advancing.addr = next_row.addr + {7'b0, display.vesa.pitch};
                    advancing.bank = !next_row.bank;
                end else if (next_row.y == display.line_compare) begin
                    advancing.addr = '0;
                    advancing.scan = '0;
                    advancing.bank = !next_row.bank;
                    advancing.split = 1'b1;
                end else if (!display.double_scan || next_row.y[0]) begin
                    if (next_row.scan == display.max_scan) begin
                        advancing.addr = {7'b0, next_row.addr[15:0] + display.stride};
                        advancing.scan = '0;
                        advancing.bank = !next_row.bank;
                    end else
                        advancing.scan = next_row.scan + 1'b1;
                end
            end
        end
    end

    wire [15:0] cga_bank_offset = display.cga_1bpp ? 16'h2000 : 16'h1000;
    wire [15:0] row_start = row.addr[15:0] + {14'b0, display.byte_pan} +
                           (display.cga_interlace && row.y[1] ? cga_bank_offset : 16'b0);
    wire [15:0] fetch_start = advancing.addr[15:0] + {14'b0, display.byte_pan} +
                             (display.cga_interlace && advancing.y[1] ? cga_bank_offset : 16'b0);
    wire [8:0] groups = {1'b0, display.columns};
    wire [12:0] row_bytes = {2'b0, display.vesa.width} << pixel_shift;
    wire [8:0] packed_blocks = 9'((row_bytes + {9'b0, advancing.addr[3:0]} + 13'd15) >> 4);
    wire [8:0] legacy_blocks = 9'(({2'b0, groups} + {9'b0, fetch_start[1:0]} + 11'd5) >> 2);
    wire [27:4] row_block = vesa_active ? {VESA_VRAM_BASE[27:23], row.addr[22:4]} :
                                         {VGA_VRAM_BASE[27:18], row_start[15:2]};
    wire [27:4] fetch_block = vesa_active ? {VESA_VRAM_BASE[27:23], advancing.addr[22:4]} :
                                           {VGA_VRAM_BASE[27:18], fetch_start[15:2]};
    wire [8:0] fetch_blocks = vesa_active ? packed_blocks : legacy_blocks;

    // Look two pixel clocks ahead: the BRAM and palette pipeline takes three,
    // and hdmi.sv takes a position's colour one clock after the position.
    // At the left edge of a full-width frame this starts in horizontal blank.
    wire wraps_line = cx >= 11'(HDMI_LINE - 2);
    wire [10:0] render_x = wraps_line ? cx - 11'(HDMI_LINE - 2) : cx + 11'd2;
    wire render_y_visible = wraps_line ? cy < 719 || cy == 749 : cy < 10'(VIEW_HEIGHT);
    wire pixel_start = render_x == view_left;

    logic line_send;
    logic [33:0] line_command;
    logic [1:0] valid_banks;
    logic [27:4] bank_block [2];
    logic underrun_pixel;
    wire line_ack;
    wire row_ready = valid_banks[row.bank] && bank_block[row.bank] == row_block;
    always_ff @(posedge pixel_clk) begin
        if (pixel_reset) begin
            display <= '0;
            next_row <= '0;
            next_fraction <= '0;
            row <= '0;
            valid_banks <= '0;
            line_send <= 1'b0;
            underrun_pixel <= 1'b0;
        end else begin
            if (line_ack) begin
                if (line_send) begin
                    valid_banks[line_command[33]] <= 1'b1;
                    bank_block[line_command[33]] <= line_command[32:9];
                    line_send <= 1'b0;
                end
            end
            if (cx == 11'(HDMI_LINE - 3))
                row <= next_row;
            if (cx == 0) begin
                if (cy == 748) begin
                    display <= received;
                    valid_banks <= '0;
                end
                if (cy < 719 || cy == 749) begin
                    next_row <= advancing;
                    next_fraction <= advancing_fraction;
                    if (!line_ack && !line_send && enabled && (vesa_active ? row_bytes != 0 : groups != 0) &&
                        (!valid_banks[advancing.bank] || bank_block[advancing.bank] != fetch_block)) begin
                        line_command <= {advancing.bank, fetch_block, fetch_blocks};
                        valid_banks[advancing.bank] <= 1'b0;
                        line_send <= 1'b1;
                    end
                end
            end
            if (pixel_start && render_y_visible && enabled && !row_ready)
                underrun_pixel <= 1'b1;
        end
    end
    xpm_cdc_single #(.SRC_INPUT_REG(0)) underrun_crossing (
        .src_clk(pixel_clk), .src_in(underrun_pixel), .dest_clk(clk), .dest_out(underrun)
    );

    wire [27:4] first_block;
    wire [8:0] block_count;
    wire write_bank, request_received;
    logic loaded;
    logic [8:0] issued, returned;
    xpm_cdc_handshake #(.WIDTH(34), .DEST_EXT_HSK(1)) line_crossing (
        .src_clk(pixel_clk), .src_in(line_command), .src_send(line_send), .src_rcv(line_ack),
        .dest_clk(clk), .dest_out({write_bank, first_block, block_count}),
        .dest_req(request_received), .dest_ack(loaded)
    );
    assign read_cyc = request_received && !loaded;
    assign read_stb = read_cyc && issued < block_count;
    wire [22:4] block_offset = first_block[22:4] + {10'b0, issued};
    // Legacy VGA wraps its 16-bit plane address within its own VRAM region.
    assign read_addr = {first_block[27:23],
                        first_block[23] ? block_offset[22:18] : first_block[22:18],
                        block_offset[17:4]};
    // Each DDR3 reply is written a clock later from registers near the line
    // RAM. The pixel side sees loaded only after the handshake synchronizes
    // it, well after that write.
    (* ram_style = "block" *) logic [127:0] lines [1024];
    logic fill_we = 1'b0;
    logic [9:0] fill_addr;
    logic [127:0] fill_data;
    always_ff @(posedge clk) begin
        fill_we <= read_ack;
        fill_addr <= {write_bank, returned};
        fill_data <= read_data;
        if (fill_we)
            lines[fill_addr] <= fill_data;
    end
    always_ff @(posedge clk) begin
        if (reset || !request_received) begin
            issued <= '0;
            returned <= '0;
            loaded <= 1'b0;
        end else begin
            if (read_stb && !read_stall)
                issued <= issued + 1'b1;
            if (read_ack) begin
                returned <= returned + 1'b1;
                if (returned + 1'b1 == block_count)
                    loaded <= 1'b1;
            end
        end
    end

    // Plane 2 is mirrored into a pixel-clock read port for glyph lookup.
    // Its writes come from the same byte enables as the DDR3 transaction.
    wire [15:0] glyph_addr;
    logic [31:0] font_word;
    for (genvar lane = 0; lane < 4; lane++) begin : font_bytes
        (* ram_style = "block" *) logic [7:0] glyphs [16384];
        always_ff @(posedge clk)
            if (font_write && font_sel[lane])
                glyphs[font_block] <= font_data[8*lane +: 8];
        always_ff @(posedge pixel_clk)
            font_word[lane*8 +: 8] <= glyphs[glyph_addr[15:2]];
    end

    // Advance the source pixel by a fractional ratio for a 4:3 HDMI viewport.
    // Keep character and plane positions as counters to avoid pixel-rate divides.
    wire [3:0] char_dots = display.eight_dots ? 4'd8 : 4'd9;
    wire [4:0] dots_per_group = display.format == TEXT ? {1'b0, char_dots} :
                                display.format == INDEXED ? 5'd4 : 5'd8;
    wire [11:0] source_width = vesa_active ? {1'b0, display.vesa.width} :
                              display.format == TEXT ?
                              ({4'b0, display.columns} << 3) +
                                  (display.eight_dots ? 12'd0 : {4'b0, display.columns}) :
                              display.format == INDEXED ? {2'b0, display.columns, 2'b00} :
                                                         {1'b0, display.columns, 3'b000};
    wire [4:0] start_dot = row.split && display.reset_split_pan ? 5'd0 :
                           display.format == INDEXED ? {2'b0, display.pan[3:1]} :
                           display.format == TEXT && !display.eight_dots ?
                           (display.pan == 8 ? 5'd0 : {1'b0, display.pan} + 1'b1) :
                           {2'b0, display.pan[2:0]};
    logic [10:0] fraction;
    logic [8:0] column;
    logic [4:0] column_dot;
    logic [12:0] packed_offset;
    wire [12:0] packed_step = 13'd1 << pixel_shift;
    wire [12:0] packed_pixel = {9'b0, row.addr[3:0]} + (pixel_start ? 13'b0 : packed_offset);
    wire [11:0] horizontal_sum = {1'b0, fraction} + source_width;
    wire source_advance = horizontal_sum >= {1'b0, view_width};
    wire [8:0] fetch_column = pixel_start ? 9'b0 : column;
    wire [4:0] fetch_dot = pixel_start ? start_dot : column_dot;
    wire [8:0] line_group = fetch_column + {7'b0, row_start[1:0]};
    always_ff @(posedge pixel_clk) begin
        if (pixel_start) begin
            fraction <= vesa_active && source_width == {1'b0, view_width} ? 11'd0 : 11'(source_width);
            packed_offset <= source_width == {1'b0, view_width} ? packed_step : 13'd0;
            column <= '0;
            column_dot <= start_dot;
        end else if (render_x > view_left && render_x < view_end) begin
            fraction <= 11'(horizontal_sum - (source_advance ? {1'b0, view_width} : 12'd0));
            if (source_advance) begin
                packed_offset <= packed_offset + packed_step;
                if (column_dot + 1'b1 == dots_per_group) begin
                    column_dot <= '0;
                    column <= column + 1'b1;
                end else
                    column_dot <= column_dot + 1'b1;
            end
        end
    end

    logic [127:0] line_q;
    logic [1:0] lane_q;
    logic [4:0] dot_q, row_scan_q;
    logic cursor_q;
    wire [31:0] planes = line_q[lane_q*32 +: 32];
    wire [7:0] character = planes[7:0], attribute = planes[15:8];
    wire [2:0] font = attribute[3] ? display.font_a : display.font_b;
    assign glyph_addr = {font, character, row_scan_q};
    logic [1:0] glyph_lane;
    logic [7:0] attr_q, index_q;
    logic [23:0] direct_color, direct_rgb;
    logic [4:0] glyph_dot;
    logic line_graphic, cursor_d;
    logic [4:0] blink_frames;
    logic [2:0] visible;
    wire [7:0] glyph = font_word[glyph_lane*8 +: 8];
    wire ink = glyph_dot == 8 ? line_graphic && glyph[0] : glyph[~glyph_dot[2:0]];
    wire foreground = (ink && !(display.blink && attr_q[7] && blink_frames[4])) ||
                      (cursor_d && !blink_frames[4]);
    wire font_intensity = display.font_a == display.font_b && attr_q[3];
    wire [3:0] text_color = foreground ? {font_intensity, attr_q[2:0]} :
                                         {attr_q[7] && !display.blink, attr_q[6:4]};
    wire [2:0] bit_in_plane = ~dot_q[2:0];
    wire [3:0] planar_color = {planes[{2'd3, bit_in_plane}], planes[{2'd2, bit_in_plane}],
                               planes[{2'd1, bit_in_plane}], planes[{2'd0, bit_in_plane}]};
    wire [7:0] cga_byte = (!display.cga_1bpp && dot_q[2]) ? planes[15:8] : planes[7:0];
    wire [15:0] rgb565 = dot_q[1] ? planes[31:16] : planes[15:0];
    wire [3:0] attr_index = (display.format == TEXT ? text_color : index_q[3:0]) & display.plane_enable;
    wire [5:0] mapped_color = display.attribute_palette[6*attr_index +: 6];
    assign pixel_index = display.dac_mask & (vesa_active || display.format == INDEXED ? index_q :
        {display.color_select[3:2],
         display.select_palette_high ? display.color_select[1:0] : mapped_color[5:4],
         mapped_color[3:0]});

    always_ff @(posedge pixel_clk) begin
        line_q <= lines[{row.bank, vesa_active ? packed_pixel[12:4] : {3'b0, line_group[7:2]}}];
        lane_q <= vesa_active ? packed_pixel[3:2] : line_group[1:0];
        dot_q <= vesa_active ? {3'b0, packed_pixel[1:0]} : fetch_dot;
        row_scan_q <= row.scan;
        cursor_q <= !display.cursor_disable &&
                    row_start + {7'b0, fetch_column} == display.cursor + {14'b0, display.cursor_skew} &&
                    row.scan >= display.cursor_start && row.scan <= display.cursor_end;
        glyph_lane <= glyph_addr[1:0];
        cursor_d <= cursor_q;
        glyph_dot <= dot_q;
        attr_q <= attribute;
        line_graphic <= display.line_graphics && character[7:5] == 3'b110;
        if (vesa_active)
            index_q <= planes[8*dot_q[1:0] +: 8];
        else
            case (display.format)
                INDEXED: index_q <= planes[8*dot_q[1:0] +: 8];
                CGA: index_q <= display.cga_1bpp ? {7'b0, cga_byte[~dot_q[2:0]]} :
                                                  {6'b0, cga_byte[{~dot_q[1:0], 1'b0} +: 2]};
                default: index_q <= {4'b0, planar_color};
            endcase
        direct_color <= display.vesa.format == VESA_RGB565 ?
                        {rgb565[15:11], rgb565[15:13], rgb565[10:5], rgb565[10:9], rgb565[4:0], rgb565[4:2]} :
                        planes[23:0];
        direct_rgb <= direct_color;
        if (pixel_reset) begin
            visible <= '0;
            blink_frames <= '0;
        end else begin
            visible <= {visible[1:0], enabled && row_ready && render_y_visible &&
                        render_x >= view_left && render_x < view_end};
            if (cx == 0 && cy == 0)
                blink_frames <= blink_frames + 1'b1;
        end
    end

    logic any_color, visible_frame;
    always_ff @(posedge pixel_clk) begin
        if (pixel_reset) begin
            any_color <= 1'b0;
            visible_frame <= 1'b0;
        end else if (cx == 0 && cy == 0) begin
            visible_frame <= any_color;
            any_color <= 1'b0;
        end else if (|rgb)
            any_color <= 1'b1;
    end
    xpm_cdc_single #(.SRC_INPUT_REG(0)) visible_crossing (
        .src_clk(pixel_clk), .src_in(visible_frame), .dest_clk(clk), .dest_out(frame_visible)
    );

    wire [23:0] palette_rgb = {expand_dac(pixel_color[17:12]), expand_dac(pixel_color[11:6]),
                               expand_dac(pixel_color[5:0])};
    assign rgb = visible[2] ? (vesa_active && display.vesa.format != VESA_INDEXED ? direct_rgb : palette_rgb) : 24'b0;
endmodule
