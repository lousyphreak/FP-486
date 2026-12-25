// The command processor: reads the command stream, a dword a clock, and
// passes it on. Commands (bits 31-28 of the first dword):
//   0  nothing
//   1  registers: 27-16 count, 7-0 the first; then their values
//   2  draw vertices from the stream: 25-24 list, strip or fan, 15-0 count
//   3  draw consecutive vertices from memory: the same, then the first index
//   4  draw with 16-bit indices from memory: 23-0 count, then their address (16-byte aligned)
//   5  draw with 16-bit indices from the stream, two in a dword
//   6  clear: bit 24 colour, 25 depth, 26 all of the depth surface, 27 instead write depth out
//      uncompressed; then x0 y0 and x1 y1 (16 bits each, y above)
//   7  fence: writes the caches back, then sets the fence register to the next dword
//   8  run a list from memory (23-0 dwords): its address (16-byte aligned). Lists do not nest.
//   9  constants, 10 vertex programs (3 dwords an instruction): 27-16 count, 8-0 the first
//  12  a triangle with gradients, 13 one or two pixels: see g3d_grad
//  11  tables: 27-16 count, 15-12 which (0 the palette of both texture units, 2 the fog's, 4 + bank and
//      8 + bank a palette of unit 0 or 1), 7-0 the first entry
//
// Pixel state, clears and fences go into the primitive queue among the
// triangles. Vertex state and constants come in versions: a change that finds
// the current one in use goes into the next, so that draws overlap. The
// programs do not: loading one waits for all vertices.
module g3d_cp (
    input  wire clk, reset,
    input  wire host_valid,
    input  wire [31:0] host_data,
    output wire host_pop,
    // Memory reads: lists and indices
    output logic rd_valid,
    input  wire rd_ready,
    output logic [27:4] rd_line,
    output logic [4:0] rd_count,
    input  wire rsp_valid,
    input  wire [127:0] rsp_data,
    // To the primitive queue
    output logic state_valid,
    output logic [g3d_pkg::SAW-1:0] state_addr,
    output logic [31:0] state_data,
    input  wire state_ready,
    // To the index stage
    output logic draw_valid,
    output logic [1:0] draw_prim,
    output logic draw_immediate, draw_indexed,
    output logic [23:0] draw_count,
    output logic [19:0] draw_first,
    output logic draw_last_vertex,
    input  wire draw_busy,
    output logic index_valid,
    output logic [15:0] index_data,
    input  wire index_pop,
    output wire vertex_valid,
    output wire [31:0] vertex_data,
    input  wire vertex_pop,
    // Vertex state
    output logic [g3d_pkg::VERW-1:0] version,          // of the next draw
    input  wire [g3d_pkg::VERS-1:0] version_used,       // by vertices or triangles that may be clipped
    output g3d_pkg::vtx_t [g3d_pkg::VERS-1:0] vtx,
    output logic [8:0] clip_pc,
    input  wire fetch_idle, vs_idle,
    output logic ucode_we,
    output logic [8:0] ucode_addr,
    output logic [64:0] ucode_data,
    output logic const_we,
    output logic [g3d_pkg::VERW+7:0] const_addr,
    output logic [127:0] const_data,
    // Gradient triangles and pixels
    output wire grad_valid,
    output wire [31:0] grad_word,
    input  wire grad_ready, grad_last,
    input  wire grad_idle,                 // all are in the primitive queue: what follows may go there
    input  wire grad_free,                 // vertices may use their buffer
    output wire idle
);
    import g3d_pkg::*;

    // ---------------------------------------------------------------- list
    // Lists and indices share the read port; the lines come back in order.
    localparam int LQ = 32;
    logic list_active;                     // the stream comes from the list
    logic [23:0] list_dwords;              // still to unpack
    logic [27:4] list_line;
    logic [21:0] list_lines;               // still to request
    logic [5:0] list_room, index_room;     // free lines in the queues
    logic [27:4] index_line;
    logic [20:0] index_lines;
    logic [23:0] index_left;               // indices still to take from memory
    logic index_memory;
    wire tag_valid, tag_index;
    wire rd_take = rd_valid && rd_ready;
    logic rd_index;

    wire list_valid, ixq_valid;
    wire [127:0] list_word, ixq_word;
    logic [1:0] list_at;
    logic [2:0] ix_at;
    wire list_pop, ixq_pop;
    g3d_fifo #(.W(128), .DEPTH(LQ)) list_queue (
        .clk, .reset, .push(rsp_valid && !tag_index), .din(rsp_data), .pop(list_pop), .dout(list_word),
        .valid(list_valid), .full(), .count()
    );
    g3d_fifo #(.W(128), .DEPTH(LQ)) index_queue (
        .clk, .reset, .push(rsp_valid && tag_index), .din(rsp_data), .pop(ixq_pop), .dout(ixq_word),
        .valid(ixq_valid), .full(), .count()
    );
    // Requests in flight: which queue, how many lines
    wire [4:0] tag_count;
    logic [4:0] tag_seen;
    wire tag_pop = rsp_valid && tag_seen + 5'd1 == tag_count;
    g3d_fifo #(.W(6), .DEPTH(16)) tags (
        .clk, .reset, .push(rd_take), .din({rd_index, rd_count}), .pop(tag_pop), .dout({tag_index, tag_count}),
        .valid(tag_valid), .full(), .count()
    );
    always_ff @(posedge clk)
        if (reset) tag_seen <= '0;
        else if (rsp_valid) tag_seen <= tag_pop ? '0 : tag_seen + 1'b1;

    // Runs of up to 8 lines within 2 KiB
    function automatic logic [4:0] run(input logic [21:0] lines, input logic [10:4] at);
        logic [4:0] n;
        n = lines >= 22'd8 ? 5'd8 : 5'(lines);
        if (8'(at) + 8'(n) > 8'd128) n = 5'(8'd128 - 8'(at));
        return n;
    endfunction
    wire [4:0] list_run = run(list_lines, list_line[10:4]);
    wire [4:0] index_run = run(22'(index_lines), index_line[10:4]);
    logic start_list, start_index;
    wire [31:0] word;
    logic [23:0] count;
    always_ff @(posedge clk) begin
        if (rd_ready) rd_valid <= 1'b0;
        if (!rd_valid || rd_ready) begin
            if (index_lines != 0 && index_room >= 6'(index_run)) begin
                rd_valid <= 1'b1;
                {rd_line, rd_count, rd_index} <= {index_line, index_run, 1'b1};
                index_line <= index_line + 24'(index_run);
                index_lines <= index_lines - 21'(index_run);
            end else if (list_lines != 0 && list_room >= 6'(list_run)) begin
                rd_valid <= 1'b1;
                {rd_line, rd_count, rd_index} <= {list_line, list_run, 1'b0};
                list_line <= list_line + 24'(list_run);
                list_lines <= list_lines - 22'(list_run);
            end
        end
        if (start_list) begin
            list_line <= word[27:4];
            list_lines <= 22'((25'(count) + 25'd3) >> 2);
        end
        if (start_index) begin
            index_line <= word[27:4];
            index_lines <= 21'((25'(count) + 25'd7) >> 3);
        end
        if (reset) begin
            rd_valid <= 1'b0;
            {list_lines, index_lines} <= '0;
        end
    end
    // Room counts what is requested, not what has arrived.
    wire req_list = (!rd_valid || rd_ready) && !(index_lines != 0 && index_room >= 6'(index_run)) && list_lines != 0 && list_room >= 6'(list_run);
    wire req_index = (!rd_valid || rd_ready) && index_lines != 0 && index_room >= 6'(index_run);
    always_ff @(posedge clk)
        if (reset) begin
            list_room <= 6'(LQ);
            index_room <= 6'(LQ);
        end else begin
            list_room <= list_room - (req_list ? 6'(list_run) : 6'd0) + 6'(list_pop);
            index_room <= index_room - (req_index ? 6'(index_run) : 6'd0) + 6'(ixq_pop);
        end

    // --------------------------------------------------------------- stream
    typedef enum logic [4:0] {HEAD, REGS, DRAW_ARG, IMMEDIATE, INDICES, INDEX_ARG, INDEX_MEM, CLEAR0, CLEAR1, CLEAR2, FENCE, LIST_ARG,
                              CONSTS, UCODE, PALETTE, WAIT_DRAW, GRAD} state_t;
    state_t state;
    logic [23:0] left;
    logic [8:0] addr;
    logic [1:0] sub;
    logic [31:0] header;
    logic [127:0] collected;               // of a constant
    logic half;                            // the upper index of the dword is next
    logic take;
    wire dword_valid, dword_full, dword_last;
    wire [31:0] dword;
    wire list_end = list_dwords == 24'd1;
    wire unpack = list_valid && !dword_full && list_dwords != 0;
    assign list_pop = unpack && (list_at == 2'd3 || list_end);
    g3d_fifo #(.W(33), .DEPTH(4)) dwords (
        .clk, .reset, .push(unpack), .din({list_end, list_word[32*list_at +: 32]}), .pop(take && list_active), .dout({dword_last, dword}),
        .valid(dword_valid), .full(dword_full), .count()
    );
    wire word_valid = list_active ? dword_valid : host_valid;
    assign word = list_active ? dword : host_data;
    assign host_pop = take && !list_active;
    assign count = header[23:0];
    wire state_room = !state_valid || state_ready;
    wire vertex_reg = addr[7:6] == 2'b01;
    // Vertices of a draw go straight to the fetch unit.
    assign vertex_valid = state == IMMEDIATE && word_valid;
    assign vertex_data = word;
    // Indices
    assign index_memory = state == INDEX_MEM;
    wire some_index = index_memory ? ixq_valid && index_left != 0 : state == INDICES && word_valid;
    wire indices_full, index_there;
    wire [15:0] index_next;
    wire index_take = some_index && !indices_full;
    g3d_fifo #(.W(16), .DEPTH(4)) indices (
        .clk, .reset, .push(some_index), .din(index_memory ? ixq_word[16*ix_at +: 16] : half ? word[31:16] : word[15:0]),
        .pop(!index_valid || index_pop), .dout(index_next), .valid(index_there), .full(indices_full), .count()
    );
    // The first one in a register: much hangs on it in the fetch unit.
    always_ff @(posedge clk)
        if (reset) index_valid <= 1'b0;
        else if (!index_valid || index_pop) {index_valid, index_data} <= {index_there, index_next};
    assign ixq_pop = index_memory && index_take && (ix_at == 3'd7 || index_left == 24'd1);
    wire quiet = vs_idle && fetch_idle && !draw_busy && !draw_valid;
    assign idle = state == HEAD && !word_valid && !list_active && !state_valid && grad_idle;
    wire head_grad = word[31:29] == 3'b110;
    wire head_draw = word[31:28] >= 4'd2 && word[31:28] <= 4'd5;
    assign grad_valid = word_valid && (state == GRAD || (state == HEAD && head_grad));
    assign grad_word = word;

    // ------------------------------------------------------------- versions
    // The versions take turns. A new one has to have what was written to the
    // ones before it: writes also go into a log, from which every version
    // that is not in use catches up.
    localparam int LOG = 6;
    (* ram_style = "distributed" *) logic [135:0] log_mem [1 << LOG];
    logic [LOG:0] log_head;
    logic [VERS-1:0][LOG:0] log_at;        // the version has everything before
    logic log_room;
    wire [VERS-1:0] used = version_used | (VERS'(draw_valid) << version);
    logic [VERS-1:0] behind;
    logic replay;
    logic [VERW-1:0] replays;
    wire [VERW-1:0] next_version = version + 1'b1;
    wire vertex_state = vertex_reg && addr[7:0] != R_CLIP_PC;
    wire change = word_valid && (state == CONSTS || (state == REGS && vertex_state));
    wire flip = change && used[version] && !used[next_version] && !behind[next_version];
    wire const_take = take && state == CONSTS && sub == 2'd3;
    always_comb begin
        automatic logic [LOG:0] d;
        log_room = 1'b1;
        for (int i = 0; i < VERS; i++) begin
            d = log_head - log_at[i];
            behind[i] = d != 0;
            log_room &= !d[LOG];
        end
        replay = 1'b0;
        replays = next_version;
        for (int i = VERS - 1; i >= 1; i--) begin
            automatic logic [VERW-1:0] n;
            n = version + VERW'(i);
            if (behind[n] && !used[n]) begin
                replay = !const_take;
                replays = n;
            end
        end
    end
    wire [135:0] log_q = log_mem[log_at[replays][LOG-1:0]];

    always_comb begin
        take = 1'b0;
        start_list = 1'b0;
        start_index = 1'b0;
        if (word_valid)
            case (state)
                HEAD: take = head_grad ? grad_ready : grad_idle && (grad_free || !head_draw);
                GRAD: take = grad_ready;
                REGS: take = vertex_state ? !used[version] : vertex_reg ? quiet : state_room;
                CLEAR0, CLEAR1, FENCE, PALETTE: take = state_room;
                CLEAR2: take = 1'b0;
                DRAW_ARG: take = 1'b1;
                INDEX_ARG: begin
                    take = index_lines == 0;
                    start_index = index_lines == 0;
                end
                LIST_ARG: begin
                    take = 1'b1;
                    start_list = !list_active;
                end
                IMMEDIATE: take = vertex_pop;
                INDICES: take = index_take && (half || left == 24'd1);
                CONSTS: take = sub != 2'd3 || (!used[version] && log_room);
                UCODE: take = quiet;
                default: ;
            endcase
    end

    // The vertex state: a version takes a register's value, or all of the one before
    vtx_t vtx_in;
    logic [VERS-1:0][2:0] vtx_we;          // program, format, base
    always_comb begin
        vtx_in = flip ? vtx[version] : '{base: word[27:2], format: word[7:0], stride: word[21:16], pc: word[8:0]};
        vtx_we = '0;
        if (flip) vtx_we[next_version] = '1;
        else if (take && state == REGS) vtx_we[version] = {addr[7:0] == R_VS_PC, addr[7:0] == R_VTX_FORMAT, addr[7:0] == R_VTX_BASE};
    end

    always_ff @(posedge clk) begin
        if (state_ready) state_valid <= 1'b0;
        if (draw_valid && !draw_busy) draw_valid <= 1'b0;
        ucode_we <= 1'b0;
        const_we <= 1'b0;
        if (unpack) begin
            list_at <= list_end ? '0 : list_at + 1'b1;
            list_dwords <= list_dwords - 1'b1;
        end
        if (take && list_active && dword_last) list_active <= 1'b0;
        if (index_memory && index_take) begin
            ix_at <= index_left == 24'd1 ? '0 : ix_at + 1'b1;
            index_left <= index_left - 1'b1;
        end
        if (replay) begin
            const_we <= 1'b1;
            const_addr <= {replays, log_q[135:128]};
            const_data <= log_q[127:0];
            log_at[replays] <= log_at[replays] + 1'b1;
        end
        if (flip) version <= next_version;
        for (int i = 0; i < VERS; i++) begin
            if (vtx_we[i][0]) vtx[i].base <= vtx_in.base;
            if (vtx_we[i][1]) {vtx[i].stride, vtx[i].format} <= {vtx_in.stride, vtx_in.format};
            if (vtx_we[i][2]) vtx[i].pc <= vtx_in.pc;
        end
        case (state)
            HEAD: if (take) begin
                header <= word;
                left <= 24'(word[27:16]);
                addr <= word[8:0];
                sub <= '0;
                half <= 1'b0;
                draw_prim <= word[25:24];
                draw_count <= 24'(word[15:0]);
                draw_first <= '0;
                draw_immediate <= word[31:28] == 4'd2;
                draw_indexed <= word[31:28] == 4'd4 || word[31:28] == 4'd5;
                case (word[31:28])
                    4'd1: if (word[27:16] != 0) state <= REGS;
                    4'd2: if (word[15:0] != 0) begin
                        state <= IMMEDIATE;
                        draw_valid <= 1'b1;
                        left <= 24'(word[15:0]);
                    end
                    4'd3: state <= DRAW_ARG;
                    4'd4: begin
                        state <= INDEX_ARG;
                        draw_count <= word[23:0];
                    end
                    4'd5: if (word[15:0] != 0) begin
                        state <= INDICES;
                        draw_valid <= 1'b1;
                        left <= 24'(word[15:0]);
                    end
                    4'd6: state <= CLEAR0;
                    4'd7: state <= FENCE;
                    4'd8: state <= LIST_ARG;
                    4'd9: if (word[27:16] != 0) state <= CONSTS;
                    4'd10: if (word[27:16] != 0) state <= UCODE;
                    4'd11: if (word[27:16] != 0) state <= PALETTE;
                    4'd12, 4'd13: state <= GRAD;
                    default: ;
                endcase
            end
            REGS: if (take) begin
                if (vertex_reg)
                    case (addr[7:0])
                        R_CLIP_PC: clip_pc <= word[8:0];
                        default: ;
                    endcase
                else begin
                    state_valid <= 1'b1;
                    state_addr <= {K_REG, addr[7:0]};
                    state_data <= word;
                    if (addr[7:0] == R_RASTER) draw_last_vertex <= word[3];
                end
                addr[7:0] <= addr[7:0] + 1'b1;
                left <= left - 1'b1;
                if (left == 24'd1) state <= HEAD;
            end
            DRAW_ARG: if (take) begin
                draw_first <= word[19:0];
                draw_valid <= draw_count != 0;
                state <= WAIT_DRAW;
            end
            INDEX_ARG: if (take) begin
                index_left <= count;
                draw_valid <= draw_count != 0;
                ix_at <= '0;
                state <= INDEX_MEM;
            end
            // Vertices and indices are taken by the units that need them.
            IMMEDIATE: if (take) begin
                sub <= '0;
                addr <= addr + 1'b1;
            end
            INDICES: if (index_take) begin
                half <= !half;
                left <= left - 1'b1;
                if (left == 24'd1) state <= WAIT_DRAW;
            end
            INDEX_MEM: if (index_left == 0) state <= WAIT_DRAW;
            WAIT_DRAW: if (!draw_valid && !draw_busy) state <= HEAD;
            CLEAR0, CLEAR1: if (take) begin
                state_valid <= 1'b1;
                state_addr <= state == CLEAR0 ? 12'h032 : 12'h033;
                state_data <= word;
                state <= state == CLEAR0 ? CLEAR1 : CLEAR2;
            end
            CLEAR2: if (state_room) begin
                state_valid <= 1'b1;
                state_addr <= 12'h034;
                state_data <= 32'(header[27:24]);
                state <= HEAD;
            end
            FENCE: if (take) begin
                state_valid <= 1'b1;
                state_addr <= 12'h03f;
                state_data <= word;
                state <= HEAD;
            end
            LIST_ARG: if (take) begin
                if (!list_active && count != 0) begin
                    list_active <= 1'b1;
                    list_dwords <= count;
                    list_at <= '0;
                end
                state <= HEAD;
            end
            CONSTS: if (take) begin
                collected <= {word, collected[127:32]};
                sub <= sub + 1'b1;
                if (sub == 2'd3) begin
                    const_we <= 1'b1;
                    const_addr <= {version, addr[7:0]};
                    const_data <= {word, collected[127:32]};
                    log_mem[log_head[LOG-1:0]] <= {addr[7:0], word, collected[127:32]};
                    log_head <= log_head + 1'b1;
                    log_at[version] <= log_head + 1'b1;
                    addr <= addr + 1'b1;
                    left <= left - 1'b1;
                    if (left == 24'd1) state <= HEAD;
                end
            end
            UCODE: if (take) begin
                case (sub)
                    2'd0: ucode_data[31:0] <= word;
                    2'd1: ucode_data[63:32] <= word;
                    default: ucode_data[64] <= word[0];
                endcase
                sub <= sub == 2'd2 ? '0 : sub + 1'b1;
                if (sub == 2'd2) begin
                    ucode_we <= 1'b1;
                    ucode_addr <= addr;
                    addr <= addr + 1'b1;
                    left <= left - 1'b1;
                    if (left == 24'd1) state <= HEAD;
                end
            end
            PALETTE: if (take) begin
                state_valid <= 1'b1;
                state_addr <= {header[15:12] == 4'd0 ? K_PAL : header[15:12], addr[7:0]};
                state_data <= word;
                addr <= addr + 1'b1;
                left <= left - 1'b1;
                if (left == 24'd1) state <= HEAD;
            end
            GRAD: if (take && grad_last) state <= HEAD;
            default: ;
        endcase
        // The fetch unit counts the dwords of immediate vertices.
        if (state == IMMEDIATE && !draw_valid && !draw_busy) state <= HEAD;
        if (reset) begin
            state <= HEAD;
            {state_valid, draw_valid, list_active, draw_last_vertex} <= '0;
            list_dwords <= '0;
            index_left <= '0;
            {vtx, clip_pc, version, log_head, log_at} <= '0;
        end
    end
endmodule
