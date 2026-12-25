// A 3dfx Voodoo Graphics (SST-1) in front of the G3D core: what the CPU
// writes to its registers, frame buffer and texture memory becomes commands
// and memory writes of the core.
//
//   voodoo_host    posts writes, answers reads; initialization registers
//   voodoo_fifo    up to 65,536 writes, in block RAM and DDR3
//   here           works them off in order, one register write a clock. The
//                  parameters of triangles become floats on their way into
//                  the bank; a triangle command reads it out as a gradient
//                  triangle, two register writes go out for every register of the core
//                  that has changed before (voodoo_state)
//   voodoo_lfb     frame buffer writes as pixels
//   voodoo_texture where texels go
//   voodoo_ncc     NCC tables as palettes
//
// The core belongs to the native interface or to the Voodoo: `want` asks
// for it, `granted` says that it is there.
//
// Drawing is seen in memory after a fence, which writes the caches back.
// There is one before swaps, reads of the frame buffer, and texture downloads
// after textured drawing, and when nothing comes for a while.
module voodoo #(
    parameter bit TWO_TMUS = 0,
    parameter logic [27:0] COLOR = 28'he400000,
    parameter logic [27:0] BUFFER_BYTES = 28'h180000,
    parameter logic [27:0] DEPTH = 28'he880000,
    parameter logic [1:0][27:0] TEXELS = {28'hf000000, 28'hec00000},
    parameter logic [27:0] RING = 28'hf400000,
    parameter int LINE_CLOCKS = 3175
) (
    input  wire clk, reset,
    // The host: addresses within the 16 MiB, one access at a time
    input  wire host_valid, host_we,
    input  wire [23:2] host_addr,
    input  wire [3:0] host_sel,
    input  wire [31:0] host_wdata,
    output wire host_ready,                // taken this clock
    output wire host_rvalid,
    output wire [31:0] host_rdata,
    input  wire [31:0] init_enable,        // PCI configuration 40h
    // The core
    output logic want,                     // there is something to do, or not finished
    input  wire granted,
    input  wire fresh,                     // a pulse before: the core has been reset, its registers and tables are lost
    output wire cmd_valid,
    output wire [31:0] cmd_data,
    input  wire cmd_ready,
    input  wire [31:0] fence,
    input  wire core_idle,
    // Texture downloads
    output wire wr_valid,
    output wire [27:2] wr_addr,
    output wire [3:0] wr_sel,
    output wire [31:0] wr_data,
    input  wire wr_ready, wr_idle,
    // Lines for the CPU, one at a time
    output logic rd_valid,
    output logic [27:4] rd_line,
    input  wire rd_ready, rd_reply,
    input  wire [127:0] rd_data,
    // Lines of the FIFO's ring
    output wire spill_valid,
    output wire [27:4] spill_line,
    output wire [127:0] spill_data,
    input  wire spill_ready, spill_ack,
    output wire fill_valid,
    output wire [27:4] fill_line,
    input  wire fill_ready, fill_reply,
    input  wire [127:0] fill_data,
    // The picture
    output wire display_on,
    output logic [27:4] display_base,
    output wire [10:0] display_width, display_height,
    output wire gamma_we,
    output wire [5:0] gamma_addr,
    output wire [23:0] gamma_data,
    input  wire vblank,
    output logic [g3d_pkg::VOODOO_EVENTS-1:0] events       // for g3d_counters, listed at the end
);
    import voodoo_pkg::*;
    // ================================================================ host
    localparam int W = 58;
    wire push, room, waits;
    wire [23:2] push_addr;
    wire [3:0] push_sel;
    wire [31:0] push_data;
    wire [16:0] waiting;
    wire [W-1:0] entry;
    logic entry_pop;
    logic clearing;                        // the registers, after a reset
    voodoo_fifo #(.W(W), .RING(RING[27:4])) fifo (
        .clk, .reset, .push, .din({push_addr, push_sel, push_data}), .hold(clearing), .room, .pop(entry_pop), .valid(waits), .dout(entry), .count(waiting),
        .wr_valid(spill_valid), .wr_line(spill_line), .wr_data(spill_data), .wr_ready(spill_ready), .wr_ack(spill_ack),
        .rd_valid(fill_valid), .rd_line(fill_line), .rd_ready(fill_ready), .rd_reply(fill_reply), .rd_data(fill_data)
    );
    wire ask, ask_frame, buffers_reset, triple, no_texture;
    wire [21:2] ask_addr;
    logic answer, busy, swapped;
    logic [31:0] answer_data;
    logic [1:0] front, back;               // buffers
    logic [1:0] shown;                     // on the screen: behind `front` while a swap waits
    wire [9:0] origin;
    voodoo_host #(.LINE_CLOCKS(LINE_CLOCKS)) host (
        .clk, .reset, .bus_valid(host_valid), .bus_we(host_we), .bus_addr(host_addr), .bus_sel(host_sel), .bus_wdata(host_wdata), .bus_ready(host_ready), .host_rvalid, .host_rdata, .init_enable,
        .push, .push_addr, .push_sel, .push_data, .room, .waiting, .ask, .ask_frame, .ask_addr, .answer, .answer_data, .busy, .swapped, .displayed(shown),
        .buffers_reset, .triple, .no_texture, .origin, .display_on, .display_width, .display_height, .gamma_we, .gamma_addr, .gamma_data, .vblank
    );

    // ================================================================ head
    // The next write, decoded. n is the register's number, address / 4.
    typedef enum logic [3:0] {K_NONE, K_PARAMETER, K_VERTEX, K_MODE, K_NCC, K_PALETTE, K_FOG, K_TRIANGLE, K_FILL, K_SWAP, K_LFB, K_TEXTURE} kind_t;
    typedef struct packed {
        kind_t kind;
        logic core;                        // the core is needed
        logic [21:2] addr;
        logic [3:0] sel;
        logic [31:0] data;
        logic [2:0] chip;                  // texture units 1 and 0, the FBI
    } head_t;
    head_t head, next_head;
    logic head_valid, take;
    logic [1:0] age;                       // clocks that the head is there, up to 3
    wire [23:2] ea = entry[57:36];
    wire [7:0] en = ea[9:2];
    wire [31:0] ed = entry[31:0];
    always_comb begin
        next_head = '{kind: K_NONE, core: 1'b0, addr: ea[21:2], sel: entry[35:32], data: ed, chip: ea[13:10] == 0 ? {TWO_TMUS, 2'b11} : {TWO_TMUS && ea[12], ea[11:10]}};
        if (ea[23]) begin
            next_head.kind = K_TEXTURE;
            next_head.chip = {TWO_TMUS && ea[22:21] == 2'd1, ea[22:21] == 2'd0, 1'b0};
        end else if (ea[22]) next_head.kind = K_LFB;
        else if (en[7:6] == 2'b00) begin   // integers, then floats
            if (en[4:3] != 0) next_head.kind = K_PARAMETER;
            else if (en[2:1] != 0) next_head.kind = K_VERTEX;
            else if (en == 8'h20) next_head.kind = K_TRIANGLE;
        end else
            case (en)
                8'h40: next_head.kind = K_TRIANGLE;
                8'h49: next_head.kind = K_FILL;
                8'h4a: next_head.kind = K_SWAP;
                default:
                    if (en >= 8'h58 && en < 8'h78) next_head.kind = K_FOG;
                    else if (en >= 8'hc9 && en <= 8'he0) next_head.kind = ed[31] && en >= 8'hcd && en <= 8'hd4 ? K_PALETTE : K_NCC;
                    else next_head.kind = K_MODE;
            endcase
        if ((next_head.kind == K_FOG && !next_head.chip[0]) || (next_head.kind == K_PALETTE && next_head.chip[2:1] == 0)) next_head.kind = K_NONE;
        next_head.core = next_head.kind inside {K_PALETTE, K_FOG, K_TRIANGLE, K_FILL, K_LFB, K_TEXTURE};
    end
    assign entry_pop = waits && (!head_valid || take);
    always_ff @(posedge clk) begin
        if (!head_valid || take) begin
            head <= next_head;
            head_valid <= waits;
            age <= '0;
        end else age <= age + 2'(age != 2'd3);
        if (reset) head_valid <= 1'b0;
    end
    wire [7:0] n = head.addr[9:2];

    typedef enum logic [4:0] {RUN, PREPARE, CHECK, WRITES, SYNC, SYNC_END, NCC, NCC_RUN, NCC_END, EMIT, PIXEL, FENCE, FENCE_NUMBER, FENCE_WAIT, SWAP, SWAP_WAIT,
                              CONSTANTS, TABLE, TABLE_FIRST, TABLE_LAST, READ, READ_2, READ_3, READ_WAIT, ANSWER} state_t;
    state_t state, after;

    // =========================================================== registers
    regs_t regs;
    mode_t mode;
    logic raw_color, raw_depth, fill;
    logic [GROUPS-1:0] dirty, stale;       // groups whose registers may have changed; from this write
    localparam logic [GROUPS-1:0] ALL = '1;
    function automatic logic [GROUPS-1:0] group(input group_t g);
        return GROUPS'(1) << g;
    endfunction
    localparam logic [GROUPS-1:0] COMBINES = GROUPS'(1) << G_BLEND | GROUPS'(1) << G_COLORS | GROUPS'(1) << G_COMBINE | GROUPS'(1) << G_THIRD |
                                             GROUPS'(1) << G_UNIT0 | GROUPS'(1) << G_UNIT1;
    wire set = take && head.kind == K_MODE;
    always_comb begin
        stale = '0;
        if (set && head.chip[0])
            case (n)
                8'h41, 8'h43: stale = COMBINES;
                8'h42: stale = COMBINES;
                8'h44: stale = COMBINES | group(G_TARGET);
                8'h45, 8'h46, 8'h47: stale = group(G_TARGET);
                8'h4b, 8'h51, 8'h52: stale = group(G_COLORS);
                8'h4c, 8'h50: stale = group(G_CONSTANT);
                8'h4d: stale = group(G_BLEND);
                default: ;
            endcase
        if (set && n == 8'hc0) stale = COMBINES;
        if (set && (n == 8'hc1 || n == 8'hc2 || n == 8'hc3)) stale = {head.chip[2], head.chip[1]} << G_UNIT0;
        if (set && n == 8'hc8) stale = ALL;
    end
    always_ff @(posedge clk) begin
        if (set && head.chip[0])
            case (n)
                8'h41: regs.color_path <= head.data[27:0];
                8'h42: regs.fog_mode <= head.data[5:0];
                8'h43: regs.alpha_mode <= head.data;
                8'h44: regs.fbz_mode <= head.data[20:0];
                8'h45: regs.lfb_mode <= head.data[16:0];
                8'h46: {regs.clip_left, regs.clip_right} <= {head.data[25:16], head.data[9:0]};
                8'h47: {regs.clip_low, regs.clip_high} <= {head.data[25:16], head.data[9:0]};
                8'h4c: regs.za_color <= head.data;
                8'h52: regs.color1 <= head.data;
                default: ;
            endcase
        for (int u = 0; u < (TWO_TMUS ? 2 : 1); u++)
            if (set && head.chip[1 + u])
                case (n)
                    8'hc0: regs.unit[u].texture_mode <= head.data;
                    8'hc1: regs.unit[u].tlod <= head.data;
                    8'hc2: regs.unit[u].tdetail <= head.data[16:0];
                    8'hc3: regs.unit[u].base <= head.data[18:0];
                    default: ;
                endcase
        if (set && n == 8'hc8 && head.chip[1]) regs.identify <= head.data[18];
        if (reset) regs <= '0;
        if (!TWO_TMUS) regs.unit[1] <= '0;
    end

    // The FBI's registers 40h-5Fh once more, for the CPU to read and for
    // voodoo_state. A reset makes them 0, and those that cannot be read 1s.
    logic [4:0] clear_n;
    function automatic logic [31:0] bits_of(input logic [4:0] r);
        case (r)
            5'h01: return 32'h0fffffff;
            5'h02: return 32'h0000003f;
            5'h04: return 32'h001fffff;
            5'h05: return 32'h0001ffff;
            5'h06, 5'h07: return 32'h03ff03ff;
            5'h0b, 5'h0d: return 32'h00ffffff;
            5'h03, 5'h0c, 5'h10, 5'h11, 5'h12: return '1;
            default: return '0;
        endcase
    endfunction
    wire [31:0] bits = bits_of(clearing ? clear_n : n[4:0]);
    wire [4:0] stored_n;
    wire [31:0] stored;
    g3d_table #(.W(32), .DEPTH(32)) readable (
        .clk, .we(clearing || (set && head.chip[0] && n[7:5] == 3'b010 && bits != 0)), .wa(clearing ? clear_n : n[4:0]),
        .d(clearing ? {32{bits == 0}} : head.data & bits), .ra(state == SYNC ? stored_n : ask_addr[6:2]), .q(stored)
    );
    always_ff @(posedge clk) begin
        clear_n <= clear_n + 1'b1;
        if (clear_n == '1) clearing <= 1'b0;
        if (reset) {clearing, clear_n} <= {1'b1, 5'd0};
    end

    // ========================================================== parameters
    // Converted, then in one bank for the FBI and one for every unit:
    // {start, d/dx, d/dy or constants of fastfill; R G B Z A S T W}
    localparam logic [2:0] P_R = 0, P_G = 1, P_B = 2, P_Z = 3, P_A = 4, P_S = 5, P_T = 6, P_W = 7;
    logic conv_go;
    logic conv_float;
    logic [4:0] conv_fraction, conv_at;
    logic [31:0] conv_d;
    logic [2:0] conv_chip;
    wire [31:0] conv_q;
    logic [3:0] conv_valid;
    logic [3:0][7:0] conv_to;
    logic [2:0] constant;                  // of fastfill, in turn
    wire converting = conv_go || conv_valid != 0;
    always_ff @(posedge clk) begin
        automatic logic [2:0] p;
        p = head.addr[4:2];
        conv_go <= take && head.kind == K_PARAMETER;
        conv_float <= head.addr[7];
        conv_at <= {head.addr[6:5] - 2'd1, p};
        conv_chip <= head.chip;
        conv_d <= head.data;
        case (p)
            P_Z: conv_fraction <= head.addr[7] ? 5'd16 : 5'd28;
            P_S, P_T: conv_fraction <= head.addr[7] ? 5'd0 : 5'd18;
            P_W: conv_fraction <= head.addr[7] ? 5'd0 : 5'd30;
            default: begin
                conv_fraction <= head.addr[7] ? 5'd8 : 5'd20;
                if (!head.addr[7]) conv_d[31:24] <= {8{head.data[23]}};
            end
        endcase
        if (state == CONSTANTS) begin
            conv_go <= 1'b1;
            conv_float <= 1'b0;
            conv_fraction <= constant == P_Z ? 5'd17 : 5'd9;
            conv_at <= {2'd3, constant};
            conv_chip <= 3'b001;
            case (constant)
                P_R: conv_d <= {23'b0, regs.color1[23:16], 1'b1};
                P_G: conv_d <= {23'b0, regs.color1[15:8], 1'b1};
                P_B: conv_d <= {23'b0, regs.color1[7:0], 1'b1};
                P_Z: conv_d <= {15'b0, regs.za_color[15:0], 1'b1};
                default: conv_d <= {23'b0, 8'hff, 1'b1};
            endcase
        end
        conv_valid <= {conv_valid[2:0], conv_go};
        conv_to <= {conv_to[2:0], {conv_chip, conv_at}};
        if (reset) {conv_go, conv_valid} <= '0;
    end
    voodoo_float convert (.clk, .is_float(conv_float), .fraction(conv_fraction), .d(conv_d), .q(conv_q));
    wire [2:0] bank_we = {3{conv_valid[2]}} & conv_to[2][7:5];
    wire [4:0] bank_wa = conv_to[2][4:0];
    logic [4:0] bank_ra;
    wire [2:0][31:0] bank_q;
    for (genvar b = 0; b < 3; b++) begin : banks
        if (b < 2 || TWO_TMUS)
            g3d_table #(.W(32), .DEPTH(32)) bank (.clk, .we(bank_we[b]), .wa(bank_wa), .d(conv_q), .ra(bank_ra), .q(bank_q[b]));
        else assign bank_q[b] = '0;
    end

    // Corners: Ax Ay Bx By Cx Cy are 2 to 7, read as they go out
    wire [15:0] corner_q;
    logic [2:0] corner_go, corner_n1, corner_n2;
    wire [15:0] corner_x, corner_y;
    wire [1:0] corner_ra;
    voodoo_coordinate coordinate (.clk, .is_float(head.addr[7]), .d(head.data), .q(corner_q));
    for (genvar c = 0; c < 2; c++) begin : corners
        wire [15:0] kept;
        g3d_table #(.W(16), .DEPTH(4)) one (.clk, .we(corner_go[1] && corner_n2[0] == c), .wa(corner_n2[2:1]), .d(corner_q), .ra(corner_ra), .q(kept));
    end
    assign {corner_y, corner_x} = {corners[1].kept, corners[0].kept};
    wire bottom = regs.fbz_mode[17];
    wire [14:0] height16 = {11'(origin) + 11'd1, 4'b0};
    // {y, x} as the core takes them. A fill is all of 1024x768.
    wire [31:0] placed = fill ? {2'b0, {2{corner_ra == 2'd3}}, 13'b0, corner_ra == 2'd2, 14'b0} : {bottom ? {1'b0, height16} - corner_y : corner_y, corner_x};
    always_ff @(posedge clk) begin
        corner_go <= {1'b0, corner_go[0], take && head.kind == K_VERTEX};
        {corner_n2, corner_n1} <= {corner_n1, head.addr[4:2]};
        if (reset) corner_go <= '0;
    end

    // =============================================================== state
    logic [5:0] sync_state;
    logic [3:0] sync_group;
    wire [31:0] state_value;
    wire [1:0] use_texture;
    wire use_color, use_z;
    wire [1:0][1:0] use_bank;
    voodoo_state #(.TWO_TMUS(TWO_TMUS), .COLOR(COLOR), .BUFFER_BYTES(BUFFER_BYTES), .DEPTH(DEPTH), .TEXELS(TEXELS)) derive (
        .clk, .regs, .mode, .raw_color, .raw_depth, .fill, .lfb(mode != TRIANGLE && !fill), .front, .back, .origin, .no_texture,
        .state(sync_state), .value(state_value), .stored_n, .stored, .use_texture, .use_color, .use_z, .use_bank
    );
    // What the core has
    logic unknown;                         // everything has to go to it
    wire [31:0] shadow;
    logic [2:0] sync_valid;
    logic [2:0][5:0] sync_n;
    wire differs = sync_valid[1] && (unknown || shadow != state_value);
    g3d_table #(.W(32), .DEPTH(64)) shadows (.clk, .we(differs), .wa(sync_n[1]), .d(state_value), .ra(sync_n[1]), .q(shadow));
    logic change_push, change_pop, change_second;
    logic [39:0] change_in;
    wire change_valid;
    wire [39:0] change;
    wire [4:0] changes_count;
    g3d_fifo #(.W(40), .DEPTH(16)) changes (
        .clk, .reset, .push(change_push), .din(change_in), .pop(change_pop), .dout(change), .valid(change_valid), .full(), .count(changes_count)
    );
    wire sync_go = state == SYNC && sync_group < 4'(GROUPS) && dirty[sync_group] && changes_count < 5'd10;
    wire sync_done = !change_valid && !change_push && sync_valid == 0;
    always_ff @(posedge clk) begin
        sync_valid <= {1'b0, sync_valid[0], sync_go};
        sync_n <= {sync_n[1:0], sync_state};
        change_push <= differs;
        change_in <= {register_of(sync_n[1]), state_value};
        if (state == SYNC_END && sync_done) unknown <= 1'b0;       // `fresh` made all groups dirty, so all have been sent
        if (reset || fresh) unknown <= 1'b1;
        if (reset) {sync_valid, change_push} <= '0;
    end

    // ============================================================== output
    // Everything for the core passes here: values as they are, or from the banks
    logic e1, e1_table, e1_one, e1_zero, e1_negative;
    logic [31:0] e1_d;
    logic [1:0] e1_bank;
    logic e2, e2_negative;
    logic [31:0] e2_d;
    logic e0, e0_table;                    // from the state machine
    logic [31:0] e0_d;
    wire [9:0] out_count;
    wire out_valid;
    logic out_room;
    wire core_cmd = cmd_valid && cmd_ready;
    g3d_bfifo #(.W(32), .DEPTH(512)) out (
        .clk, .reset, .push(e2), .din({e2_d[31] ^ e2_negative, e2_d[30:0]}), .pop(core_cmd), .dout(cmd_data), .valid(cmd_valid), .count(out_count)
    );
    assign out_valid = out_count != 0;
    // The place in a gradient triangle
    logic [2:0] em_group;                  // 0 z w  1 colour  2 secondary  3, 4 units; 7 the head
    logic [1:0] em_kind;                   // at A, d/dx, d/dy
    logic [1:0] em_i;
    logic [4:0] em_groups;                 // that are there
    wire [2:0] em_next = em_group == 3'd0 && em_groups[1] ? 3'd1 : em_group <= 3'd1 && em_groups[2] ? 3'd2 : em_group <= 3'd2 && em_groups[3] ? 3'd3 :
                         em_group <= 3'd3 && em_groups[4] ? 3'd4 : 3'd6;
    wire em_last_i = em_i == (em_group == 3'd0 ? 2'd1 : em_group >= 3'd3 ? 2'd2 : 2'd3);
    wire em_end = em_group != 3'd7 && em_last_i && em_kind == 2'd2 && em_next == 3'd6;
    assign corner_ra = em_i;
    // Units without perspective divide by 1
    logic [1:0] divides;
    always_ff @(posedge clk) begin
        divides <= {regs.unit[1].texture_mode[0], regs.unit[0].texture_mode[0]};
        out_room <= out_count < 10'd500;
        e1 <= e0;
        e1_table <= e0_table;
        e1_d <= e0_d;
        e1_bank <= em_group == 3'd3 ? 2'd1 : em_group == 3'd4 ? 2'd2 : 2'd0;
        e1_negative <= e0_table && em_kind == 2'd2 && bottom && !fill;
        e1_zero <= 1'b0;
        e1_one <= 1'b0;
        bank_ra[4:3] <= fill ? 2'd3 : em_kind;
        case (em_group)
            3'd0: bank_ra[2:0] <= em_i[0] || (regs.fbz_mode[3] && !fill) ? P_W : P_Z;
            3'd1: bank_ra[2:0] <= em_i == 2'd3 ? P_A : 3'(em_i);
            3'd2: bank_ra[2:0] <= P_Z;
            default: bank_ra[2:0] <= 3'(P_S + 3'(em_i));
        endcase
        if ((em_group == 3'd2 && em_i == 2'd3) || (fill && em_kind != 0)) e1_zero <= 1'b1;
        else if ((em_group >= 3'd3 && em_i == 2'd2 && !divides[em_group == 3'd4]) || (fill && em_group == 3'd0 && em_i[0])) begin
            e1_zero <= em_kind != 0;
            e1_one <= em_kind == 0;
        end
        e2 <= e1;
        e2_negative <= e1_table && e1_negative && !e1_zero && !e1_one;
        e2_d <= !e1_table ? e1_d : e1_zero ? '0 : e1_one ? 32'h3f800000 : bank_q[e1_bank];
        if (reset) {e1, e2} <= '0;
    end

    // ============================================================== pixels
    wire [9:0] lfb_x, lfb_y;
    wire lfb_any, lfb_two, lfb_color, lfb_depth;
    wire [1:0][31:0] lfb_colors;
    wire [1:0][15:0] lfb_depths;
    voodoo_lfb pixels (
        .clk, .addr(head.addr), .sel(head.sel), .data(head.data), .mode(regs.lfb_mode), .bottom, .origin, .za_color(regs.za_color), .color1(regs.color1),
        .x(lfb_x), .y(lfb_y), .any(lfb_any), .two(lfb_two), .has_color(lfb_color), .has_depth(lfb_depth), .color(lfb_colors), .depth(lfb_depths)
    );
    logic [2:0] px_step;
    logic px_two, px_color, px_depth;
    logic [31:0] px_c1;
    logic [31:0] px_z;
    logic [31:0] px_c0, px_place;

    // ============================================================ textures
    logic [3:0] tx_valid;
    logic [2:0][31:0] tx_data;
    logic [2:0][3:0] tx_sel;
    logic [2:0] tx_unit;
    wire [21:2] tx_at;
    wire [1:0] tx_half;
    wire tx_low, tx_present;
    wire unit_t tx_regs = regs.unit[TWO_TMUS && head.chip[2]];
    voodoo_texture place (
        .clk, .addr(head.addr[20:2]), .tlod(tx_regs.tlod), .base(tx_regs.base), .wide(tx_regs.texture_mode[11]), .sequential(tx_regs.texture_mode[31]),
        .at(tx_at), .half(tx_half), .low(tx_low), .present(tx_present)
    );
    wire [4:0] tx_count;
    logic tx_room;
    wire tx_queued;
    wire tx_take = take && head.kind == K_TEXTURE && head.chip != 0;
    g3d_fifo #(.W(62), .DEPTH(16)) texels (
        .clk, .reset, .push(tx_valid[2] && tx_present),
        .din({TEXELS[tx_unit[2]][27:22], tx_at, tx_sel[2] & (tx_low ? '1 : {{2{tx_half[1]}}, {2{tx_half[0]}}}) & {{2{tx_half[1]}}, {2{tx_half[0]}}},
              tx_low ? {2{tx_data[2][15:0]}} : tx_data[2]}),
        .pop(wr_ready), .dout({wr_addr, wr_sel, wr_data}), .valid(tx_queued), .full(), .count(tx_count)
    );
    assign wr_valid = tx_queued;
    wire tx_busy = tx_valid != 0 || tx_queued;
    always_ff @(posedge clk) begin
        automatic logic [31:0] v;
        v = head.data;
        if (tx_regs.tlod[25]) v = {v[7:0], v[15:8], v[23:16], v[31:24]};
        if (tx_regs.tlod[26]) v = {v[15:0], v[31:16]};
        tx_room <= tx_count < 5'd9;
        tx_valid <= {1'b0, tx_valid[1:0], tx_take};
        tx_data <= {tx_data[1:0], v};
        tx_sel <= {tx_sel[1:0], head.sel};
        tx_unit <= {tx_unit[1:0], TWO_TMUS && head.chip[2]};
        if (reset) tx_valid <= '0;
    end

    // ============================================================ palettes
    logic [1:0][1:0] ncc_stale;            // of a unit, the tables written since they went to the core
    logic ncc_unit, ncc_table;
    logic [8:0] ncc_index;
    logic [2:0] ncc_valid;
    wire [31:0] ncc_color;
    voodoo_ncc #(.TWO_TMUS(TWO_TMUS)) ncc (
        .clk, .we({2{take && head.kind == K_NCC}} & head.chip[2:1]), .addr(5'(n - 8'hc9)), .data(head.data), .unit(ncc_unit), .table_n(ncc_table),
        .index(ncc_index[7:0]), .color(ncc_color)
    );
    logic [1:0] ncc_needed;
    always_ff @(posedge clk)
        for (int u = 0; u < 2; u++) ncc_needed[u] <= use_texture[u] && |(ncc_stale[u] & use_bank[u]);

    // =============================================================== swaps
    logic vblank_q, retrace;
    logic swap_waits;                      // `front` is to be shown
    logic [7:0] retraces, interval;        // retraces since the last swap
    logic [1:0] next_front, next_back;
    function automatic logic [1:0] turn(input logic [1:0] b, input logic three);
        return three ? (b == 2'd2 ? 2'd0 : b + 2'd1) : {1'b0, !b[0]};
    endfunction

    // =============================================================== reads
    logic [9:0] rd_y;
    logic [10:0] rd_mirrored;
    logic rd_wanted;                       // a line is on its way
    logic kept;                            // rd_line is what is in `line`
    logic [127:0] line;
    logic [27:2] rd_at;
    logic [31:0] rd_raw, register_value;
    wire [1:0] rd_buffer = regs.lfb_mode[7:6];
    wire [1:0] rd_n = rd_buffer == 2'd0 ? front : back;
    always_ff @(posedge clk) register_value <= ask_addr[9:7] == 3'b010 ? stored : '1;

    // ======================================================= state machine
    logic [9:0] fence_number;              // the last one sent
    logic drawn, textured;                 // since the last fence
    logic fence_back;                      // all before the last fence is drawn
    logic written;                         // texels that the core's caches may have as they were
    logic [2:0] settle;                    // clocks until voodoo_state has the last change
    logic [7:0] calm;
    wire mode_t lfb_mode = regs.lfb_mode[8] ? PIPELINE : RAW;
    wire same_mode = mode == lfb_mode && !fill && (lfb_mode == PIPELINE || {raw_color, raw_depth} == {lfb_color, lfb_depth});
    wire start_pixel = head_valid && head.kind == K_LFB && age == 2'd3 && out_room;
    always_comb begin
        take = 1'b0;
        if (head_valid)
            case (head.kind)
                K_PALETTE, K_FOG: take = state == TABLE_LAST && out_room;
                K_TRIANGLE, K_FILL: take = state == RUN && granted;
                K_SWAP: take = state == SWAP && !swap_waits;
                K_LFB: take = (state == RUN && age == 2'd3 && !lfb_any) || (state == PIXEL && px_step == 0 && start_pixel);
                K_TEXTURE: take = state == RUN && granted && (head.chip == 0 || (tx_room && !textured && fence_back));
                default: take = state == RUN;
            endcase
    end
    always_comb begin
        e0 = 1'b0;
        e0_table = 1'b0;
        e0_d = 'x;
        change_pop = 1'b0;
        case (state)
            SYNC, SYNC_END: begin
                e0 = change_valid && out_room;
                e0_d = change_second ? change[31:0] : {4'd1, 12'd1, 8'b0, change[39:32]};
                change_pop = e0 && change_second;
            end
            NCC: begin
                e0 = out_room;
                e0_d = {4'd11, 12'd256, ncc_unit, !ncc_unit, ncc_table, !ncc_table, 12'b0};
            end
            NCC_RUN, NCC_END: begin
                e0 = ncc_valid[2];
                e0_d = ncc_color;
            end
            EMIT: begin
                e0 = out_room;
                e0_table = em_group != 3'd7;
                if (em_kind == 0 && em_i == 0) e0_d = {4'd12, 19'b0, fill, 4'b0, em_groups[2:1], em_groups[4:3]};
                else e0_d = placed;
            end
            PIXEL: begin
                e0 = px_step == 0 ? start_pixel : out_room;
                case (px_step)
                    3'd0: e0_d = {4'd13, 25'b0, lfb_mode == PIPELINE || lfb_depth, lfb_mode == PIPELINE || lfb_color, lfb_two};
                    3'd1: e0_d = px_place;
                    3'd2: e0_d = px_c0;
                    3'd3: e0_d = px_c1;
                    default: e0_d = px_z;
                endcase
            end
            FENCE: begin
                e0 = out_room;
                e0_d = {4'd7, 28'b0};
            end
            FENCE_NUMBER: begin
                e0 = out_room;
                e0_d = 32'(fence_number);
            end
            TABLE: begin
                e0 = out_room;
                if (head.kind == K_FOG) e0_d = {4'd11, 12'd2, 4'd2, 6'b0, 5'(n - 8'h58), 1'b0};
                else e0_d = {4'd11, 12'd1, head.chip[2:1] == 2'b10, head.chip[2:1] == 2'b01, 2'b00, 4'b0, head.data[30:24], !head.addr[2]};
            end
            TABLE_FIRST: begin             // of two fog entries in a register
                e0 = out_room;
                e0_d = {16'b0, head.data[7:0], head.data[15:8]};
            end
            TABLE_LAST: begin
                e0 = out_room;
                if (head.kind == K_FOG) e0_d = {16'b0, head.data[23:16], head.data[31:24]};
                else e0_d = {8'hff, head.data[23:0]};
            end
            default: ;
        endcase
    end
    // Values that are not from the FIFO
    logic [9:0] origin_q;
    logic no_texture_q;
    wire idle_now = state == RUN && !head_valid && !waits && !push && waiting == 0;
    assign next_front = turn(front, triple);
    assign next_back = turn(back, triple);
    always_ff @(posedge clk) begin
        automatic logic [GROUPS-1:0] d;
        automatic logic changed, group_done;
        changed = stale != 0;
        d = dirty | stale;
        swapped <= 1'b0;
        answer <= 1'b0;
        if (settle != 0) settle <= settle - 1'b1;
        fence_back <= fence[9:0] == fence_number;
        calm <= idle_now ? calm + 8'(calm != '1) : '0;
        if (take) kept <= 1'b0;
        if (tx_take) written <= 1'b1;
        if (take && head.kind == K_NCC)
            for (int u = 0; u < 2; u++) if (head.chip[1 + u]) ncc_stale[u][n >= 8'hd5] <= 1'b1;
        ncc_valid <= {ncc_valid[1:0], state == NCC_RUN && out_room};
        if (change_valid && e0 && (state == SYNC || state == SYNC_END)) change_second <= !change_second;

        // The screen
        vblank_q <= vblank;
        retrace <= vblank && !vblank_q;
        if (retrace) begin
            if (swap_waits && retraces >= interval) begin
                swap_waits <= 1'b0;
                shown <= front;
                swapped <= 1'b1;
                retraces <= '0;
            end else retraces <= retraces + 8'(retraces != '1);
        end
        display_base <= 24'((COLOR + (shown[1] ? BUFFER_BYTES << 1 : shown[0] ? BUFFER_BYTES : 28'd0)) >> 4);

        case (state)
            RUN: begin
                em_group <= 3'd7;
                {em_kind, em_i, px_step, constant} <= '0;
                sync_group <= '0;
                sync_state <= '0;
                if (head_valid)
                    case (head.kind)
                        K_PALETTE, K_FOG: if (granted) state <= TABLE;
                        K_TRIANGLE: if (granted) begin
                            if (mode != TRIANGLE || fill) changed = 1'b1;
                            if (mode != TRIANGLE || fill) d |= COMBINES | group(G_TARGET);
                            mode <= TRIANGLE;
                            fill <= 1'b0;
                            state <= PREPARE;
                        end
                        K_FILL: if (granted) begin
                            if (!fill || {raw_color, raw_depth} != regs.fbz_mode[9 +: 2]) d |= COMBINES | group(G_TARGET);
                            changed = 1'b1;
                            mode <= RAW;
                            fill <= 1'b1;
                            {raw_depth, raw_color} <= regs.fbz_mode[10:9];
                            state <= CONSTANTS;
                        end
                        K_SWAP: begin
                            after <= SWAP;
                            state <= drawn ? FENCE : FENCE_WAIT;
                        end
                        K_LFB: if (age == 2'd3 && lfb_any && granted) begin
                            if (!same_mode) begin
                                d |= COMBINES | group(G_TARGET);
                                changed = 1'b1;
                                mode <= lfb_mode;
                                fill <= 1'b0;
                                {raw_color, raw_depth} <= {lfb_color, lfb_depth};
                            end
                            state <= same_mode && dirty == 0 && settle == 0 ? PIXEL : PREPARE;
                        end
                        K_TEXTURE: if (granted && head.chip != 0 && textured) begin
                            after <= RUN;
                            state <= FENCE;
                        end
                        default: ;
                    endcase
                else if (idle_now && ask && !answer) begin
                    after <= READ;
                    state <= !ask_frame ? ANSWER : drawn ? FENCE : FENCE_WAIT;
                    answer_data <= register_value;
                end else if (calm == '1 && drawn) begin        // somebody may look at what has been drawn
                    after <= RUN;
                    state <= FENCE;
                end
            end
            CONSTANTS: begin
                constant <= constant + 1'b1;
                if (constant == P_A) state <= PREPARE;
            end
            // Until the bank and the core's registers are there
            PREPARE: if (settle == 0 && !converting && corner_go == 0) state <= CHECK;
            CHECK: begin
                {em_group, em_kind, em_i, px_step} <= {3'd7, 7'b0};
                em_groups <= fill ? 5'b00010 : {use_texture, use_z, use_color, 1'b1};
                sync_group <= '0;
                sync_state <= '0;
                ncc_unit <= !ncc_needed[0];
                ncc_table <= use_bank[!ncc_needed[0]][1];
                ncc_index <= '0;
                if (dirty != 0) state <= SYNC;
                else if (use_texture != 0 && written) state <= WRITES;
                else if (ncc_needed != 0) state <= NCC;
                else state <= mode == TRIANGLE || fill ? EMIT : PIXEL;
            end
            // Texels go to memory by a way of their own
            WRITES: if (!tx_busy && wr_idle) begin
                written <= 1'b0;
                after <= CHECK;
                state <= FENCE;
            end
            SYNC: begin
                group_done = !dirty[sync_group] || (sync_go && sync_state + 6'd1 == first(sync_group + 4'd1));
                if (sync_go) sync_state <= sync_state + 1'b1;
                if (group_done) begin
                    d[sync_group] = 1'b0;
                    sync_group <= sync_group + 1'b1;
                    sync_state <= first(sync_group + 4'd1);
                    if (sync_group == 4'(GROUPS - 1)) state <= SYNC_END;
                end
            end
            SYNC_END: if (sync_done && sync_valid == 0) state <= CHECK;
            NCC: if (out_room) state <= NCC_RUN;
            NCC_RUN: if (out_room) begin
                ncc_index <= ncc_index + 1'b1;
                if (ncc_index[7:0] == '1) state <= NCC_END;
            end
            NCC_END: begin
                ncc_stale[ncc_unit][ncc_table] <= 1'b0;
                settle <= 3'd3;
                if (ncc_valid == 0) state <= PREPARE;
            end
            EMIT: if (out_room) begin
                em_i <= em_i + 1'b1;
                if (em_group == 3'd7) begin
                    if (em_i == 2'd3) em_group <= 3'd0;
                end else if (em_last_i) begin
                    em_i <= '0;
                    em_kind <= em_kind == 2'd2 ? 2'd0 : em_kind + 1'b1;
                    if (em_kind == 2'd2) em_group <= em_next;
                end
                if (em_end) begin
                    drawn <= 1'b1;
                    if (em_groups[4:3] != 0) textured <= 1'b1;
                    state <= RUN;
                end
            end
            PIXEL: if (e0) begin
                drawn <= 1'b1;
                if (px_step == 0) begin
                    px_two <= lfb_two;
                    px_color <= lfb_mode == PIPELINE || lfb_color;
                    px_depth <= lfb_mode == PIPELINE || lfb_depth;
                    px_place <= {6'b0, lfb_y, 6'b0, lfb_x};
                    {px_c1, px_c0} <= lfb_colors;
                    px_z <= lfb_depths;
                end
                case (px_step)
                    3'd0: px_step <= 3'd1;
                    3'd1: px_step <= px_color ? 3'd2 : 3'd4;
                    3'd2: px_step <= px_two ? 3'd3 : 3'd4;
                    default: px_step <= 3'd4;
                endcase
                if (px_step == 3'd4 || (!px_depth && (px_step == 3'd3 || (px_step == 3'd2 && !px_two)))) state <= RUN;
            end
            FENCE: if (out_room) begin
                fence_number <= fence_number + 1'b1;
                {drawn, textured} <= '0;
                state <= FENCE_NUMBER;
            end
            FENCE_NUMBER: if (out_room) state <= after == CHECK ? CHECK : after == RUN && !head_valid ? RUN : FENCE_WAIT;
            FENCE_WAIT: if (fence[9:0] == fence_number) state <= after;
            SWAP: if (take) begin
                front <= next_front;
                back <= next_back;
                d |= group(G_TARGET);
                changed = 1'b1;
                if (head.data[0]) begin
                    swap_waits <= 1'b1;
                    interval <= head.data[8:1];
                    state <= triple ? RUN : SWAP_WAIT;
                end else begin
                    shown <= next_front;
                    retraces <= '0;
                    swapped <= 1'b1;
                    state <= RUN;
                end
            end
            SWAP_WAIT: if (!swap_waits) state <= RUN;
            TABLE: if (out_room) state <= head.kind == K_FOG ? TABLE_FIRST : TABLE_LAST;
            TABLE_FIRST: if (out_room) state <= TABLE_LAST;
            TABLE_LAST: if (take) state <= RUN;
            READ: begin
                rd_mirrored <= {1'b0, origin} - {1'b0, ask_addr[20:11]};
                rd_y <= ask_addr[20:11];
                state <= READ_2;
            end
            READ_2: begin
                if (regs.lfb_mode[13]) rd_y <= rd_mirrored[9:0];
                answer_data <= '1;
                state <= regs.lfb_mode[13] && rd_mirrored[10] ? ANSWER : READ_3;
            end
            READ_3: begin
                if (rd_buffer == 2'd2) rd_at <= DEPTH[27:2] + 26'({rd_y[9:2], ask_addr[10:4], rd_y[1], ask_addr[3:2], rd_y[0], 1'b0});
                else rd_at <= COLOR[27:2] + (rd_n[1] ? 26'(BUFFER_BYTES >> 1) : rd_n[0] ? 26'(BUFFER_BYTES[27:2]) : 26'd0) + 26'({rd_y, ask_addr[10:2]});
                state <= READ_WAIT;
            end
            READ_WAIT: begin
                if (kept && rd_line == rd_at[27:4]) begin
                    answer_data <= rd_raw;
                    if (px_step == 3'd1) state <= ANSWER;
                    px_step <= 3'd1;
                end else if (!rd_wanted) begin
                    rd_line <= rd_at[27:4];
                    rd_valid <= 1'b1;
                    rd_wanted <= 1'b1;
                    kept <= 1'b0;
                end
            end
            ANSWER: begin
                answer <= 1'b1;
                state <= RUN;
            end
            default: state <= RUN;
        endcase
        if (rd_valid && rd_ready) rd_valid <= 1'b0;
        if (rd_reply) begin
            line <= rd_data;
            kept <= 1'b1;
            rd_wanted <= 1'b0;
        end
        begin
            automatic logic [31:0] v;
            automatic logic [1:0][31:0] z;
            z = line[64*rd_at[3] +: 64];
            v = rd_buffer == 2'd2 ? {z[1][23:8], z[0][23:8]} : line[32*rd_at[3:2] +: 32];
            if (regs.lfb_mode[15]) v = {v[15:0], v[31:16]};
            if (regs.lfb_mode[16]) v = {v[7:0], v[15:8], v[23:16], v[31:24]};
            rd_raw <= v;
        end

        origin_q <= origin;
        no_texture_q <= no_texture;
        if (origin_q != origin || no_texture_q != no_texture) begin
            changed = 1'b1;
            d = ALL;
        end
        if (buffers_reset) begin
            {front, back, shown, swap_waits} <= {2'd0, 2'd1, 2'd0, 1'b0};
            changed = 1'b1;
            d |= group(G_TARGET);
        end
        if (fresh) begin
            d = ALL;
            ncc_stale <= '1;
            fence_number <= '0;
            {written, drawn, textured, kept} <= '0;
        end
        if (changed) settle <= '1;
        dirty <= d;
        busy <= state != RUN || head_valid || converting || out_valid || e1 || e2 || tx_busy || !core_idle;
        want <= (head_valid && head.core) || state != RUN || drawn || textured || out_valid || e1 || e2 || tx_busy;
        if (reset) begin
            state <= RUN;
            {front, back, shown, swap_waits} <= {2'd0, 2'd1, 2'd0, 1'b0};
            {mode, fill, raw_color, raw_depth} <= '0;
            dirty <= ALL;
            ncc_stale <= '1;
            {settle, calm, answer, kept, written, drawn, textured, fence_number, rd_valid, rd_wanted, change_second, ncc_valid, retraces, interval, want} <= '0;
        end
    end

    // =========================================================== counters
    logic take_q, stuck, out_room_q, deep;
    kind_t kind_q;
    always_ff @(posedge clk) begin
        take_q <= take;
        kind_q <= head.kind;
        stuck <= head_valid && !take && state == RUN;
        out_room_q <= out_room;
        deep <= spill_valid && spill_ready;
        events <= {
            // 21 swaps wait for the retrace, 20 retraces, 19 lines of the queue that go to DDR3
            swap_waits, retrace, deep,
            // 18 the core has nothing to do, but there are writes; 17 all is done
            core_idle && (head_valid || waits), core_idle && idle_now,
            // Clocks, one of these or none: 16 reads of the frame buffer and registers, 15 a swap, 14 fences, 13 pixels from the CPU, 12 palettes and fog,
            // 11 triangles go out, 10 settings go out
            state inside {READ, READ_2, READ_3, READ_WAIT, ANSWER}, state inside {SWAP, SWAP_WAIT}, state inside {WRITES, FENCE, FENCE_NUMBER, FENCE_WAIT}, state == PIXEL,
            state inside {TABLE, TABLE_FIRST, TABLE_LAST}, state == EMIT, state inside {PREPARE, CHECK, CONSTANTS, SYNC, SYNC_END, NCC, NCC_RUN, NCC_END},
            // 9 a write at the head has to wait although nothing is under way; 8 the core takes no more commands
            stuck, !out_room_q,
            // 7 writes are waiting
            head_valid || waits,
            // Writes done: 6 registers, 5 texels, 4 pixels, 3 swaps, 2 fills, 1 triangles. 0 there is work
            take_q && kind_q inside {K_PARAMETER, K_VERTEX, K_MODE, K_NCC, K_PALETTE, K_FOG, K_NONE}, take_q && kind_q == K_TEXTURE, take_q && kind_q == K_LFB,
            take_q && kind_q == K_SWAP, take_q && kind_q == K_FILL, take_q && kind_q == K_TRIANGLE, !idle_now
        };
    end
endmodule
