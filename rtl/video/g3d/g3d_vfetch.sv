// Vertex fetch. The index stage takes an index a clock, looks it up among
// the vertices in the buffer (54 slots, given out in turn) and hands triangles
// of slots to the primitive queue. Vertices that are not there get a slot
// and a job for the loader, which reads them from memory, turns their
// dwords into the vertex engine's inputs, a dword a clock, and starts a
// thread. The clipper's vertices, which are made from two others, are
// loaded here as well.
//
// A table by the index's low bits has the slot that such an index got last;
// the slot knows its index.
//
// A slot is only given away when no triangle in the queue uses it: each
// slot remembers the number of the last triangle that did.
module g3d_vfetch (
    input  wire clk, reset,
    // From the command processor
    input  wire draw_valid,
    input  wire [1:0] draw_prim,
    input  wire draw_immediate, draw_indexed,
    input  wire [23:0] draw_count,
    input  wire [19:0] draw_first,
    input  wire draw_last_vertex,
    output wire draw_busy,
    input  wire index_valid,
    input  wire [15:0] index_data,
    output wire index_pop,
    input  wire vertex_valid,
    input  wire [31:0] vertex_data,
    output wire vertex_pop,
    input  wire [g3d_pkg::VERW-1:0] draw_version,
    input  wire g3d_pkg::vtx_t [g3d_pkg::VERS-1:0] vtx,
    input  wire [8:0] clip_pc,
    output logic [g3d_pkg::VERS-1:0] version_used,
    output wire idle,
    // Triangles: {provoking, c, b, a}
    output wire tri_valid,
    output wire [4*g3d_pkg::SLOTW-1:0] tri_slots,
    output wire [g3d_pkg::VERW-1:0] tri_version,
    input  wire tri_left,                  // one is through with the clipper
    input  wire [g3d_pkg::VERW-1:0] tri_left_version,
    input  wire tri_ready,
    input  wire vs_done,                   // a vertex is complete
    input  wire [g3d_pkg::SLOTW-1:0] vs_done_slot,
    input  wire tri_consumed,              // one more has left the queue and the setup unit
    // Clear the vertex buffer's flag: the slot waits for its vertex
    output wire alloc_valid,
    output wire [g3d_pkg::SLOTW-1:0] alloc_slot,
    // Memory
    output logic rd_valid,
    input  wire rd_ready,
    output logic [27:4] rd_line,
    output logic [4:0] rd_count,
    input  wire rsp_valid,
    input  wire [127:0] rsp_data,
    // The clipper: a new vertex in clip_slot from two others, whose
    // attribute vectors come on clip_data (first, then second) once taken
    input  wire clip_valid,
    output logic clip_take,
    input  wire [g3d_pkg::SLOTW-1:0] clip_slot,
    input  wire [2:0] clip_plane,
    input  wire [g3d_pkg::VERW-1:0] clip_version,
    input  wire clip_data_valid, clip_data_second, clip_data_last,
    input  wire [2:0] clip_data_reg,
    input  wire [127:0] clip_data,
    output wire clip_data_ready,
    // The vertex engine
    input  wire free_valid,
    input  wire [g3d_pkg::THW-1:0] free_thread,
    output wire free_take,
    output logic [3:0] in_we,
    output logic [g3d_pkg::THW-1:0] in_thread,
    output logic [2:0] in_reg,
    output logic [3:0][31:0] in_data,
    output logic tmp_we,
    input  wire tmp_ready,
    output logic start,
    input  wire start_ready,
    output logic [g3d_pkg::THW-1:0] start_thread,
    output logic [8:0] start_pc,
    output logic [2:0] start_rel,
    output logic [g3d_pkg::SLOTW-1:0] start_slot,
    output logic [5:0] start_present,
    output logic [g3d_pkg::VERW-1:0] start_version
);
    import g3d_pkg::*;

    // =============================================================== index
    logic active, immediate, indexed, last_vertex;
    logic [1:0] prim, pos;
    logic odd;
    logic [23:0] left;
    logic [19:0] next_index;
    logic [SLOTW-1:0] sa, sb;                    // the primitive's earlier vertices
    logic [SLOTS-1:0] tag_valid;
    logic [6:0] pushed, consumed;
    logic [SLOTW-1:0] victim;

    logic [SLOTW:0] clearing;              // the marks of the slots, after a reset
    wire cleared = clearing[SLOTW];
    wire step_ready = active && (!indexed || index_valid) && cleared;
    wire [19:0] index = indexed ? {4'b0, index_data} : next_index;
    localparam int HASH = 9;
    wire alloc;
    wire [SLOTW-1:0] hit_slot;
    wire [19:0] tag;
    g3d_table #(.W(SLOTW), .DEPTH(1 << HASH)) places (.clk, .we(alloc), .wa(index[HASH-1:0]), .d(victim), .ra(index[HASH-1:0]), .q(hit_slot));
    g3d_table #(.W(20), .DEPTH(1 << SLOTW)) tags (.clk, .we(alloc), .wa(victim), .d(index), .ra(hit_slot), .q(tag));
    wire hit = tag == index && hit_slot < SLOTW'(SLOTS) && tag_valid[hit_slot];
    // The last triangle of each slot, noted when the slot is not among the
    // primitive's vertices any more: one a clock. A triangle that leaves three
    // comes three steps after the one before it.
    logic [2:0] leaves;                    // sa, sb, the new one: still to note
    logic [2:0][SLOTW-1:0] leaver;
    logic [6:0] leavers_last;
    wire [1:0] noting = leaves[0] ? 2'd0 : leaves[1] ? 2'd1 : 2'd2;
    wire [6:0] last_use;
    g3d_table #(.W(7), .DEPTH(1 << SLOTW)) last_uses (.clk, .we(leaves != 0), .wa(leaver[noting]), .d(leavers_last), .ra(victim), .q(last_use));
    wire victim_leaves = (leaves[0] && leaver[0] == victim) || (leaves[1] && leaver[1] == victim) || (leaves[2] && leaver[2] == victim);
    wire [6:0] age = pushed - last_use;
    // Not complete yet (a draw may leave vertices without a triangle): given
    // out once more than done. Both marks are cleared after a reset.
    wire vertex_done = vs_done && vs_done_slot < SLOTW'(SLOTS);
    (* ram_style = "distributed" *) logic given [1 << SLOTW], done [1 << SLOTW];
    wire [SLOTW-1:0] given_at = cleared ? victim : clearing[SLOTW-1:0], done_at = cleared ? vs_done_slot : clearing[SLOTW-1:0];
    always_ff @(posedge clk) begin
        if (!cleared || alloc) given[given_at] <= cleared && !given[given_at];
        if (!cleared || vertex_done) done[done_at] <= cleared && !done[done_at];
        clearing <= reset ? '0 : clearing + (SLOTW+1)'(!cleared);
    end
    wire pending = given[given_at] ^ done[victim];
    wire victim_used = (age != 0 && age <= 7'(pushed - consumed)) || pending || victim_leaves;
    wire victim_pinned = (pos != 0 && victim == sa) || (pos == 2'd2 && victim == sb);
    wire job_full;
    wire can_allocate = !victim_used && !victim_pinned && !job_full;
    wire [SLOTW-1:0] slot = hit ? hit_slot : victim;
    wire makes_triangle = pos == 2'd2;
    wire step = step_ready && (hit || can_allocate) && (!makes_triangle || tri_ready);
    assign index_pop = step && indexed;
    assign alloc = step && !hit;
    assign alloc_valid = alloc;
    assign alloc_slot = victim;
    assign tri_valid = step_ready && (hit || can_allocate) && makes_triangle;
    // Lists: a b s. Strips: a b s, then a s b. Fans: a (the centre) b s.
    wire [SLOTW-1:0] provoking = last_vertex ? slot : prim == 2'd2 ? sb : sa;
    assign tri_slots = prim == 2'd1 && odd ? {provoking, sb, slot, sa} : {provoking, slot, sb, sa};
    wire loader_idle;
    assign draw_busy = active || (immediate && !loader_idle);

    // What each version of the vertex state is still needed for
    logic [VERW-1:0] version;              // the draw's
    logic fresh;                           // its first vertex is still to come
    assign tri_version = version;
    (* ram_style = "distributed" *) logic [VERW-1:0] slot_version [1 << SLOTW];
    logic [VERS-1:0][6:0] vertices, triangles;
    wire [VERW-1:0] done_version = slot_version[vs_done_slot];
    always_ff @(posedge clk) begin
        if (alloc_valid) slot_version[victim] <= version;
        for (int i = 0; i < VERS; i++) begin
            vertices[i] <= vertices[i] + 7'(alloc_valid && version == VERW'(i)) - 7'(vertex_done && done_version == VERW'(i));
            triangles[i] <= triangles[i] + 7'(tri_valid && tri_ready && version == VERW'(i)) - 7'(tri_left && tri_left_version == VERW'(i));
        end
        if (reset) {vertices, triangles} <= '0;
    end
    always_comb
        for (int i = 0; i < VERS; i++) version_used[i] = vertices[i] != 0 || triangles[i] != 0 || (active && version == VERW'(i));

    always_ff @(posedge clk) begin
        if (alloc_valid) fresh <= 1'b0;
        if (draw_valid && !draw_busy) begin
            active <= 1'b1;
            version <= draw_version;
            fresh <= 1'b1;
            {prim, immediate, indexed, last_vertex} <= {draw_prim, draw_immediate, draw_indexed, draw_last_vertex};
            left <= draw_count;
            next_index <= draw_first;
            pos <= '0;
            odd <= 1'b0;
            tag_valid <= '0;
        end
        if (leaves != 0) leaves[noting] <= 1'b0;
        if (step) begin
            next_index <= next_index + 1'b1;
            left <= left - 1'b1;
            if (left == 24'd1) active <= 1'b0;
            if (!hit) tag_valid[victim] <= 1'b1;
            case (pos)
                2'd0: begin
                    sa <= slot;
                    pos <= 2'd1;
                end
                2'd1: begin
                    sb <= slot;
                    pos <= 2'd2;
                end
                default: begin
                    odd <= !odd;
                    if (prim == 2'd0) pos <= 2'd0;
                    if (prim == 2'd1) sa <= sb;
                    sb <= slot;
                    pushed <= pushed + 1'b1;
                    leavers_last <= pushed;
                    leaver <= {slot, sb, sa};
                    leaves <= prim == 2'd0 || left == 24'd1 ? 3'b111 : prim == 2'd1 ? 3'b001 : 3'b010;
                end
            endcase
        end
        if (alloc_valid || (step_ready && !hit && (victim_pinned || victim_used)))
            // Triangles in the queue give a slot up soon, the current primitive may not.
            if (alloc_valid || victim_pinned) victim <= victim == SLOTW'(SLOTS - 1) ? '0 : victim + 1'b1;
        if (tri_consumed) consumed <= consumed + 1'b1;
        if (reset) {active, immediate, tag_valid, pushed, consumed, victim, leaves} <= '0;
    end

    // ============================================================= requests
    typedef struct packed {
        logic immediate;
        logic fresh;                       // the draw's first: memory may have changed
        logic [VERW-1:0] version;
        logic [SLOTW-1:0] slot;
        logic [19:0] index;
    } job_t;
    wire job_t job;
    wire job_valid;
    logic job_pop;
    g3d_fifo #(.W($bits(job_t)), .DEPTH(16)) jobs (
        .clk, .reset, .push(alloc_valid), .din({immediate, fresh, version, victim, index}), .pop(job_pop), .dout(job), .valid(job_valid),
        .full(job_full), .count()
    );
    // Address: two clocks
    logic a1_valid, a2_valid;
    job_t a1, a2;
    (* use_dsp = "yes" *) logic [25:0] a1_product;
    logic [27:2] a2_first, a2_last;
    wire a2_ready;
    wire a1_ready = !a2_valid || a2_ready;
    assign job_pop = job_valid && (!a1_valid || a1_ready);
    logic [VERS-1:0][5:0] vtx_words;
    always_ff @(posedge clk) begin
        if (!a1_valid || a1_ready) begin
            a1_valid <= job_valid;
            a1 <= job;
            a1_product <= job.index * vtx[job.version].stride;
        end
        if (a1_ready) begin
            a2_valid <= a1_valid;
            a2 <= a1;
            a2_first <= vtx[a1.version].base + a1_product;
            a2_last <= vtx[a1.version].base + a1_product + 26'(vtx_words[a1.version]) - 26'd1;
        end
        if (reset) {a1_valid, a2_valid} <= '0;
    end
    // What a vertex takes of its stride
    function automatic logic [5:0] words_of(input logic [7:0] f);
        return 6'd3 + 6'(f[0]) + (f[1] ? 6'd3 : 6'd0) + 6'(f[2]) + 6'(f[3]) + (f[5:4] != 0 ? 6'(f[5:4]) + 6'd1 : 6'd0) +
               (f[7:6] != 0 ? 6'(f[7:6]) + 6'd1 : 6'd0);
    endfunction
    always_ff @(posedge clk) for (int i = 0; i < VERS; i++) vtx_words[i] <= words_of(vtx[i].format);

    localparam int LINES = 32;
    typedef struct packed {
        logic immediate;
        logic [VERW-1:0] version;
        logic [SLOTW-1:0] slot;
        logic [1:0] first;                 // dword of its first line
        logic reuse;                       // that line is the one read last
    } load_t;
    logic [5:0] room;                      // lines that can be requested
    logic kept_valid;                      // the last request's last line is still there
    logic [27:4] kept;
    logic split;                           // the rest of a vertex across 2 KiB
    logic [27:4] split_line;
    wire reuse = kept_valid && !a2.fresh && kept == a2_first[27:4];
    wire [27:4] need_first = split ? split_line : reuse ? a2_first[27:4] + 24'd1 : a2_first[27:4];
    wire [4:0] need = 5'(a2_last[27:4] - need_first) + 5'd1;       // 0 to 5
    wire [7:0] to_page = 8'd128 - 8'(need_first[10:4]);
    wire crosses = 8'(need) > to_page;
    wire [4:0] ask = crosses ? to_page[4:0] : need;
    wire load_full, load_valid;
    wire load_t load;
    logic load_pop;
    wire port_ready = !rd_valid || rd_ready;
    wire go = a2_valid && !load_full && (a2.immediate || (port_ready && room >= 6'd5));
    assign a2_ready = go && (a2.immediate || !crosses);
    wire asks = go && !a2.immediate && ask != 0;
    wire line_pop;
    always_ff @(posedge clk) begin
        if (rd_ready) rd_valid <= 1'b0;
        if (asks) {rd_valid, rd_line, rd_count} <= {1'b1, need_first, ask};
        room <= room - (asks ? 6'(ask) : 6'd0) + 6'(line_pop);
        if (go) begin
            split <= crosses && !a2.immediate;
            split_line <= need_first + 24'(ask);
            if (a2_ready) begin
                kept <= a2_last[27:4];
                kept_valid <= !a2.immediate && a2_last[3:2] != 2'd3;
            end
        end
        if (reset) begin
            {rd_valid, split, kept_valid} <= '0;
            room <= 6'(LINES);
        end
    end
    g3d_fifo #(.W($bits(load_t)), .DEPTH(8)) loads (
        .clk, .reset, .push(go && !split), .din({a2.immediate, a2.version, a2.slot, a2_first[3:2], reuse}), .pop(load_pop), .dout(load),
        .valid(load_valid), .full(load_full), .count()
    );
    wire [127:0] line;
    wire line_valid;
    g3d_fifo #(.W(128), .DEPTH(LINES)) lines (
        .clk, .reset, .push(rsp_valid), .din(rsp_data), .pop(line_pop), .dout(line), .valid(line_valid), .full(), .count()
    );

    // =============================================================== loader
    // The head of the line queue is the line being read. It stays there
    // after a vertex, as the next one may start in it (`held`).
    logic busy, clipping;
    logic start_pending;
    logic held;
    logic [1:0] at;
    logic [2:0] attribute, component;
    logic [4:0] words;                     // dwords taken of the vertex
    load_t cur;
    logic extra;                           // the rest of an immediate vertex's stride
    wire [7:0] vtx_format = vtx[cur.version].format;

    function automatic logic [2:0] sizes(input logic [2:0] n, input logic [7:0] f);     // dwords less one
        case (n)
            3'd0: return f[0] ? 3'd3 : 3'd2;
            3'd1: return 3'd2;
            3'd4: return 3'(f[5:4]);
            3'd5: return 3'(f[7:6]);
            default: return 3'd0;
        endcase
    endfunction
    wire [5:0] present = {vtx_format[7:6] != 0, vtx_format[5:4] != 0, vtx_format[3:1], 1'b1};
    logic [2:0] following;                 // the next attribute that is there, or 6
    always_comb begin
        following = 3'd6;
        for (int i = 5; i > 0; i--) if (present[i] && 3'(i) > attribute) following = 3'(i);
    end
    wire end_attribute = component == sizes(attribute, vtx_format);
    wire end_data = extra || (end_attribute && following == 3'd6);
    wire end_vertex = end_data && (!cur.immediate || words + 5'd1 >= 5'(vtx[cur.version].stride));
    // The word: from the stream or the line
    wire skip = busy && !clipping && !cur.immediate && held && !cur.reuse;       // drop the line the last vertex left
    wire word_valid = busy && !clipping && (cur.immediate ? vertex_valid : line_valid && !skip);
    wire [31:0] word = cur.immediate ? vertex_data : line[32*at +: 32];
    wire start_room;
    wire take = word_valid && (!end_vertex || start_room) && (!tmp_we || tmp_ready);
    assign vertex_pop = take && cur.immediate;
    assign line_pop = ((skip || idle) && held && line_valid) || (take && !cur.immediate && at == 2'd3);

    function automatic logic [31:0] unorm(input logic [7:0] c);     // c * 257 / 65536
        logic [15:0] m;
        logic [3:0] lz;
        m = {c, c};
        lz = '0;
        for (int i = 0; i < 16; i++) if (m[i]) lz = 4'(15 - i);
        m = m << lz;
        return c == 0 ? 32'h0 : {1'b0, 8'd126 - 8'(lz), m[14:0], 8'b0};
    endfunction

    // Between two vertices, the clipper may load one.
    wire begin_clip = !busy && clip_valid && free_valid;
    wire next_vertex = (!busy || (take && end_vertex)) && load_valid && !clip_valid && free_valid;
    assign load_pop = next_vertex;
    assign free_take = next_vertex || begin_clip;
    wire clip_step = clipping && clip_data_valid && clip_data_ready;
    assign clip_data_ready = (!tmp_we || tmp_ready) && start_room;
    assign start = start_pending && start_ready && !tmp_we;
    assign start_room = !start_pending || start;
    assign loader_idle = !busy && !load_valid && !a1_valid && !a2_valid && !job_valid && !start_pending;
    assign idle = loader_idle && !active;
    logic [THW-1:0] thread;
    localparam logic [31:0] ONE = 32'h3f800000;

    always_ff @(posedge clk) begin
        in_we <= '0;
        clip_take <= begin_clip;
        if (tmp_ready) tmp_we <= 1'b0;
        if (start) start_pending <= 1'b0;
        if (skip && line_valid) held <= 1'b0;
        if (take) begin
            words <= words + 1'b1;
            at <= at + 1'b1;
            if (!cur.immediate) held <= end_vertex && at != 2'd3;
            in_thread <= thread;
            in_reg <= attribute;
            if (!extra) begin
                if (attribute == 3'd2 || attribute == 3'd3) begin
                    in_we <= '1;
                    in_data <= {unorm(word[31:24]), unorm(word[7:0]), unorm(word[15:8]), unorm(word[23:16])};
                end else if (component == 0) begin
                    in_we <= '1;
                    in_data <= {ONE, 64'h0, word};
                end else begin
                    in_we <= 4'b0001 << component;
                    in_data <= {4{word}};
                end
            end
            component <= end_attribute ? '0 : component + 1'b1;
            if (end_attribute) attribute <= following;
            if (end_data) extra <= 1'b1;
            if (end_vertex) begin
                busy <= 1'b0;
                start_pending <= 1'b1;
                {start_thread, start_pc, start_rel, start_slot, start_present, start_version} <= {thread, vtx[cur.version].pc, 3'd0, cur.slot, present, cur.version};
            end
        end
        if (clip_step) begin
            in_thread <= thread;
            in_reg <= clip_data_reg;
            in_data <= clip_data;
            if (clip_data_second) tmp_we <= 1'b1;
            else in_we <= '1;
            if (clip_data_last) begin
                {busy, clipping} <= '0;
                start_pending <= 1'b1;
                {start_thread, start_pc, start_rel, start_slot, start_present, start_version} <= {thread, clip_pc, clip_plane, clip_slot, 6'h3f, clip_version};
            end
        end
        if (next_vertex || begin_clip) begin
            busy <= 1'b1;
            clipping <= begin_clip;
            thread <= free_thread;
            cur <= load;
            at <= load.first;
            {attribute, component, words, extra} <= '0;
        end
        if (idle) held <= 1'b0;
        if (reset) {busy, clipping, start_pending, held, tmp_we} <= '0;
    end
endmodule
