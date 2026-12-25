// The core with the DDR3 controller of the board, for measurements. The
// controller runs without its PHY, whose delay is added to the replies, and
// carries no data: g3d_perf.cpp keeps the memory and answers in order.
module g3d_perf #(
    parameter int PHY = 12                 // clocks: SERDES, chip and arbiter, both ways
) (
    input  wire clk, reset,
    output logic ready,
    input  wire cmd_valid,
    input  wire [31:0] cmd_data,
    output wire cmd_ready,
    output wire [31:0] fence,
    output wire idle,
    output wire taken, ack, mem_we,
    output wire [27:4] mem_addr,
    output wire [15:0] mem_sel,
    output wire [127:0] mem_wdata,
    input  wire [127:0] mem_rdata,
    input  wire count, report              // counts events; prints them
);
    wire cyc, stb, stall, core_ack, ddr_ack;
    wire [15:0] busy_units;
    g3d core (
        .clk, .reset(reset || !ready), .cmd_valid, .cmd_data, .cmd_ready, .fence, .idle, .busy_units,
        .mem_cyc(cyc), .mem_stb(stb), .mem_we, .mem_addr, .mem_sel, .mem_wdata, .mem_stall(stall || !ready), .mem_ack(core_ack), .mem_rdata
    );
    logic [PHY-1:0] late;
    always_ff @(posedge clk) late <= reset || !ready ? '0 : {late[PHY-2:0], ddr_ack};
    assign core_ack = late[PHY-1];
    assign ack = core_ack;
    assign taken = stb && !stall && ready;
    ddr3_controller #(.CONTROLLER_CLK_PERIOD(10_000), .DDR3_CLK_PERIOD(2_500), .ROW_BITS(14), .COL_BITS(10), .BA_BITS(3),
        .DQ_BITS(8), .LANES(2), .AUX_WIDTH(4), .SDRAM_CAPACITY(3), .ODELAY_SUPPORTED(1), .BIST_MODE(0), .MICRON_SIM(1), .SPEED_BIN(3)) c (
        .i_controller_clk(clk), .i_rst_n(!reset), .i_wb_cyc(1'b1), .i_wb_stb(stb && ready), .i_wb_we(mem_we), .i_probe(1'b0), .i_probe_addr('0),
        .i_wb_addr(mem_addr), .i_wb_data('0), .i_wb_sel('1), .i_aux('0), .o_wb_stall(stall), .o_wb_ack(ddr_ack), .o_aux(),
        .i_wb2_cyc(1'b0), .i_wb2_stb(1'b0), .i_wb2_we(1'b0), .i_wb2_addr('0), .i_wb2_sel('0), .i_wb2_data('0),
        .raw_data('0), .i_phy_iserdes_dqs('0), .i_phy_iserdes_bitslip_reference('0), .i_phy_idelayctrl_rdy(1'b1), .i_user_self_refresh(1'b0));
    // The calibration needs the chip: skipped
    int n = 0;
    always @(negedge clk) begin
        if (reset) n <= 0; else n <= n + 1;
        if (n == 21000) begin
            c.state_calibrate = 23;
            c.initial_calibration_done = 1;
            c.final_calibration_done = 1;
        end
        ready <= n > 21100;
    end

    // Where it waits, in percent of the clocks
    localparam int E = 58;
    int clocks, ev[E];
    string name[E] = '{"cmd starved", "vertex engine issues", "tri queue empty", "tri waits vertex", "setup waits", "raster queue empty", "raster waits", "tiles empty",
                       "tiles wait", "z miss waits", "z issues", "quad waits", "colour tag waits", "cquad waits", "tex room waits", "side waits texel",
                       "side empty", "combine", "pixel waits", "pixel out", "mem read", "mem write", "mem stalled", "mem idle", "rd cp", "rd vtx", "rd z", "rd c", "rd t0", "rd t1", "wr z", "wr c",
                       "z miss queue empty", "z asks", "z waits lines", "z waits leaving", "z jobs empty", "z victim waits", "z victim late", "z victim buffers",
                       "z fill waits lines", "z fill empty", "z filler full", "z compress", "z pack waits", "z tile queue full", "z miss queue full", "z conflict",
                       "t part waits", "t parts full", "t miss room", "t order empty", "t line room", "t read waits", "t block in use", "t unpack", "t parts", "t samples empty"};
    `define T core.texture[0].tmu
    wire [E-1:0] e = {
        !`T.sample_valid, `T.a10_go, `T.d_valid, `T.l_full && !`T.l_through, `T.rd_valid && !`T.rd_ready, `T.order_valid && `T.line_room < 7'(`T.m_lines), !`T.order_valid,
        `T.a10_valid && !(&(`T.hit | ~`T.on10 | `T.miss_room)), `T.parts_full, `T.parts_valid && !`T.part_go,
        core.depth.mq_valid && core.depth.conflict, core.depth.mq_full, core.depth.tq_full, core.depth.pack_busy && !core.depth.wr_ready, core.depth.c0_go,
        core.depth.d_valid && !core.depth.d_room, !core.depth.fq_valid, core.depth.fq_valid && !core.depth.line_valid,
        core.depth.v_decide && core.depth.must_write && core.depth.buffers_free == 0, core.depth.vs == 1 && !core.depth.v_decide,
        core.depth.jq_valid && core.depth.vs == 0 && core.depth.jq.victim && !core.depth.v_through, !core.depth.jq_valid,
        core.depth.ms == 3 && core.depth.mq.victim && core.depth.leaving[core.depth.leave_in], core.depth.ms == 3 && core.depth.line_room < 6'(core.depth.m_lines),
        core.depth.m_ask, !core.depth.mq_valid,
        core.memory.wq_pop[1], core.memory.wq_pop[0], core.memory.send_read && core.memory.who == g3d_pkg::RD_T0 + 1, core.memory.send_read && core.memory.who == g3d_pkg::RD_T0,
        core.memory.send_read && core.memory.who == g3d_pkg::RD_C, core.memory.send_read && core.memory.who == g3d_pkg::RD_Z,
        core.memory.send_read && core.memory.who == g3d_pkg::RD_VTX, core.memory.send_read && core.memory.who == g3d_pkg::RD_CP,
        !stb, stb && stall, taken && mem_we, taken && !mem_we,
        core.pixel_valid && core.pixel_ready, core.pixel_valid && !core.pixel_ready, core.combine, !core.side_valid, core.side_valid && !core.combine,
        core.interpolate.quad_valid && !(&core.tex_room), core.cquad_valid && !core.cquad_ready, core.colour.c2_valid && !core.colour.c2_go,
        core.quad_valid && !core.quad_ready, core.depth.issue, core.depth.tq_valid && !core.depth.tile_there, core.tile_valid && !core.tile_ready, !core.tile_valid,
        core.raster_valid && !core.raster_ready, !core.raster_valid, core.job_valid && !core.job_ready,
        core.primitives.q_tri && !core.primitives.t0_ready && core.primitives.state == 0, !core.primitives.q_valid, core.engine.v[1], !cmd_valid
    };
    always_ff @(posedge clk) begin
        if (!count) begin
            clocks <= 0;
            for (int i = 0; i < E; i++) ev[i] <= 0;
        end else begin
            clocks <= clocks + 1;
            for (int i = 0; i < E; i++) ev[i] <= ev[i] + 32'(e[i]);
        end
        if (report) for (int i = 0; i < E; i++) if (ev[i] != 0) $write("%s %0d%%%s", name[i], ev[i] * 100 / clocks, i == E - 1 ? "\n" : i % 8 == 7 ? "\n    " : ", ");
        if (report) $write("\n");
    end
endmodule
