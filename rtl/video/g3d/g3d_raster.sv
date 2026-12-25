// Rasterizer: finds the tiles of 8x4 pixels that a triangle touches, and the
// pixels it covers in each.
//
// The coarse stage tests a row of 8 tiles a clock: a tile is out if its
// corner that lies furthest inside an edge is outside of it. It goes down in
// columns of 64 pixels, the width of the colour cache's sectors, so that
// neighbouring rows find their texture still in the cache. The fine stage
// evaluates the three edges at all 32 pixels of a tile, one tile a clock.
// Tiles without pixels are dropped here, except for a triangle's last.
module g3d_raster (
    input  wire clk, reset,
    input  wire job_valid,
    input  wire g3d_pkg::rjob_t job,
    output wire job_ready,
    output wire tile_valid,
    output wire g3d_pkg::tile_t tile,
    input  wire tile_ready,
    output wire idle
);
    import g3d_pkg::*;
    localparam int EW = 36;                // edge values

    // ============================================================== coarse
    typedef struct packed {
        logic marker;
        logic [TRIW-1:0] tri_id;
        logic [CTXW-1:0] ctx;
        logic [10:0] x0, y0, x1, y1;
        logic [2:0][17:0] ex, ey;
    } info_t;
    logic busy;
    info_t cur;
    logic [2:0][EW-1:0] e_top, e;          // at the column's first tile, and at this group's
    wire [2:0][22:0] corner;               // from a tile's first pixel to its innermost corner
    logic [7:0] dx;                        // tiles from the column in which the triangle starts
    logic [8:0] dy;
    wire [8:0] tiles_y = cur.y1[10:2] - cur.y0[10:2];
    wire first_group = dx[7:3] == 0;
    wire last_group = dx[7:3] == cur.x1[10:6] - cur.x0[10:6];
    wire last_row = dy == tiles_y;

    // Groups: pipelined tests, then a queue
    typedef struct packed {
        info_t i;
        logic [2:0][EW-1:0] e;
        logic [7:0] dx;
        logic [8:0] dy;
        logic last;
        logic [7:0] in_box;
    } group_t;
    logic g1_valid, g2_valid;
    group_t g1, g2;
    logic [2:0][22:0] corner1;
    logic [7:0] in2;
    wire gq_full, gq_valid;
    wire [3:0] gq_count;
    wire advance = gq_count < 4'd5;
    // The edges are given for the triangle's first tile: back to its column
    logic pre_valid;
    rjob_t pre;
    wire [2:0][EW-1:0] pre_e;
    wire load = pre_valid && (!busy || (advance && ((last_group && last_row) || cur.marker)));
    assign job_ready = !pre_valid || load;
    for (genvar k = 0; k < 3; k++) begin : columns
        (* use_dsp = "yes" *) logic signed [EW+3:0] first;
        always_ff @(posedge clk) if (job_ready) first <= $signed({job.e[k], 3'b0}) - $signed(job.ex[k]) * $signed({1'b0, job.x0[5:3], 6'b0});
        assign pre_e[k] = first[EW+2:3];
    end
    always_ff @(posedge clk) begin
        if (job_ready) begin
            pre_valid <= job_valid;
            pre <= job;
        end
        if (reset) pre_valid <= 1'b0;
    end

    function automatic logic signed [EW-1:0] wide(input logic signed [17:0] s);
        return EW'(s);
    endfunction
    logic [2:0][EW-1:0] below, right;      // a row further, and the next column's top
    always_comb
        for (int k = 0; k < 3; k++) begin
            below[k] = e[k] + (wide(cur.ey[k]) <<< 2);
            right[k] = e_top[k] + (wide(cur.ex[k]) <<< 6);
        end
    always_ff @(posedge clk) begin
        if (advance || load)
            for (int k = 0; k < 3; k++) begin
                e[k] <= load ? pre_e[k] : last_row ? right[k] : below[k];
                if (load || last_row) e_top[k] <= load ? pre_e[k] : right[k];
            end
        if (advance && busy) begin
            dy <= dy + 1'b1;
            if (last_row) begin
                dy <= '0;
                dx <= dx + 8'd8;
                if (last_group) busy <= 1'b0;
            end
            if (cur.marker) busy <= 1'b0;
        end
        if (load) begin
            busy <= 1'b1;
            cur <= '{marker: pre.marker, tri_id: pre.tri_id, ctx: pre.ctx, x0: pre.x0, y0: pre.y0, x1: pre.x1, y1: pre.y1, ex: pre.ex, ey: pre.ey};
            {dx, dy} <= '0;
        end
        if (reset) busy <= 1'b0;
    end
    // Seven pixels to the right if the edge's value grows there, three down
    for (genvar k = 0; k < 3; k++) begin : corners
        wire signed [17:0] sx = pre.ex[k], sy = pre.ey[k];
        (* use_dsp = "yes" *) logic signed [23:0] sum;
        always_ff @(posedge clk) if (load) sum <= sx * $signed({1'b0, {3{!sx[17]}}}) + sy * $signed({1'b0, {2{!sy[17]}}});
        assign corner[k] = sum[22:0];
    end

    // 1: which of the 8 tiles are in the box
    always_ff @(posedge clk) if (advance) begin
        g1_valid <= busy && !reset;
        g1.i <= cur;
        g1.e <= e;
        g1.dx <= dx;
        g1.dy <= dy;
        g1.last <= last_group && last_row;
        for (int n = 0; n < 8; n++) g1.in_box[n] <= (!last_group || 3'(n) <= cur.x1[5:3]) && (!first_group || 3'(n) >= cur.x0[5:3]);
        corner1 <= corner;
    end
    // 2: and touch the triangle
    always_ff @(posedge clk) if (advance) begin
        g2_valid <= g1_valid && !reset;
        g2 <= g1;
        for (int n = 0; n < 8; n++) begin
            automatic logic in;
            in = g1.in_box[n] && !g1.i.marker;       // (a marker goes through once)
            for (int k = 0; k < 3; k++) begin
                automatic logic signed [EW-1:0] v;
                v = $signed(g1.e[k]) + EW'($signed({1'b0, corner1[k]})) + (EW'($signed(g1.i.ex[k])) * EW'(8 * n));
                in &= !v[EW-1];
            end
            in2[n] <= in;
        end
    end
    wire [7:0] next_mask;
    wire group_t next_group;
    wire next_take;
    g3d_fifo #(.W($bits(group_t) + 8), .DEPTH(8)) groups (
        .clk, .reset, .push(advance && g2_valid && (in2 != 0 || g2.last || g2.i.marker)), .din({g2, in2}), .pop(next_take), .dout({next_group, next_mask}),
        .valid(gq_valid), .full(gq_full), .count(gq_count)
    );

    // ================================================================ fine
    // The group in hand and its tiles still to take
    logic g_valid;
    group_t g;
    logic [7:0] todo;
    logic [2:0] n;
    always_comb begin
        n = '0;
        for (int i = 7; i >= 0; i--) if (todo[i]) n = 3'(i);
    end
    wire [7:0] rest = todo & (todo - 8'd1);
    wire out_room;
    wire take = g_valid && out_room;
    assign next_take = gq_valid && (!g_valid || (take && rest == 0));
    always_ff @(posedge clk) begin
        if (take) begin
            todo <= rest;
            if (rest == 0) g_valid <= 1'b0;
        end
        if (next_take) begin
            g_valid <= 1'b1;
            {g, todo} <= {next_group, next_mask};
        end
        if (reset) g_valid <= 1'b0;
    end

    // 1: the tile's edges, saturated: its pixels are less than 2^21 away.
    // 2: rows. 3: pixels. 4: coverage.
    localparam int FW = 24;
    logic f1_valid, f2_valid, f3_valid, f4_valid;
    typedef struct packed {
        logic [TRIW-1:0] tri_id;
        logic [CTXW-1:0] ctx;
        logic [7:0] tx, dx;
        logic [8:0] ty, dy;
        logic last, marker;
        logic [10:0] x0, y0, x1, y1;
    } side_t;
    side_t f1, f2, f3;
    logic [2:0][EW-1:0] v1;
    logic [2:0][17:0] ex1, ey1;
    logic signed [FW-1:0] row2 [3][4];
    logic signed [FW-1:0] col2 [3][8];
    logic nothing1, nothing2, nothing3;
    logic [31:0] cov3;
    function automatic logic signed [FW-1:0] saturate(input logic signed [EW-1:0] v);
        return v[EW-1:FW-2] == '0 || &v[EW-1:FW-2] ? v[FW-1:0] : {{2{v[EW-1]}}, {(FW-2){!v[EW-1]}}};
    endfunction
    tile_t out;
    logic [7:0] cols;
    logic [3:0] rows;
    always_comb begin
        // The tile is one of those in the box.
        for (int x = 0; x < 8; x++) cols[x] = !(f3.tx == f3.x0[10:3] && 3'(x) < f3.x0[2:0]) && !(f3.tx == f3.x1[10:3] && 3'(x) > f3.x1[2:0]);
        for (int y = 0; y < 4; y++) rows[y] = !(f3.ty == f3.y0[10:2] && 2'(y) < f3.y0[1:0]) && !(f3.ty == f3.y1[10:2] && 2'(y) > f3.y1[1:0]);
    end
    always_ff @(posedge clk) begin
        f1_valid <= take && !reset;
        f1 <= '{tri_id: g.i.tri_id, ctx: g.i.ctx, tx: {g.i.x0[10:6], 3'b0} + g.dx + 8'(n), dx: g.dx + 8'(n) - 8'(g.i.x0[5:3]), ty: g.i.y0[10:2] + g.dy, dy: g.dy,
                last: g.last && rest == 0, marker: g.i.marker, x0: g.i.x0, y0: g.i.y0, x1: g.i.x1, y1: g.i.y1};
        nothing1 <= todo == 0;
        for (int k = 0; k < 3; k++) v1[k] <= $signed(g.e[k]) + EW'($signed(g.i.ex[k])) * EW'({n, 3'b0});
        {ex1, ey1} <= {g.i.ex, g.i.ey};

        f2_valid <= f1_valid && !reset;
        {f2, nothing2} <= {f1, nothing1};
        for (int k = 0; k < 3; k++) begin
            for (int y = 0; y < 4; y++) row2[k][y] <= saturate(v1[k]) + FW'($signed(ey1[k])) * FW'(y);
            for (int x = 0; x < 8; x++) col2[k][x] <= FW'($signed(ex1[k])) * FW'(x);
        end

        f3_valid <= f2_valid && !reset;
        {f3, nothing3} <= {f2, nothing2};
        for (int y = 0; y < 4; y++) for (int x = 0; x < 8; x++) begin
            automatic logic in;
            in = 1'b1;
            for (int k = 0; k < 3; k++) in &= row2[k][y] > ~col2[k][x];      // the sum is not negative
            cov3[8*y + x] <= in;
        end

        f4_valid <= f3_valid && !reset;
        out.tri_id <= f3.tri_id;
        out.ctx <= f3.ctx;
        {out.tx, out.ty, out.dx, out.dy} <= {f3.tx, f3.ty, f3.dx, f3.dy};
        {out.last, out.marker} <= {f3.last && !f3.marker, f3.marker};
        for (int y = 0; y < 4; y++) for (int x = 0; x < 8; x++)
            out.cov[8*y + x] <= cov3[8*y + x] && cols[x] && rows[y] && !nothing3 && !f3.marker;
    end
    wire [4:0] count;
    assign out_room = count < 5'd11;
    g3d_fifo #(.W($bits(tile_t)), .DEPTH(16)) tiles (
        .clk, .reset, .push(f4_valid && (out.cov != 0 || out.last || out.marker)), .din(out), .pop(tile_ready), .dout(tile), .valid(tile_valid),
        .full(), .count
    );
    assign idle = !job_valid && !pre_valid && !busy && !g1_valid && !g2_valid && !gq_valid && !g_valid && !f1_valid && !f2_valid && !f3_valid && !f4_valid && !tile_valid;
endmodule
