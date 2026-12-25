// Gradient triangles and pixels, commands 12 and 13: triangles that come
// with a start value and two gradients per attribute instead of vertices.
// They go into the same vertex buffer and primitive queue as the others.
// A triangle takes three slots: corner A with the start values, B with the
// changes along x, C with those along y.
//
//   12  bit 0 texture 0, 1 texture 1, 2 primary, 3 secondary and fog, 8 rectangle;
//       corners A, B, C {y, x} in 1/16 pixels; then groups of floats, each at A,
//       per pixel along x, along y: z w | r g b a | sr sg sb f | s t q | s t q
//   13  bit 0 two pixels, 1 with colours, 2 with depths; {y, x} in pixels;
//       ARGB colours; {z1, z0}, 16 bits each
//
// Pixels become a rectangle of one row whose planes hit both values exactly.
//
// The vertex buffer belongs either to the vertex fetch unit or to this one.
// It changes hands when no triangle is left that uses it.
module g3d_grad (
    input  wire clk, reset,
    // Words of the two commands, the header first
    input  wire word_valid,
    input  wire [31:0] word,
    output wire word_ready,
    output wire word_last,                 // of the command
    output logic idle,                     // all is in the primitive queue
    output logic free,                     // vertices may use the buffer
    input  wire quiet,                     // no vertices are under way
    // The vertex engine's results go through
    input  wire eng_valid,
    input  wire [g3d_pkg::SLOTW-1:0] eng_slot,
    input  wire [2:0] eng_reg,
    input  wire [3:0] eng_mask,
    input  wire [3:0][31:0] eng_data,
    input  wire eng_done,
    input  wire [g3d_pkg::SLOTW-1:0] eng_done_slot,
    output logic vs_valid,
    output logic [g3d_pkg::SLOTW-1:0] vs_slot,
    output logic [2:0] vs_reg,
    output logic [3:0] vs_mask,
    output logic [3:0][31:0] vs_data,
    output logic vs_done,
    output logic fetch_done,               // the same, only the engine's
    output logic [g3d_pkg::SLOTW-1:0] vs_done_slot,
    // So do the index stage's triangles
    input  wire fetch_tri_valid,
    input  wire [4*g3d_pkg::SLOTW-1:0] fetch_tri_slots,
    output wire tri_valid,
    output wire [4*g3d_pkg::SLOTW-1:0] tri_slots,
    output wire tri_grad, tri_rect,
    input  wire tri_ready,
    input  wire slots_released,
    output wire fetch_released
);
    import g3d_pkg::*;
    localparam logic [SLOTW-1:0] LAST = SLOTW'(SLOTS - 3);

    // ============================================================== words
    typedef enum logic [2:0] {HEAD, CORNER, GROUP, P_AT, P_COLOR0, P_COLOR1, P_DEPTH, P_WRITE} state_t;
    state_t state;
    logic ours;                            // the buffer
    logic [6:0] live;                      // triangles that use it, from here or the fetch unit
    logic room;
    logic stuck;                           // the primitive queue is full
    logic [4:0] todo;                      // groups: texture 1, 0, secondary, primary, depth
    logic [1:0] corner, lane;
    logic [2:0] step;                      // of the writes of a pixel
    logic rect, two, colors, depths;
    logic [SLOTW-1:0] slot;                // of A
    logic [10:0] px, py;
    logic [31:0] c0, c1;
    logic [15:0] z0, z1;

    wire take = word_valid && word_ready;
    wire start = take && state == HEAD;
    assign word_ready = !stuck && (state == HEAD ? room : state != P_WRITE);
    logic [2:0] group;
    always_comb begin
        group = '0;
        for (int i = 4; i >= 0; i--) if (todo[i]) group = 3'(i);
    end
    wire [4:0] others = todo & (todo - 5'd1);
    wire [1:0] last_lane = group == 3'd0 ? 2'd1 : group < 3'd3 ? 2'd3 : 2'd2;
    wire group_end = corner == 2'd2 && lane == last_lane;
    wire tri_end = state == GROUP && group_end && others == 0;
    wire pixel_end = (state == P_AT && !colors && !depths) || (state == P_COLOR0 && !two && !depths) || (state == P_COLOR1 && !depths) || state == P_DEPTH;
    assign word_last = tri_end || pixel_end;
    wire writing = state == P_WRITE && !stuck;
    wire write_end = writing && step == 3'd5;
    always_ff @(posedge clk) begin
        if (take)
            case (state)
                HEAD: begin
                    state <= word[28] ? P_AT : CORNER;
                    todo <= {word[1], word[0], word[3], word[2], 1'b1};
                    rect <= word[28] || word[8];
                    {two, colors, depths} <= {word[0], word[1], word[2]};
                    {corner, lane, step} <= '0;
                    {c0, c1, z0, z1} <= '0;
                end
                CORNER: begin
                    corner <= corner + 1'b1;
                    if (corner == 2'd2) begin
                        corner <= '0;
                        state <= GROUP;
                    end
                end
                GROUP: begin
                    lane <= lane + 1'b1;
                    if (lane == last_lane) begin
                        lane <= '0;
                        corner <= corner + 1'b1;
                    end
                    if (group_end) begin
                        corner <= '0;
                        todo <= others;
                        if (others == 0) state <= HEAD;
                    end
                end
                P_AT: begin
                    {py, px} <= {word[26:16], word[10:0]};
                    state <= colors ? P_COLOR0 : depths ? P_DEPTH : P_WRITE;
                end
                P_COLOR0: begin
                    {c1, c0} <= {2{word}};
                    state <= two ? P_COLOR1 : depths ? P_DEPTH : P_WRITE;
                end
                P_COLOR1: begin
                    c1 <= word;
                    state <= depths ? P_DEPTH : P_WRITE;
                end
                default: begin
                    {z1, z0} <= {two ? word[31:16] : word[15:0], word[15:0]};
                    state <= P_WRITE;
                end
            endcase
        if (writing) step <= step + 1'b1;
        if (write_end) state <= HEAD;
        if (start) slot <= slot == LAST ? '0 : slot + SLOTW'(3);
        if (reset) begin
            state <= HEAD;
            slot <= LAST;
        end
    end

    // Who has the buffer
    wire fetch_push = fetch_tri_valid && tri_ready;
    wire [6:0] live_next = live + 7'(start || (!ours && fetch_push)) - 7'(slots_released);
    assign fetch_released = slots_released && !ours;
    logic [5:1] pv;                        // writes under way
    logic waiting;                         // a triangle for the queue
    always_ff @(posedge clk) begin
        live <= live_next;
        if (start) ours <= 1'b1;
        else if (live == 0) ours <= 1'b0;
        room <= ours || start ? live_next != 7'(SLOTS / 3) && live_next != 0 : live == 0 && quiet;
        free <= !(ours && live != 0) && !start;
        idle <= state == HEAD && !start && pv == 0 && !waiting;
        if (reset) begin
            {live, ours, room} <= '0;
            {free, idle} <= 2'b11;
        end
    end

    // ============================================================= writes
    //   1 integers   2-4 made floats   5 out, together with the engine's
    typedef struct packed {
        logic push, rect, done, convert;
        logic [SLOTW-1:0] slot;
        logic [2:0] at;
        logic [3:0] mask;
    } entry_t;
    entry_t w0;
    wire entry_t w4;
    logic signed [3:0][17:0] n0, n1;       // integers, and their fraction bits
    logic [3:0][4:0] f0, f1;
    wire [3:0][31:0] n4;
    wire [31:0] word4;
    always_comb begin
        automatic logic [1:0] k;
        automatic logic [3:0] bit_of;
        k = state == P_WRITE ? (step >= 3'd3 ? 2'(step - 3'd3) : step[1:0]) : corner;
        bit_of = 4'b1 << lane;
        w0 = '{push: tri_end || (state == P_WRITE && step == 3'd5), rect: rect, done: state == CORNER || (state == P_WRITE && step < 3'd3),
               convert: state != GROUP, slot: slot + SLOTW'(k), at: 3'd1, mask: 4'b0011};
        if (state == GROUP)
            case (group)
                3'd0: w0.mask = {bit_of[1:0], 2'b0};
                3'd1, 3'd2: {w0.at, w0.mask} = {group[1] ? 3'd3 : 3'd2, bit_of};
                default: {w0.at, w0.mask} = {group[2] ? 3'd5 : 3'd4, {2{bit_of[2]}}, bit_of[1:0]};    // (r is a copy of q)
            endcase
        n0[0] = 18'($signed(word[15:0]));
        n0[1] = 18'($signed(word[31:16]));
        n0[3:2] = '0;
        f0 = {4{5'd4}};
        if (state == P_WRITE) begin
            w0.mask = 4'b1111;
            if (step < 3'd3) begin
                // From the centre of the first pixel
                n0[0] = {2'b0, 12'(px) + 12'(k[0] ? (two ? 2'd2 : 2'd1) : 2'd0), 4'd8};
                n0[1] = {2'b0, 12'(py) + 12'(k[1]), 4'd8};
                n0[2] = k == 0 ? {1'b0, z0, 1'b1} : k[0] ? 18'(z1) - 18'(z0) : '0;
                f0[2] = k == 0 ? 5'd17 : 5'd16;
                n0[3] = 18'(k == 0);
                f0[3] = 5'd0;
            end else begin
                w0.at = 3'd2;
                for (int l = 0; l < 4; l++) begin
                    automatic logic [7:0] a, b;
                    a = l == 3 ? c0[31:24] : c0[8*(2-l) +: 8];
                    b = l == 3 ? c1[31:24] : c1[8*(2-l) +: 8];
                    n0[l] = k == 0 ? {9'b0, a, 1'b1} : k[0] ? 18'(b) - 18'(a) : '0;
                    f0[l] = k == 0 ? 5'd9 : 5'd8;
                end
            end
        end
    end
    g3d_delay #(.W($bits(entry_t)), .N(4)) wd (.clk, .d(w0), .q(w4));
    g3d_delay #(.W(32), .N(4)) vd (.clk, .d(word), .q(word4));
    always_ff @(posedge clk) {n1, f1} <= {n0, f0};
    for (genvar l = 0; l < 4; l++) begin : converter
        g3d_i2f #(.W(18)) c (.clk, .v(n1[l]), .frac(f1[l]), .q(n4[l]));
    end
    logic [SLOTW-1:0] tri_slot;
    logic tri_is_rect, tri_is_pixels;
    always_ff @(posedge clk) begin
        pv <= {pv[4:1], (take && (state == CORNER || state == GROUP)) || writing};
        vs_valid <= eng_valid || pv[4];
        vs_slot <= pv[4] ? w4.slot : eng_slot;
        vs_reg <= pv[4] ? w4.at : eng_reg;
        vs_mask <= pv[4] ? w4.mask : eng_mask;
        for (int l = 0; l < 4; l++) vs_data[l] <= !pv[4] ? eng_data[l] : w4.convert ? n4[l] : word4;
        fetch_done <= eng_done && !reset;
        vs_done <= eng_done || (pv[4] && w4.done);
        vs_done_slot <= pv[4] ? w4.slot : eng_done_slot;
        // The next triangle's last write is too far away to meet this one.
        if (tri_ready) waiting <= 1'b0;
        if (pv[4] && w4.push) begin
            waiting <= 1'b1;
            tri_slot <= w4.slot - SLOTW'(2);
            tri_is_rect <= w4.rect;
            tri_is_pixels <= w4.convert;
        end
        stuck <= waiting && !tri_ready;
        if (reset) {pv, vs_valid, vs_done, waiting, stuck} <= '0;
    end
    assign tri_valid = waiting || fetch_tri_valid;
    assign tri_slots = waiting ? {tri_slot, SLOTW'(tri_slot + 6'd2), SLOTW'(tri_slot + 6'd1), tri_slot} : fetch_tri_slots;
    assign tri_grad = waiting && !tri_is_pixels;
    assign tri_rect = waiting && tri_is_rect;
endmodule
