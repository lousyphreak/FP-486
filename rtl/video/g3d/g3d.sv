// G3D: a 3D pipeline in the manner of the first GeForce cards. Vertices go
// in, pixels come out: programmable transform and lighting, clipping,
// triangle setup, and four pixels a clock with two textures each, register
// combiners, depth, stencil and blending. README.md has the programming
// model, sim/g3d_model.cpp the exact results.
//
//   commands > indices > vertices > vertex engine > clipper > setup > raster
//   > depth > colour tags > interpolation > textures > combiners > blending
//
// Without FULL there is only what the Voodoo Graphics (../voodoo) uses:
// triangles with gradients and pixels, 16 bits of colour and of depth, and
// the Voodoo's textures and combiner settings. What is missing are vertices,
// lists, clears, Hi-Z and stencil, all other formats and modes, and with one
// of the two texture units also the third combiner stage.
module g3d #(
    parameter bit FULL = 1,
    parameter int UNITS = 2,               // texture units
    parameter int STORE_BITS = 15          // log2 of the depth tiles with fast clear, compression and Hi-Z
) (
    input  wire clk, reset,
    // The command stream
    input  wire cmd_valid,
    input  wire [31:0] cmd_data,
    output wire cmd_ready,
    output wire [31:0] fence,
    output wire idle,
    output logic [15:0] busy_units,
    output logic [g3d_pkg::EVENTS-1:0] events,     // for g3d_counters, see g3d_pkg
    // Memory: 16-byte lines, pipelined Wishbone
    output wire mem_cyc, mem_stb, mem_we,
    output wire [27:4] mem_addr,
    output wire [15:0] mem_sel,
    output wire [127:0] mem_wdata,
    input  wire mem_stall, mem_ack,
    input  wire [127:0] mem_rdata
);
    import g3d_pkg::*;
    wire [READERS-1:0] rd_valid, rd_ready, rsp_valid;
    wire [READERS-1:0][27:4] rd_line;
    wire [READERS-1:0][4:0] rd_count;
    wire [READERS-1:0][127:0] rsp_data;
    wire [WRITERS-1:0] wr_valid, wr_ready, wr_marked, wr_empty;
    wire wr_urgent;
    wire write_t [WRITERS-1:0] wr;
    wire mem_idle;
    g3d_mem #(.READ(FULL ? 6'h3f : UNITS == 2 ? 6'h3c : 6'h34), .WRITE(FULL ? 3'h7 : 3'h3)) memory (
        .clk, .reset, .rd_valid, .rd_ready, .rd_line, .rd_count, .rsp_valid, .rsp_data, .wr_valid, .wr_ready, .wr, .wr_marked, .wr_empty, .wr_urgent,
        .mem_cyc, .mem_stb, .mem_we, .mem_addr, .mem_sel, .mem_wdata, .mem_stall, .mem_ack, .mem_rdata, .idle(mem_idle)
    );

    // =========================================================== vertices
    wire state_valid, state_ready;
    wire [SAW-1:0] state_addr;
    wire [31:0] state_data;
    wire draw_valid, draw_immediate, draw_indexed, draw_last_vertex, draw_busy;
    wire [1:0] draw_prim;
    wire [23:0] draw_count;
    wire [19:0] draw_first;
    wire index_valid, index_pop, vertex_valid, vertex_pop;
    wire [15:0] index_data;
    wire [31:0] vertex_data;
    wire [VERW-1:0] version, tri_version, tri_left_version, clip_version, start_version;
    wire [VERS-1:0] version_used;
    wire vtx_t [VERS-1:0] vtx;
    wire [8:0] clip_pc;
    wire tri_left;
    wire fetch_idle, vs_idle, cp_idle, prim_idle;
    wire ucode_we, const_we;
    wire [8:0] ucode_addr;
    wire [64:0] ucode_data;
    wire [VERW+7:0] const_addr;
    wire [127:0] const_data;
    wire grad_valid, grad_ready, grad_last, grad_idle, grad_free;
    wire [31:0] grad_word;
    wire prim_quiet;                       // the clipper may still want its program
    wire tri_valid, tri_ready, tri_grad, tri_rect, alloc_valid, slots_released, vs_done;
    wire fetch_tri_valid, fetch_released, fetch_done;
    wire [4*SLOTW-1:0] fetch_tri_slots;
    wire [SLOTW-1:0] vs_done_slot;
    wire [4*SLOTW-1:0] tri_slots;
    wire [SLOTW-1:0] alloc_slot;
    wire clip_valid, clip_take, clip_data_valid, clip_data_second, clip_data_last, clip_data_ready;
    wire [SLOTW-1:0] clip_slot;
    wire [2:0] clip_plane, clip_data_reg;
    wire [127:0] clip_data;
    wire free_valid, free_take, tmp_we, tmp_ready, vs_start, vs_start_ready;
    wire [THW-1:0] free_thread, in_thread, start_thread;
    wire [SLOTW-1:0] start_slot;
    wire [3:0] in_we;
    wire [2:0] in_reg, start_rel;
    wire [3:0][31:0] in_data;
    wire [8:0] start_pc;
    wire [5:0] start_present;
    wire vs_valid;
    wire [SLOTW-1:0] vs_slot;
    wire [2:0] vs_reg;
    wire [3:0] vs_mask;
    wire [3:0][31:0] vs_data;
    wire eng_valid, eng_done;
    wire [SLOTW-1:0] eng_slot, eng_done_slot;
    wire [2:0] eng_reg;
    wire [3:0] eng_mask;
    wire [3:0][31:0] eng_data;
    if (FULL) begin : vertices
        g3d_cp commands (
            .clk, .reset, .host_valid(cmd_valid), .host_data(cmd_data), .host_pop(cmd_ready),
            .rd_valid(rd_valid[RD_CP]), .rd_ready(rd_ready[RD_CP]), .rd_line(rd_line[RD_CP]), .rd_count(rd_count[RD_CP]),
            .rsp_valid(rsp_valid[RD_CP]), .rsp_data(rsp_data[RD_CP]),
            .state_valid, .state_addr, .state_data, .state_ready,
            .draw_valid, .draw_prim, .draw_immediate, .draw_indexed, .draw_count, .draw_first, .draw_last_vertex, .draw_busy,
            .index_valid, .index_data, .index_pop, .vertex_valid, .vertex_data, .vertex_pop,
            .version, .version_used, .vtx, .clip_pc, .fetch_idle, .vs_idle(vs_idle && prim_quiet),
            .ucode_we, .ucode_addr, .ucode_data, .const_we, .const_addr, .const_data,
            .grad_valid, .grad_word, .grad_ready, .grad_last, .grad_idle, .grad_free, .idle(cp_idle)
        );
        g3d_vfetch fetch (
            .clk, .reset, .draw_valid, .draw_prim, .draw_immediate, .draw_indexed, .draw_count, .draw_first, .draw_last_vertex, .draw_busy,
            .index_valid, .index_data, .index_pop, .vertex_valid, .vertex_data, .vertex_pop,
            .draw_version(version), .vtx, .clip_pc, .version_used, .idle(fetch_idle),
            .tri_valid(fetch_tri_valid), .tri_slots(fetch_tri_slots), .tri_version, .tri_left, .tri_left_version, .tri_ready, .vs_done(fetch_done), .vs_done_slot, .tri_consumed(fetch_released), .alloc_valid, .alloc_slot,
            .rd_valid(rd_valid[RD_VTX]), .rd_ready(rd_ready[RD_VTX]), .rd_line(rd_line[RD_VTX]), .rd_count(rd_count[RD_VTX]),
            .rsp_valid(rsp_valid[RD_VTX]), .rsp_data(rsp_data[RD_VTX]),
            .clip_valid, .clip_take, .clip_slot, .clip_plane, .clip_version, .clip_data_valid, .clip_data_second, .clip_data_last, .clip_data_reg, .clip_data,
            .clip_data_ready, .free_valid, .free_thread, .free_take, .in_we, .in_thread, .in_reg, .in_data, .tmp_we, .tmp_ready,
            .start(vs_start), .start_ready(vs_start_ready), .start_thread, .start_pc, .start_rel, .start_slot, .start_present, .start_version
        );
        g3d_vs engine (
            .clk, .reset, .ucode_we, .ucode_addr, .ucode_data, .const_we, .const_addr, .const_data, .free_valid, .free_thread, .free_take,
            .in_we, .in_thread, .in_reg, .in_data, .tmp_we, .tmp_ready, .tmp_reg(in_reg), .start(vs_start), .start_ready(vs_start_ready),
            .start_thread, .start_pc, .start_rel, .start_slot, .start_present, .start_version,
            .out_valid(eng_valid), .out_slot(eng_slot), .out_reg(eng_reg), .out_mask(eng_mask), .out_data(eng_data), .done(eng_done),
            .done_slot(eng_done_slot), .idle(vs_idle)
        );
    end else begin : no_vertices
        g3d_commands commands (
            .clk, .reset, .host_valid(cmd_valid), .host_data(cmd_data), .host_pop(cmd_ready), .state_valid, .state_addr, .state_data, .state_ready,
            .grad_valid, .grad_ready, .grad_last, .grad_idle, .idle(cp_idle)
        );
        assign grad_word = cmd_data;
        assign {draw_valid, draw_busy, vs_start, vs_start_ready} = '0;
        assign {eng_valid, eng_slot, eng_reg, eng_mask, eng_data, eng_done, eng_done_slot} = '0;
        assign {fetch_tri_valid, fetch_tri_slots, tri_version, alloc_valid, alloc_slot, clip_take, clip_data_ready} = '0;
        assign {vs_idle, fetch_idle} = '1;
        assign {rd_valid[RD_CP], rd_line[RD_CP], rd_count[RD_CP], rd_valid[RD_VTX], rd_line[RD_VTX], rd_count[RD_VTX]} = '0;
    end
    // Triangles with gradients, beside the vertices
    g3d_grad gradients (
        .clk, .reset, .word_valid(grad_valid), .word(grad_word), .word_ready(grad_ready), .word_last(grad_last), .idle(grad_idle), .free(grad_free),
        .quiet(vs_idle && prim_quiet && fetch_idle && !draw_busy && !draw_valid),
        .eng_valid, .eng_slot, .eng_reg, .eng_mask, .eng_data, .eng_done, .eng_done_slot,
        .vs_valid, .vs_slot, .vs_reg, .vs_mask, .vs_data, .vs_done, .fetch_done, .vs_done_slot,
        .fetch_tri_valid, .fetch_tri_slots, .tri_valid, .tri_slots, .tri_grad, .tri_rect, .tri_ready, .slots_released, .fetch_released
    );

    // ========================================================== triangles
    wire ctx_we, ctx_free;
    wire [CTXW-1:0] ctx_id;
    wire ctx_t ctx;
    wire sctx_t sctx;
    wire vb_take, job_valid, job_ready;
    wire [SLOTW-1:0] vb_slot;
    wire [2:0] vb_reg;
    wire [127:0] vb_data;
    wire sjob_t job;
    wire flush_start, texture_invalidate, clear_start, clear_done, fog_we;
    wire [1:0] palette_we;
    wire z_flushed, color_flushed;
    logic z_flush_seen, color_flush_seen;
    wire [3:0] clear_what;
    wire [31:0] clear_from, clear_to, clear_color, clear_z, palette_data;
    wire [9:0] palette_addr;
    g3d_prim #(.FULL(FULL), .UNITS(UNITS)) primitives (
        .clk, .reset, .state_valid, .state_addr, .state_data, .state_ready, .tri_valid, .tri_slots, .tri_grad, .tri_rect, .tri_version, .tri_left, .tri_left_version, .tri_ready, .alloc_valid, .alloc_slot,
        .vs_valid, .vs_slot, .vs_reg, .vs_mask, .vs_data, .vs_done, .vs_done_slot,
        .clip_valid, .clip_take, .clip_slot, .clip_plane, .clip_version, .clip_data_valid, .clip_data_second, .clip_data_last, .clip_data_reg, .clip_data,
        .clip_data_ready, .vb_take, .vb_slot, .vb_reg, .vb_data, .ctx_we, .ctx_id, .ctx, .sctx, .ctx_free,
        .job_valid, .job, .job_ready, .slots_released,
        .flush_start, .flush_done(z_flush_seen && color_flush_seen), .texture_invalidate, .clear_start, .clear_what, .clear_from, .clear_to, .clear_color,
        .clear_z, .clear_done, .palette_we, .fog_we, .palette_addr, .palette_data, .fence, .idle(prim_idle), .quiet(prim_quiet)
    );
    always_ff @(posedge clk)
        if (reset || flush_start) {z_flush_seen, color_flush_seen} <= '0;
        else {z_flush_seen, color_flush_seen} <= {z_flush_seen || z_flushed, color_flush_seen || color_flushed};

    // For the units behind the depth test, a clock later: the tables are
    // everywhere, and the first quad comes much later still.
    logic pctx_we;
    logic [CTXW-1:0] pctx_id;
    wire ctx_t pctx = ctx;                 // (still the same)
    always_ff @(posedge clk) begin
        pctx_we <= ctx_we && !reset;
        pctx_id <= ctx_id;
    end

    wire plane_we_a, plane_we_b, plane_steep, tri_free, raster_valid, raster_ready, setup_idle, raster_idle;
    wire [TRIW-1:0] plane_tri;
    wire [3:0] plane_pair;
    wire plane_t plane_a, plane_b;
    wire [7:0] plane_exp;
    wire rjob_t raster_job;
    g3d_setup #(.FULL(FULL), .UNITS(UNITS)) setup (
        .clk, .reset, .job_valid, .job, .job_ready, .slots_released, .ctx_we, .ctx_id, .ctx_data(sctx),
        .vs_valid, .vs_slot, .vs_reg, .vs_mask, .vs_data, .vb_take, .vb_slot, .vb_reg, .vb_data,
        .plane_we_a, .plane_we_b, .plane_tri, .plane_pair, .plane_a, .plane_b, .plane_exp, .plane_steep, .tri_free,
        .raster_valid, .raster(raster_job), .raster_ready, .idle(setup_idle)
    );
    wire tile_valid, tile_ready;
    wire tile_t tile;
    g3d_raster raster (.clk, .reset, .job_valid(raster_valid), .job(raster_job), .job_ready(raster_ready), .tile_valid, .tile, .tile_ready, .idle(raster_idle));

    // ============================================================= pixels
    wire quad_valid, quad_ready, late_valid, z_idle;
    wire quad_t quad;
    wire [3:0] late_mask;
    wire tile_kept, z_looked, z_missed, tested, color_looked, color_missed;
    wire [1:0] tex_looked, tex_missed;
    wire [3:0] tested_cov;
    wire store_we;
    wire [17:0] store_index;
    wire [15:0] store_data;
    wire [31:0] clear_value;
    zstate_t z_state;                      // of the surfaces: valid when clears and expansions come
    surface_t surface;
    assign z_state = ctx.z;
    assign surface = ctx.r.surface;
    wire [11:0] x1_up = 12'(clear_to[11:0]) + 12'd7, y1_up = 12'(clear_to[27:16]) + 12'd3;
    g3d_z #(.FULL(FULL), .STORE_BITS(STORE_BITS)) depth (
        .clk, .reset, .tile_valid, .tile, .tile_ready, .plane_we(plane_we_a && plane_pair == P_ZW), .plane_tri, .plane(plane_a), .plane_steep,
        .ctx_we, .ctx_id, .ctx(ctx.z), .quad_valid, .quad, .quad_ready, .late_valid, .late_mask,
        .flush_start, .flush_expand(clear_what[3]), .expand_x0(clear_from[11:3]), .expand_x1(x1_up[11:3]), .expand_y0(clear_from[27:18]),
        .expand_y1(y1_up[11:2]), .expand_ctx(z_state), .flush_done(z_flushed),
        .store_we, .store_addr(store_index[STORE_BITS-1:0]), .store_data, .clear_value,
        .rd_valid(rd_valid[RD_Z]), .rd_ready(rd_ready[RD_Z]), .rd_line(rd_line[RD_Z]), .rd_count(rd_count[RD_Z]), .rsp_valid(rsp_valid[RD_Z]), .rsp_data(rsp_data[RD_Z]),
        .wr_valid(wr_valid[0]), .wr_ready(wr_ready[0]), .wr_line(wr[0].line), .wr_sel(wr[0].sel), .wr_data(wr[0].data), .wr_mark(wr[0].mark),
        .wr_marked(wr_marked[0]), .tile_kept, .looked_up(z_looked), .missed(z_missed), .tested, .tested_cov, .idle(z_idle)
    );
    if (FULL) begin : clears
        g3d_clear clear (
            .clk, .reset, .start(clear_start), .what(clear_what[2:0]), .from(clear_from), .to(clear_to), .color(clear_color), .z(clear_z),
            .surface, .zs(z_state), .done(clear_done), .clear_value, .store_we, .store_index, .store_data,
            .wr_valid(wr_valid[2]), .wr_ready(wr_ready[2]), .wr(wr[2]), .wr_empty(wr_empty[2]), .wr_urgent
        );
    end else begin : no_clears
        assign {clear_done, clear_value, store_we, store_index, store_data, wr_valid[2], wr[2], wr_urgent} = '0;
    end
    wire cquad_valid, cquad_ready, pixel_valid, pixel_ready, color_idle;
    wire cquad_t cquad;
    wire pixel_t pixel;
    g3d_color #(.FULL(FULL)) colour (
        .clk, .reset, .quad_valid, .quad, .quad_ready, .cquad_valid, .cquad, .cquad_ready, .pixel_valid, .pixel, .pixel_ready,
        .ctx_we(pctx_we), .ctx_id(pctx_id), .ctx(pctx.r), .ctx_free, .late_valid, .late_mask, .flush_start, .flush_done(color_flushed),
        .rd_valid(rd_valid[RD_C]), .rd_ready(rd_ready[RD_C]), .rd_line(rd_line[RD_C]), .rd_count(rd_count[RD_C]), .rsp_valid(rsp_valid[RD_C]), .rsp_data(rsp_data[RD_C]),
        .wr_valid(wr_valid[1]), .wr_ready(wr_ready[1]), .wr(wr[1]), .wr_marked(wr_marked[1]), .looked_up(color_looked), .missed(color_missed), .idle(color_idle)
    );

    wire [1:0] tex_valid, tex_room, tex_accept, texel_valid, tmu_idle;
    logic [1:0] texel_pop;
    wire [CTXW-1:0] tex_ctx;
    wire [3:0] tex_cov;
    wire [1:0][3:0][3:0][25:0] tex_coord;
    wire [3:0][25:0] tex_w;
    wire [1:0][7:0] tex_exp, tex_exp_q;    // of s, t and r; of q
    wire [7:0] tex_exp_w;
    wire [1:0][3:0][31:0] texel;
    wire [1:0][7:0] tex_factor;            // of a quad, for the combiners
    wire side_in_valid, interp_idle;
    wire cquad_t side_in_quad;
    wire [1:0] side_in_tex;
    wire [3:0][7:0][7:0] side_in_color;
    wire [9:0] side_count;
    g3d_interp #(.FULL(FULL), .UNITS(UNITS)) interpolate (
        .clk, .reset, .plane_we_a, .plane_we_b, .plane_tri, .plane_pair, .plane_a, .plane_b, .plane_exp, .ctx_we(pctx_we), .ctx_id(pctx_id), .ctx(pctx), .tri_free,
        .fog_we, .fog_addr(palette_addr[5:0]), .fog_data(palette_data[15:0]), .quad_valid(cquad_valid), .quad(cquad), .quad_ready(cquad_ready),
        .tex_valid, .tex_ctx, .tex_cov, .tex_coord, .tex_w, .tex_exp, .tex_exp_q, .tex_exp_w, .tex_room, .tex_accept,
        .out_valid(side_in_valid), .out_quad(side_in_quad), .out_tex(side_in_tex), .out_color(side_in_color), .out_room(side_count < 10'd490), .idle(interp_idle)
    );
    for (genvar k = 0; k < 2; k++) begin : texture
        if (k < UNITS) begin : unit
            g3d_tmu #(.FULL(FULL), .UNIT(k)) tmu (
                .clk, .reset, .ctx_we(pctx_we), .ctx_id(pctx_id), .ctx(pctx.t[k]), .palette_we(palette_we[k]), .palette_addr, .palette_data, .invalidate(texture_invalidate),
                .in_room(tex_room[k]), .in_accept(tex_accept[k]), .in_valid(tex_valid[k]), .in_ctx(tex_ctx), .in_cov(tex_cov), .in_coord(tex_coord[k]),
                .in_w(tex_w), .in_exp(tex_exp[k]), .in_exp_q(tex_exp_q[k]), .in_exp_w(tex_exp_w), .out_valid(texel_valid[k]), .out_texel(texel[k]), .out_factor(tex_factor[k]), .out_pop(texel_pop[k]),
                .rd_valid(rd_valid[RD_T0 + k]), .rd_ready(rd_ready[RD_T0 + k]), .rd_line(rd_line[RD_T0 + k]), .rd_count(rd_count[RD_T0 + k]),
                .rsp_valid(rsp_valid[RD_T0 + k]), .rsp_data(rsp_data[RD_T0 + k]), .looked_up(tex_looked[k]), .missed(tex_missed[k]), .idle(tmu_idle[k])
            );
        end else begin : no_unit
            assign {tex_room[k], texel_valid[k], texel[k], tex_factor[k], tex_looked[k], tex_missed[k]} = '0;
            assign {rd_valid[RD_T0 + k], rd_line[RD_T0 + k], rd_count[RD_T0 + k]} = '0;
            assign tmu_idle[k] = 1'b1;
        end
    end
    // Colours wait for the texels.
    wire side_valid;
    wire cquad_t side_quad;
    wire [1:0] side_tex;
    wire [3:0][7:0][7:0] side_color;
    wire [6:0] pixel_count;
    logic [6:0] pixels_out;                // in the combiners and the queue behind them
    wire combine_ready;
    wire combine = side_valid && &(texel_valid | ~side_tex) && pixels_out < 7'd64 && combine_ready;
    assign texel_pop = {2{combine}} & side_tex;
    // Without FULL the secondary colour is grey: it is stored once
    localparam int CB = FULL ? 256 : 192;
    logic [CB-1:0] side_in_bits;
    wire [CB-1:0] side_bits;
    if (FULL) begin : colours
        assign side_in_bits = side_in_color;
        assign side_color = side_bits;
    end else for (genvar p = 0; p < 4; p++) begin : colours
        assign side_in_bits[48*p +: 48] = {side_in_color[p][7:6], side_in_color[p][3:0]};
        assign side_color[p] = {side_bits[48*p + 40 +: 8], {3{side_bits[48*p + 32 +: 8]}}, side_bits[48*p +: 32]};
    end
    g3d_bfifo #(.W($bits(cquad_t) + 2 + CB), .DEPTH(512)) side (
        .clk, .reset, .push(side_in_valid), .din({side_in_quad, side_in_tex, side_in_bits}), .pop(combine), .dout({side_quad, side_tex, side_bits}),
        .valid(side_valid), .count(side_count)
    );
    wire combined_valid, combine_idle;
    wire pixel_t combined;
    g3d_combine #(.FULL(FULL), .UNITS(UNITS)) combiners (
        .clk, .reset, .ctx_we(pctx_we), .ctx_id(pctx_id), .ctx(pctx.c), .in_valid(combine), .in_ready(combine_ready), .in_quad(side_quad), .in_color(side_color), .in_texel(texel), .in_factor(tex_factor),
        .out_valid(combined_valid), .out(combined), .idle(combine_idle)
    );
    g3d_fifo #(.W($bits(pixel_t)), .DEPTH(64)) pixels (
        .clk, .reset, .push(combined_valid), .din(combined), .pop(pixel_ready), .dout(pixel), .valid(pixel_valid), .full(), .count(pixel_count)
    );
    always_ff @(posedge clk)
        if (reset) pixels_out <= '0;
        else pixels_out <= pixels_out + 7'(combine) - 7'(pixel_ready);

    assign idle = cp_idle && fetch_idle && prim_idle && mem_idle;
    always_ff @(posedge clk)
        busy_units <= {!mem_idle, pixel_valid, side_valid, !tmu_idle[1], !tmu_idle[0], !interp_idle, cquad_valid, quad_valid, tile_valid, !z_idle, !raster_idle,
                       !setup_idle, !prim_idle, !vs_idle, !fetch_idle, !cp_idle};

    // =========================================================== counters
    // Both sides of every handshake go to registers first, so that measuring
    // adds a flip-flop to its nets and nothing else.
    function automatic logic [2:0] ones(input logic [3:0] m);
        return 3'(m[0]) + 3'(m[1]) + 3'(m[2]) + 3'(m[3]);
    endfunction
    logic [LINKS-1:0] valid_q, ready_q;
    logic side_q, texels_q, combine_q, tex_room_q, cquad_q, tested_q, writes_q, stb_q, stall_q, full_q;
    logic clearing, flushing;
    logic [3:0] cov_q, tested_cov_q, pixels_q;
    logic [WRITERS-1:0] wr_valid_q, wr_ready_q;
    always_ff @(posedge clk) begin
        valid_q <= {pixel_valid, cquad_valid, quad_valid, tile_valid, raster_valid, job_valid, tri_valid, vs_start, cmd_valid};
        ready_q <= {pixel_ready, cquad_ready, quad_ready, tile_ready, raster_ready, job_ready, tri_ready, vs_start_ready, cmd_ready};
        side_q <= side_valid;
        texels_q <= &(texel_valid | ~side_tex);
        combine_q <= combine;
        tex_room_q <= &tex_room;
        cov_q <= cquad.q.cov;
        pixels_q <= pixel.c.q.cov & ~pixel.kill;
        tested_q <= tested;
        tested_cov_q <= tested_cov;
        {wr_valid_q, wr_ready_q} <= {wr_valid, wr_ready};
        {stb_q, stall_q, writes_q, full_q} <= {mem_stb, mem_stall, mem_we, &mem_sel};
        clearing <= !reset && (clear_start || (clearing && !clear_done));
        flushing <= !reset && (flush_start || (flushing && !(z_flush_seen && color_flush_seen)));

        events <= '0;
        for (int i = 0; i < LINKS; i++) begin
            events[EV_LINKS + 2*i] <= valid_q[i] && ready_q[i];
            events[EV_LINKS + 2*i + 1] <= valid_q[i] && !ready_q[i];
        end
        events[EV_BUSY +: BUSY] <= ~{idle, mem_idle, combine_idle, tmu_idle, interp_idle, color_idle, z_idle, raster_idle, setup_idle, prim_idle, vs_idle, fetch_idle,
                                     cp_idle};
        events[EV_VERTICES] <= vs_done;
        events[EV_TILES_KEPT] <= tile_kept;
        events[EV_Z_LOOKUPS +: 2] <= {z_missed, z_looked};
        events[EV_TEX_LOOKUPS +: 4] <= {tex_missed, tex_looked};
        events[EV_C_LOOKUPS +: 2] <= {color_missed, color_looked};
        events[EV_TESTED +: 3] <= tested_q ? ones(tested_cov_q) : '0;
        events[EV_PASSED +: 3] <= valid_q[7] && ready_q[7] ? ones(cov_q) : '0;
        events[EV_DRAWN +: 3] <= valid_q[8] && ready_q[8] ? ones(pixels_q) : '0;
        events[EV_TEX_ROOM] <= valid_q[7] && !tex_room_q;
        events[EV_TEXEL_WAITS] <= side_q && !texels_q;
        events[EV_COMBINE_WAITS] <= side_q && texels_q && !combine_q;
        events[EV_CLEARING] <= clearing;
        events[EV_FLUSHING] <= flushing;
        events[EV_READ +: 5] <= {rsp_valid[RD_C], rsp_valid[RD_Z], rsp_valid[RD_T1:RD_T0], rsp_valid[RD_CP] || rsp_valid[RD_VTX]};
        events[EV_WRITE +: 3] <= wr_valid_q & wr_ready_q;
        events[EV_WRITES_FULL] <= stb_q && !stall_q && writes_q && full_q;
        events[EV_MEM_WAITS] <= stb_q && stall_q;
    end
endmodule
