// The pixel side of the display: asks for the rows, and makes the pixels from them.
//
// There are two line buffers, so the next row can be read while one is displayed. The filters
// also need the rows above it. These are kept in a small memory, as colours: the lowest row is
// always the one from the line buffer, and is copied there when the display moves on to the
// next.
module display_pixels
    import display_pkg::*, view_pkg::*;
#(
    parameter bit WITH_HQ4X = 1, WITH_CRT = 1, WITH_VOODOO = 0
) (
    input  wire hdmi_pkg::video_mode_t mode,

    // From and to display_rows.sv, which explains them
    input  wire clk,
    output wire vblank_pixel, take_pixel, row_request_pixel,
    output logic row_first,
    output logic [4:0] row_steps,
    input  wire taken, row_done,
    input  wire row_t row,
    input  wire settings_t active,
    input  wire pointer_t pointer,
    input  wire raster_t raster,
    input  wire [10:0] last_column, last_row,
    input  wire direct, hq4x, crt, crt_lines,
    input  wire reply,
    input  wire [9:0] fill_address,
    input  wire [127:0] reply_data,
    output wire urgent_pixel, underrun_pixel,

    input  wire font_write,
    input  wire [17:4] font_address,
    input  wire [3:0] font_select,
    input  wire [31:0] font_data,
    input  wire crt_write,
    input  wire [4:0] crt_address,
    input  wire [15:0] crt_data,
    input  wire gamma_write,
    input  wire [5:0] gamma_address,
    input  wire [23:0] gamma_data,

    input  wire pixel_clk, pixel_reset,
    input  wire [12:0] cx,
    input  wire [11:0] cy,
    output wire [23:0] rgb,
    output logic [15:0] frame,
    output logic [7:0] palette_index,
    input  wire [17:0] palette_color
);
    localparam int STAGES = 16;                 // From the source position to the pixel from memory
    localparam int FILTER_STAGES = 3;           // hq4x has 4 more
    localparam int HQ4X_STAGES = WITH_HQ4X ? 4 : 0;
    localparam int CRT_STAGES = WITH_CRT ? 7 : 0;
    localparam int OUTPUT_STAGES = STAGES + FILTER_STAGES + CRT_STAGES;
    localparam int PRIME = 12;                  // Room for three steps of 4 cycles

    wire is_taken, is_done;
    display_sync taken_sync (.clk(pixel_clk), .in(taken), .out(is_taken));
    display_sync done_sync (.clk(pixel_clk), .in(row_done), .out(is_done));

    logic take, ready, showing;                 // The settings are there, and show a picture
    wire frame_start, line_start, go_first, row_step, row_change, row_shown;
    wire pixel_soon, pixel_first, inside1;
    wire [3:0] advance1;
    wire [2:0] x_part4, y_part, y_middle;
    wire filtered = !direct;
    logic hq4x_active;
    always_ff @(posedge pixel_clk) begin
        showing <= ready && active.enabled && !frame_start;
        hq4x_active <= ready && active.enabled && hq4x && !frame_start;
    end
    view_scan #(.LEAD(OUTPUT_STAGES + 1), .PRIME(PRIME), .MORE_LEAD(HQ4X_STAGES)) scan (
        .pixel_clk(pixel_clk), .pixel_reset(pixel_reset), .cx(cx), .cy(cy),
        .h_total(mode.h_total), .v_total(mode.v_total),
        .raster(raster), .centered(hq4x_active), .enabled(showing),
        .frame_start(frame_start), .line_start(line_start), .row_first(go_first), .row_step(row_step),
        .row_change(row_change), .row_shown(row_shown), .y_part(y_part), .y_middle(y_middle),
        .pixel_soon(pixel_soon), .pixel_first(pixel_first), .inside_view(inside1), .advance(advance1),
        .x_part(x_part4)
    );

    // Rows. The one for the next line is read while the current one is displayed.
    //
    // Filters work on the row above the one from the line buffer. So their first row is read
    // as soon as the settings are there, and is on its own in the line above the picture. After
    // the last row, the line buffer stays as it is.

    row_t shown;
    logic row_wanted, row_request, underrun, urgent, vblank;
    logic wanted_first;                         // With the next request
    logic [4:0] wanted_steps;
    logic [10:0] rows_left;
    logic row_moved;
    logic keep_row;                             // Copy the row from the line buffer
    logic centre_half;                          // Half of the memory for rows that has the centre row
    logic above_picture, first_row;
    wire settings_arrive = take && is_taken;
    wire restart_rows = filtered ? settings_arrive : go_first;
    wire next_row = filtered ? (go_first || row_step) && rows_left != 0 : row_step;
    wire read_row = filtered ? (settings_arrive && active.enabled) || (row_change && row_moved) : row_change;
    wire send_row = row_wanted && !row_request && !is_done;
    always_ff @(posedge pixel_clk) begin
        if (frame_start) begin
            take <= 1'b1;
            ready <= 1'b0;
        end else if (settings_arrive) begin
            take <= 1'b0;
            ready <= 1'b1;
            frame <= frame + 1'b1;
        end

        if (restart_rows) begin
            wanted_first <= 1'b1;
            wanted_steps <= '0;
            rows_left <= last_row;
            row_moved <= 1'b0;
        end else if (next_row) begin
            if (send_row) wanted_first <= 1'b0;
            wanted_steps <= (send_row ? 5'd0 : wanted_steps) + 1'b1;
            rows_left <= rows_left - 1'b1;
            row_moved <= 1'b1;
        end else begin
            if (row_change) row_moved <= 1'b0;
            if (send_row) begin
                wanted_first <= 1'b0;
                wanted_steps <= '0;
            end
        end
        if (send_row) begin
            row_request <= 1'b1;
            row_first <= wanted_first;
            row_steps <= wanted_steps;
        end else if (is_done)
            row_request <= 1'b0;
        if (read_row) row_wanted <= 1'b1;
        else if (send_row) row_wanted <= 1'b0;

        if (line_start) begin
            if (!row_wanted && !row_request) shown <= row;
            else if (row_shown) underrun <= 1'b1;
        end
        urgent <= (row_wanted || row_request) && cx[12:2] >= mode.h_total[12:4];
        vblank <= cy >= mode.v_active;

        above_picture <= go_first || (above_picture && !line_start);
        if (line_start) begin
            keep_row <= 1'b0;
            if (keep_row) begin
                centre_half <= !centre_half;
                first_row <= above_picture;
            end
        end else if (row_change)
            keep_row <= filtered;

        if (pixel_reset) begin
            take <= 1'b0;
            ready <= 1'b0;
            row_wanted <= 1'b0;
            row_request <= 1'b0;
            underrun <= 1'b0;
            vblank <= 1'b0;
            keep_row <= 1'b0;
            centre_half <= 1'b0;
            frame <= '0;
        end
    end
    assign {take_pixel, row_request_pixel, vblank_pixel} = {take, row_request, vblank};
    assign {urgent_pixel, underrun_pixel} = {urgent, underrun};

    // Position in the source. The number at the end of each name is the pipeline stage.
    //
    // For filters, the position is two or three pixels ahead, see pixel_filter.sv. They start with
    // the first pixel, which is repeated to the left of the picture. The last one is repeated to
    // the right.

    wire text = active.format == TEXT;
    wire packed_pixels = active.format >= INDEXED;
    wire direct_color = active.format >= RGB555;
    logic [10:0] source_x1;
    logic [PRIME-1:0] soon_delay;
    wire prime = filtered && (pixel_soon || soon_delay[3] || soon_delay[7] ||
                              (soon_delay[9] && !hq4x_active) || pixel_first);
    wire x_first = filtered ? pixel_soon : pixel_first;
    wire x_moves = filtered && source_x1 == last_column ? 1'b0 :
                   advance1 != 0 || (prime && !soon_delay[3]);
    wire [3:0] x_step = prime ? 4'd1 : advance1;
    // From the cycle before stage 1 on: the filter moves on, and the pixel for it is a new one
    logic [STAGES:1] shift, changed;
    logic first1;
    logic [3:0] step1;
    logic [12:0] offset2, position3;
    logic [9:0] column2;
    logic [3:0] dot2;
    wire [4:0] next_dot2 = dot2 + step1;        // Less than two characters
    wire next_column2 = next_dot2 >= (text && !active.eight_dots ? 5'd9 : 5'd8);
    logic cursor3;
    always_ff @(posedge pixel_clk) begin
        soon_delay <= PRIME'({soon_delay, pixel_soon});
        shift <= STAGES'({shift, prime || advance1 != 0});
        changed <= STAGES'({changed, x_first || x_moves});
        if (x_first) source_x1 <= '0;
        else if (x_moves) source_x1 <= source_x1 + x_step;
        first1 <= x_first;
        step1 <= x_moves ? x_step : 4'd0;

        if (first1) begin
            offset2 <= '0;
            column2 <= '0;
            dot2 <= shown.first_dot;
        end else begin
            offset2 <= offset2 + (active.format == INDEXED ? 6'(step1) : active.format == XRGB8888 ? {step1, 2'b0} :
                                                                         6'({step1, 1'b0}))
                               + (active.format == RGB888 ? step1 : 4'd0);
            column2 <= column2 + next_column2;
            dot2 <= !next_column2 ? next_dot2[3:0] : text && !active.eight_dots ? 4'(next_dot2 - 5'd9) :
                                                                                  {1'b0, next_dot2[2:0]};
        end

        position3 <= shown.first_byte + (packed_pixels ? offset2 : {1'b0, column2, 2'b0});
        cursor3 <= shown.cursor_on && column2 == shown.cursor_column;
    end

    // Pointer. Its pattern is read before the first pixel of the line.

    logic [31:0] data6 [4];                     // From the line buffers
    logic [127:0] pattern;
    wire [10:0] source_x3;
    logic [11:0] pointer_x4;
    logic [6:0] pattern_column5;
    logic in_pattern5, in_pattern6, in_pattern7, and7, xor7;
    logic [3:0] and6, xor6;
    logic [1:0] pattern_word6;
    logic [4:1] line_start_delay;
    display_delay #(.WIDTH(11), .CYCLES(2)) pointer_x_delay (.clk(pixel_clk), .in(source_x1), .out(source_x3));
    always_ff @(posedge pixel_clk) begin
        line_start_delay <= {line_start_delay[3:1], line_start};
        if (line_start_delay[4]) pattern <= {data6[3], data6[2], data6[1], data6[0]};
        pointer_x4 <= {1'b0, source_x3} - {1'b0, pointer.x};
        pattern_column5 <= {1'b0, pointer_x4[5:0]} + {1'b0, pointer.first_column};
        in_pattern5 <= shown.pointer_on && pointer_x4[11:6] == 0;
        for (int i = 0; i < 4; i++) begin
            and6[i] <= pattern[{2'(i), 1'b0, pattern_column5[3], ~pattern_column5[2:0]}];
            xor6[i] <= pattern[{2'(i), 1'b1, pattern_column5[3], ~pattern_column5[2:0]}];
        end
        pattern_word6 <= pattern_column5[5:4];
        in_pattern6 <= in_pattern5 && !pattern_column5[6];
        and7 <= and6[pattern_word6];
        xor7 <= xor6[pattern_word6];
        in_pattern7 <= in_pattern6;
    end
    // MS-Windows: AND 0 shows a colour, AND and XOR 1 the inverted pixel. X11: AND 1 shows a colour.
    wire paint7 = in_pattern7 && (pointer.x11 ? and7 : !and7);
    wire invert7 = in_pattern7 && !pointer.x11 && and7 && xor7;
    wire paint8, foreground8, invert15;
    display_delay #(.WIDTH(2), .CYCLES(1)) paint_delay (
        .clk(pixel_clk), .in({paint7, xor7}), .out({paint8, foreground8})
    );
    display_delay #(.CYCLES(8)) invert_delay (.clk(pixel_clk), .in(invert7), .out(invert15));

    // Line buffers. A pixel can start in the last bytes of a block, so each group of 4 bytes has
    // its own address.

    for (genvar i = 0; i < 4; i++) begin : line_buffer
        (* ram_style = "block" *) logic [31:0] lines [1024];
        logic [9:0] address4;
        logic [31:0] data5;
        always_ff @(posedge clk) if (reply) lines[fill_address] <= reply_data[32*i +: 32];
        always_ff @(posedge pixel_clk) begin
            address4 <= line_start_delay[1] ? {shown.pointer_row[5], 4'b1111, shown.pointer_row[4:0]} :
                                              {shown.buffer, position3[12:4] + 9'(i < position3[3:2])};
            data5 <= lines[address4];
            data6[i] <= data5;
        end
    end
    wire [3:0] position6;
    logic [1:0] position7;
    logic [31:0] word7, word8;
    display_delay #(.WIDTH(4), .CYCLES(3)) position_delay (.clk(pixel_clk), .in(position3[3:0]), .out(position6));
    always_ff @(posedge pixel_clk) begin
        for (int i = 0; i < 4; i++)
            word7[8*i +: 8] <= data6[position6[3:2] + 2'(i < position6[1:0])][8*i +: 8];
        position7 <= position6[1:0];
        for (int i = 0; i < 4; i++)
            word8[8*i +: 8] <= word7[{2'(i) + position7, 3'b0} +: 8];
    end

    // Colours of the formats

    // Value * 255 / 31 and value * 255 / 63, as tables for what comes below the value itself
    function automatic logic [31:0][2:0] make_low5();
        for (int i = 0; i < 32; i++) make_low5[i] = 3'(i * 7 / 31);
    endfunction
    function automatic logic [63:0][1:0] make_low6();
        for (int i = 0; i < 64; i++) make_low6[i] = 2'(i / 21);
    endfunction
    localparam logic [31:0][2:0] LOW5 = make_low5();
    localparam logic [63:0][1:0] LOW6 = make_low6();
    function automatic logic [7:0] expand5(input logic [4:0] value);
        return {value, LOW5[value]};
    endfunction
    function automatic logic [7:0] expand6(input logic [5:0] value);
        return {value, LOW6[value]};
    endfunction

    wire [3:0] dot8;
    wire cursor8;
    display_delay #(.WIDTH(4), .CYCLES(6)) dot_delay (.clk(pixel_clk), .in(dot2), .out(dot8));
    display_delay #(.CYCLES(5)) cursor_delay (.clk(pixel_clk), .in(cursor3), .out(cursor8));
    wire [2:0] bit8 = ~dot8[2:0];
    wire [7:0] cga_byte8 = dot8[2] && !active.one_bit ? word8[15:8] : word8[7:0];
    logic [15:0] glyph9;                        // Address of its row in the fonts
    logic [23:0] color9, color10;
    always_ff @(posedge pixel_clk) begin
        glyph9 <= {word8[11] ? active.font_a : active.font_b, word8[7:0], shown.scan};
        case (active.format)
            TEXT: color9 <= {10'b0, active.line_graphics && word8[7:5] == 3'b110, cursor8, dot8, word8[15:8]};
            PLANAR: color9 <= {20'b0, word8[{2'd3, bit8}], word8[{2'd2, bit8}], word8[{2'd1, bit8}], word8[{2'd0, bit8}]};
            CGA: color9 <= active.one_bit ? {23'b0, cga_byte8[bit8]} : {22'b0, cga_byte8[{bit8[1:0], 1'b0} +: 2]};
            default: color9 <= !paint8 ? word8[23:0] : foreground8 ? pointer.foreground : pointer.background;
        endcase
        case (active.format)
            RGB555: color10 <= {expand5(color9[14:10]), expand5(color9[9:5]), expand5(color9[4:0])};
            RGB565: color10 <= {expand5(color9[15:11]), expand6(color9[10:5]), expand5(color9[4:0])};
            default: color10 <= color9;
        endcase
    end

    // Text, with the attribute controller of a VGA

    logic [31:0] glyphs10, glyphs11;
    logic [1:0] glyph_lane10, glyph_lane11;
    for (genvar i = 0; i < 4; i++) begin : font
        (* ram_style = "block" *) logic [7:0] rows [16384];
        always_ff @(posedge clk) if (font_write && font_select[i]) rows[font_address] <= font_data[8*i +: 8];
        always_ff @(posedge pixel_clk) begin
            glyphs10[8*i +: 8] <= rows[glyph9[15:2]];
            glyphs11[8*i +: 8] <= glyphs10[8*i +: 8];
        end
    end
    wire [13:0] text11;
    wire [23:0] color13, color15;
    display_delay #(.WIDTH(14)) text_delay (.clk(pixel_clk), .in(color10[13:0]), .out(text11));
    display_delay #(.WIDTH(24), .CYCLES(3)) color_delay (.clk(pixel_clk), .in(color10), .out(color13));
    if (WITH_VOODOO) begin : with_gamma         // Takes as long as the palette
        wire [23:0] color14;
        display_delay #(.WIDTH(24)) direct_delay (.clk(pixel_clk), .in(color13), .out(color14));
        voodoo_gamma gamma (
            .write_clk(clk), .write(gamma_write), .write_address(gamma_address), .write_data(gamma_data),
            .clk(pixel_clk), .enabled(active.voodoo), .rgb_in(color10), .plain(color14), .rgb(color15)
        );
    end else begin : without_gamma
        display_delay #(.WIDTH(24), .CYCLES(2)) direct_delay (.clk(pixel_clk), .in(color13), .out(color15));
    end
    wire [3:0] dot11 = text11[11:8];
    wire [7:0] glyph11 = glyphs11[8*glyph_lane11 +: 8];
    logic ink12, cursor12;
    logic [7:0] attribute12;
    // Characters blink every 16 frames, the cursor every 8.
    wire foreground12 = (ink12 && !(active.blink && attribute12[7] && frame[4])) || (cursor12 && !frame[3]);
    logic [3:0] text_color13;
    wire [3:0] plane_color13 = (text ? text_color13 : color13[3:0]) & active.plane_enable;
    wire [5:0] mapped13 = active.attribute_palette[6*plane_color13 +: 6];
    logic [23:0] pixel16;
    always_ff @(posedge pixel_clk) begin
        {glyph_lane11, glyph_lane10} <= {glyph_lane10, glyph9[1:0]};
        ink12 <= dot11[3] ? text11[13] && glyph11[0] : glyph11[~dot11[2:0]];
        cursor12 <= text11[12];
        attribute12 <= text11[7:0];
        text_color13 <= foreground12 ? attribute12[3:0] : {attribute12[7] && !active.blink, attribute12[6:4]};
        palette_index <= active.dac_mask & (packed_pixels ? color13[7:0] :
            {active.color_select[3:2], active.select_palette_high ? active.color_select[1:0] : mapped13[5:4], mapped13[3:0]});
        pixel16 <= (direct_color ? color15 : {expand6(palette_color[17:12]), expand6(palette_color[11:6]),
                                              expand6(palette_color[5:0])}) ^ {24{invert15}};
    end

    // The rows above. Sharp bilinear only needs one, hq4x two of up to 1024 pixels.

    (* ram_style = "block" *) logic [23:0] rows [2048];
    logic [23:0] centre_read, centre16, above_read, above16;
    wire [10:0] source_x14, source_x16;
    display_delay #(.WIDTH(11), .CYCLES(13)) source_x_delay (.clk(pixel_clk), .in(source_x1), .out(source_x14));
    display_delay #(.WIDTH(11), .CYCLES(2)) copy_x_delay (.clk(pixel_clk), .in(source_x14), .out(source_x16));
    wire copy = changed[16] && keep_row;
    wire above_half = first_row ? centre_half : !centre_half;
    wire [10:0] centre_address = {hq4x_active ? centre_half : source_x14[10], source_x14[9:0]};
    wire [10:0] other_address = copy ? {hq4x_active ? !centre_half : source_x16[10], source_x16[9:0]} :
                                       {above_half, source_x14[9:0]};
    always_ff @(posedge pixel_clk) begin
        if (changed[14]) centre_read <= rows[centre_address];
        if (shift[15] || changed[15]) centre16 <= centre_read;
    end
    always_ff @(posedge pixel_clk) begin
        if (copy) rows[other_address] <= pixel16;
        else if (changed[14]) above_read <= rows[other_address];
        if (shift[15] || changed[15]) above16 <= above_read;
    end

    // Scaling

    localparam int FILTERED = STAGES + FILTER_STAGES;
    wire [2:0] x_part16;
    display_delay #(.WIDTH(3), .CYCLES(12)) part_delay (.clk(pixel_clk), .in(x_part4), .out(x_part16));
    wire inside_plain, inside_hq4x;
    display_delay #(.CYCLES(FILTERED - 2)) inside_delay (.clk(pixel_clk), .in(inside1), .out(inside_plain));
    display_delay #(.CYCLES(4)) inside_delay_hq4x (.clk(pixel_clk), .in(inside_plain), .out(inside_hq4x));
    wire [23:0] scaled;
    pixel_filter #(.WITH_HQ4X(WITH_HQ4X)) filter (
        .clk(pixel_clk), .step(shift[STAGES-1]), .next_column({pixel16, centre16, above16}),
        .direct(direct), .use_hq4x(hq4x_active), .x_part(x_part16), .y_part(y_part),
        .visible(hq4x_active ? inside_hq4x : inside_plain), .rgb(scaled)
    );

    if (WITH_CRT) begin : tube
        localparam int FIRST = PRIME + FILTERED;
        logic crt_active;
        wire first_plain, first_hq4x;
        always_ff @(posedge pixel_clk) crt_active <= showing && crt;
        display_delay #(.CYCLES(FIRST)) first_delay (.clk(pixel_clk), .in(line_start), .out(first_plain));
        display_delay #(.CYCLES(4)) first_delay_hq4x (.clk(pixel_clk), .in(first_plain), .out(first_hq4x));
        crt_look look (
            .write_clk(clk), .write(crt_write), .write_address(crt_address), .write_data(crt_data),
            .clk(pixel_clk), .enabled(crt_active), .lines(crt_lines), .y_middle(y_middle),
            .first(hq4x_active ? first_hq4x : first_plain), .rgb_in(scaled), .rgb(rgb)
        );
    end else
        assign rgb = scaled;
endmodule
