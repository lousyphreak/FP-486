// The memory side of the display: takes the settings, steps through the rows, and reads them.
//
// Everything that goes to the pixel clock domain from here stays the same while it is used
// there: the settings and the geometry from taken until the next take, a row from row_done
// until the next row_request. So these need no registers there.
module display_rows
    import display_pkg::*, view_pkg::*;
#(
    parameter bit WITH_HQ4X = 1, WITH_CRT = 1, WITH_VOODOO = 0
) (
    input  wire clk, restart,
    input  wire hdmi_pkg::video_mode_t mode,
    input  wire settings_t settings,

    // From the pixel clock domain. Each request stays until it is answered, and the answer
    // until the request ends.
    input  wire vblank_pixel, take_pixel, row_request_pixel,
    input  wire row_first,              // Go to the first row instead
    input  wire [4:0] row_steps,        // Rows to go on
    output wire vblank,
    output logic taken, row_done,
    output row_t row,

    output settings_t active,           // Without the pointer
    output pointer_t pointer,
    output view_t view,
    output raster_t raster,
    output logic [10:0] last_column, last_row,
    output logic direct, hq4x, crt, crt_lines,      // No filter at all, hq4x instead of sharp bilinear

    output wire request,
    input  wire request_ready,
    output logic [22:4] request_address,
    output wire [4:0] request_count,
    output wire read_voodoo,
    input  wire reply,
    output wire [9:0] fill_address      // Where a reply goes in the line buffers
);
    wire take, row_request;
    display_sync vblank_sync (.clk(clk), .in(vblank_pixel), .out(vblank));
    display_sync take_sync (.clk(clk), .in(take_pixel), .out(take));
    display_sync row_sync (.clk(clk), .in(row_request_pixel), .out(row_request));

    // Settings and geometry

    wire packed_pixels = active.format >= INDEXED;
    wire [5:0] repeats = active.format == TEXT || active.format == CGA ? {5'b0, active.double_scan} :
                         active.double_scan ? {active.last_scan, 1'b1} : {1'b0, active.last_scan};

    // Modes with pixels that are not square. For CTA-861, the VIC tells the shape of the screen.
    // 350 and 400 lines come from VGA, which was always 4:3.
    logic [12:0] screen_aspect_width;
    logic [11:0] screen_aspect_height;
    always_ff @(posedge clk)
        case (mode.video_id_code)
            2, 17: {screen_aspect_width, screen_aspect_height} <= {13'd4, 12'd3};
            3, 18: {screen_aspect_width, screen_aspect_height} <= {13'd16, 12'd9};
            default: {screen_aspect_width, screen_aspect_height} <=
                mode.v_active == 350 || mode.v_active == 400 ? {13'd4, 12'd3} : {mode.h_active, mode.v_active};
        endcase

    logic calculate, taking;
    wire geometry_done;
    wire [10:0] row_count;
    view_geometry geometry (
        .clk(clk), .reset(restart), .start(calculate), .done(geometry_done),
        .screen_width(mode.h_active), .screen_height(mode.v_active), .screen_lines(mode.v_total),
        .screen_aspect_width(screen_aspect_width), .screen_aspect_height(screen_aspect_height),
        .source_width(active.width), .scan_lines(active.height), .repeats(repeats),
        .square_pixels(active.square_pixels), .rows(row_count), .view(view), .raster(raster)
    );
    // Filters only work for pictures that do not shrink
    wire x_shrinks = raster.x_step > 1 || (raster.x_step == 1 && raster.x_rest != 0);
    wire y_shrinks = raster.y_step > 1 || (raster.y_step == 1 && raster.y_rest != 0);
    always_ff @(posedge clk) begin
        calculate <= 1'b0;
        if (!take)
            taken <= 1'b0;
        else if (!taken && !taking) begin
            active <= settings;
            calculate <= 1'b1;
            taking <= 1'b1;
        end else if (geometry_done) begin
            taking <= 1'b0;
            taken <= 1'b1;
            last_column <= 11'(active.width - 1'b1);
            last_row <= row_count - 1'b1;
            direct <= active.filter == NEAREST || x_shrinks || y_shrinks;
            hq4x <= WITH_HQ4X && active.filter == HQ4X && active.width <= 1024 && raster.y_step == 0 &&
                    raster.x_step == 0 && {raster.x_rest, 2'b0} <= raster.width;
            crt <= WITH_CRT && active.crt;
            crt_lines <= raster.y_step == 0 && raster.y_rest + {raster.y_rest, 1'b0} <= raster.height;
        end
        if (restart) begin
            taking <= 1'b0;
            taken <= 1'b0;
        end
    end

    // Row addresses, one scan line per cycle as the CRT controller does

    typedef enum logic [2:0] {IDLE, STEP, ADDRESS, PREPARE, READ, DONE, PATTERN} state_t;
    state_t state;
    logic [22:0] address, start;
    logic [10:0] y;
    logic [4:0] scan;
    logic split;
    logic [4:0] steps;
    logic [5:0] lines;                  // Left in this step
    logic pattern_wanted, last_vblank;

    function automatic logic [22:0] add(input logic [22:0] base, input logic [15:0] offset, input logic wrap);
        logic [22:0] sum;
        sum = base + 23'(offset);
        return wrap ? {base[22:18], sum[17:0]} : sum;
    endfunction

    wire [1:0] pan_bytes = packed_pixels && !(split && active.split_unpanned) ? active.pan[2:1] : 2'd0;
    logic [13:0] row_bytes;
    always_comb
        case (active.format)
            INDEXED: row_bytes = {2'b0, active.width};
            RGB555, RGB565: row_bytes = {1'b0, active.width, 1'b0};
            RGB888: row_bytes = {1'b0, active.width, 1'b0} + {2'b0, active.width};
            XRGB8888: row_bytes = {active.width, 2'b0};
            default: row_bytes = {2'b0, active.columns, 2'b0} + 14'd4;      // One more for panning
        endcase
    // The end of each buffer has the pattern of the pointer.
    localparam int MAX_BLOCKS = 480;
    wire [14:0] row_end = {1'b0, row_bytes} + 15'(start[3:0]) + 15'(pan_bytes) + 15'd15;
    logic buffer, loaded;
    logic [22:0] loaded_start;
    logic [8:0] blocks, returned;       // To request, and already there
    logic [8:0] wanted;

    wire [15:0] cursor_offset = active.cursor - start[17:2];
    wire [11:0] pointer_y = {1'b0, y} - {1'b0, pointer.y};
    wire [6:0] pointer_row = {1'b0, pointer_y[5:0]} + {1'b0, pointer.first_row};

    // Reads
    wire [7:0] to_border = 8'd128 - {1'b0, request_address[10:4]};
    wire [7:0] run_left = blocks < 16 ? blocks[7:0] : 8'd16;
    assign request_count = to_border < run_left ? to_border[4:0] : run_left[4:0];
    assign request = blocks != 0 && !restart;
    // The pointer's pattern is read before the settings are taken, when the
    // picture before may still be the Voodoo's.
    assign read_voodoo = WITH_VOODOO && active.voodoo && state != PATTERN;
    assign fill_address = state == PATTERN ? {returned[5], 4'b1111, returned[4:0]} : {buffer, returned};

    always_ff @(posedge clk) begin
        last_vblank <= vblank;
        if (vblank && !last_vblank) begin
            pointer <= settings.pointer;
            pattern_wanted <= settings.pointer.enable;
        end

        if (request && request_ready) begin
            request_address <= 19'(add({request_address, 4'b0}, {7'b0, request_count, 4'b0},
                                       active.wrap && state != PATTERN) >> 4);
            blocks <= blocks - 9'(request_count);
        end
        if (reply) returned <= returned + 1'b1;

        case (state)
            IDLE:
                if (pattern_wanted) begin
                    pattern_wanted <= 1'b0;
                    request_address <= {pointer.pattern, 6'b0};
                    blocks <= 9'd64;
                    wanted <= 9'd64;
                    returned <= '0;
                    state <= PATTERN;
                end else if (row_request) begin
                    steps <= row_steps;
                    lines <= repeats;
                    if (row_first) begin
                        address <= active.origin;
                        y <= '0;
                        scan <= active.first_scan;
                        split <= 1'b0;
                        loaded <= 1'b0;
                    end
                    state <= row_first || row_steps == 0 ? ADDRESS : STEP;
                end
            STEP: begin
                y <= y + 1'b1;
                if (y == active.split_line) begin
                    address <= '0;
                    scan <= '0;
                    split <= 1'b1;
                end else if (!active.double_scan || y[0]) begin
                    if (scan == active.last_scan) begin
                        address <= add(address, active.pitch, active.wrap);
                        scan <= '0;
                    end else
                        scan <= scan + 1'b1;
                end
                lines <= lines - 1'b1;
                if (lines == 0) begin
                    lines <= repeats;
                    steps <= steps - 1'b1;
                    if (steps == 1) state <= ADDRESS;
                end
            end
            ADDRESS: begin
                start <= add(address, active.format == CGA && active.interleaved && scan[0] ?
                                      (active.one_bit ? 16'h8000 : 16'h4000) : 16'h0, active.wrap);
                state <= PREPARE;
            end
            PREPARE: begin
                row.first_byte <= 5'(start[3:0]) + 5'(pan_bytes);
                row.first_dot <= split && active.split_unpanned ? 4'd0 :
                                 active.format == TEXT && !active.eight_dots ?
                                     (active.pan == 8 ? 4'd0 : active.pan + 1'b1) : {1'b0, active.pan[2:0]};
                row.scan <= scan;
                row.cursor_on <= active.cursor_on && cursor_offset < 1024 &&
                                 scan >= active.cursor_start && scan <= active.cursor_end;
                row.cursor_column <= cursor_offset[9:0];
                row.pointer_on <= pointer.enable && packed_pixels && !(WITH_VOODOO && active.voodoo) && pointer_y < 64 && pointer_row < 64;
                row.pointer_row <= pointer_row[5:0];
                state <= DONE;
                // Scan lines of text and repeated rows are already there.
                if (!loaded || loaded_start != start) begin
                    buffer <= !buffer;
                    row.buffer <= !buffer;
                    loaded <= 1'b1;
                    loaded_start <= start;
                    request_address <= start[22:4];
                    blocks <= row_end[14:4] > MAX_BLOCKS ? 9'(MAX_BLOCKS) : row_end[12:4];
                    wanted <= row_end[14:4] > MAX_BLOCKS ? 9'(MAX_BLOCKS) : row_end[12:4];
                    returned <= '0;
                    state <= READ;
                end
            end
            READ: if (returned == wanted) state <= DONE;
            PATTERN: if (returned == wanted) state <= IDLE;
            default: if (!row_request) state <= IDLE;
        endcase
        row_done <= state == DONE && row_request;

        // Replies that are still on their way come during a restart.
        if (restart) begin
            state <= IDLE;
            blocks <= '0;
            row_done <= 1'b0;
            pattern_wanted <= 1'b0;
            buffer <= 1'b0;
        end
    end
endmodule
