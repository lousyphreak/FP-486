// Clears rectangles, while the caches are empty: colour in whole lines,
// depth in whole tiles. With a tile store, depth is only marked as cleared,
// provided that the value is the one that marked tiles have; otherwise each
// tile is written in its small form.
module g3d_clear (
    input  wire clk, reset,
    input  wire start,
    input  wire [2:0] what,                // colour, depth, the surface has no other marked tiles
    input  wire [31:0] from, to, color, z,
    input  wire g3d_pkg::surface_t surface,
    input  wire g3d_pkg::zstate_t zs,
    output wire done,
    output logic [31:0] clear_value,
    output logic store_we,
    output logic [17:0] store_index,
    output logic [15:0] store_data,
    output wire wr_valid,
    input  wire wr_ready,
    output g3d_pkg::write_t wr,
    input  wire wr_empty,                  // all lines are on their way to memory, before any later read
    output wire wr_urgent
);
    import g3d_pkg::*;
    typedef enum logic [2:0] {IDLE, SETUP, COLOR, DEPTH_SETUP, DEPTH, DRAIN} state_t;
    state_t state;
    logic [10:0] y;
    logic [27:4] row, line;
    logic [9:0] n, n_row;                  // lines of a row, or tiles
    logic [17:0] tile_row, tile;
    logic [2:0] sub;
    logic fast;
    logic settle;
    wire [15:0] x0b = surface.wide ? {from[13:0], 2'b0} : {from[14:0], 1'b0};
    wire [15:0] x1b = surface.wide ? {to[13:0], 2'b0} : {to[14:0], 1'b0};
    wire [11:0] l0 = x0b[15:4], l1 = 12'((17'(x1b) + 17'd15) >> 4);
    wire [8:0] tx0 = from[11:3], tx1 = 9'((13'(to[11:0]) + 13'd7) >> 3);
    wire [9:0] ty0 = from[27:18], ty1 = 10'((13'(to[27:16]) + 13'd3) >> 2);
    (* use_dsp = "yes" *) logic [23:0] c_offset;
    (* use_dsp = "yes" *) logic [17:0] z_offset;
    assign done = state == IDLE && !start;
    assign wr_urgent = state == DRAIN;
    wire [2:0] last_sub = fast ? 3'd0 : zs.hiz ? 3'd1 : 3'd7;
    wire step = fast && state == DEPTH ? 1'b1 : wr_ready;
    assign wr_valid = state == COLOR || (state == DEPTH && !fast);
    always_comb begin
        wr = '{line: line, sel: '1, data: {4{color}}, mark: 1'b0};
        if (state == DEPTH) begin
            wr.line = {21'(zs.base + 21'(tile)), sub};
            wr.data = !zs.hiz ? {4{z}} : sub == 0 ? 128'({z[31:24], 50'b0, z[23:0]}) : '0;
        end
    end
    always_ff @(posedge clk) begin
        store_we <= state == DEPTH && zs.hiz && step && sub == last_sub;
        store_index <= tile;
        store_data <= {fast ? 2'd0 : 2'd2, z[23:10]};
        c_offset <= from[26:16] * surface.pitch;
        z_offset <= ty0 * zs.pitch;
        case (state)
            IDLE: if (start) begin
                settle <= 1'b1;
                state <= what[0] && from[26:16] < to[27:16] && l0 < l1 ? SETUP : DEPTH_SETUP;
            end
            SETUP: begin                   // (the product takes a clock)
                settle <= 1'b0;
                row <= surface.base + c_offset + 24'(l0);
                line <= surface.base + c_offset + 24'(l0);
                n_row <= 10'(l1 - l0);
                n <= 10'(l1 - l0);
                y <= 11'(to[27:16] - 12'(from[26:16]));
                if (!settle) state <= COLOR;
            end
            COLOR: if (wr_ready) begin
                line <= line + 1'b1;
                n <= n - 1'b1;
                if (n == 10'd1) begin
                    n <= n_row;
                    row <= row + 24'(surface.pitch);
                    line <= row + 24'(surface.pitch);
                    y <= y - 1'b1;
                    if (y == 11'd1) begin
                        state <= DEPTH_SETUP;
                        settle <= 1'b1;
                    end
                end
            end
            DEPTH_SETUP: begin
                settle <= 1'b0;
                tile_row <= z_offset + 18'(tx0);
                tile <= z_offset + 18'(tx0);
                n_row <= 10'(tx1 - tx0);
                n <= 10'(tx1 - tx0);
                y <= 11'(ty1 - ty0);
                sub <= '0;
                fast <= zs.hiz && (what[2] || z == clear_value);
                if (!settle) begin
                    state <= what[1] && tx0 < tx1 && ty0 < ty1 ? DEPTH : DRAIN;
                    if (what[1] && zs.hiz && what[2]) clear_value <= z;
                end
            end
            DEPTH: if (step) begin
                sub <= sub == last_sub ? '0 : sub + 1'b1;
                if (sub == last_sub) begin
                    tile <= tile + 1'b1;
                    n <= n - 1'b1;
                    if (n == 10'd1) begin
                        n <= n_row;
                        tile_row <= tile_row + 18'(zs.pitch);
                        tile <= tile_row + 18'(zs.pitch);
                        y <= y - 1'b1;
                        if (y == 11'd1) state <= DRAIN;
                    end
                end
            end
            default: if (wr_empty) state <= IDLE;
        endcase
        if (reset) begin
            state <= IDLE;
            store_we <= 1'b0;
            clear_value <= 32'h00ffffff;
        end
    end
endmodule
