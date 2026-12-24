module ddr3_ram (
    input  wire         probe,
    input  wire [25:0]  probe_addr,
    input  wire         wb_clk, cmd_clk, ddr_clk, ref_clk, clock_ready,
    input  wire         cyc, stb, we, lock, addr_stable,
    input  wire [27:2]  addr,
    input  wire [3:0]   sel,
    input  wire [31:0]  wdata,
    output wire         stall, ack,
    output wire [31:0]  rdata,
    // See ram_cache: the writes before sync are in DDR3 at sync_done.
    input  wire         sync,
    output wire         sync_done,
    input  wire         video_cyc, video_stb, video_we,
    input  wire [27:4]  video_addr,
    input  wire [15:0]  video_sel,
    input  wire [127:0] video_wdata,
    output wire         video_stall, video_ack,
    output wire [127:0] video_rdata,
    // SC-55 ROM window: cache refills and uploads, one 16-byte line each.
    input  wire         sc55_cyc, sc55_stb, sc55_we,
    input  wire [27:4]  sc55_addr,
    input  wire [15:0]  sc55_sel,
    input  wire [127:0] sc55_wdata,
    output wire         sc55_stall, sc55_ack,
    output wire [127:0] sc55_rdata,
    // The reads of the display.
    input  wire         display_cyc, display_stb, display_urgent,
    input  wire [27:4]  display_addr,
    output wire         display_stall, display_ack,
    output wire [127:0] display_rdata,
    output wire         ddr_stb, ddr_offer, ddr_we, ddr_stall, ddr_ack, ddr_full_write,
    output wire         ddr_reply_we,
    output wire         perf_hit, perf_fill, perf_read_drain, perf_write_drain,
    output wire        ddr3_ck_p, ddr3_ck_n,
    output wire        ddr3_reset_n, ddr3_cke, ddr3_odt,
    output wire        ddr3_ras_n, ddr3_cas_n, ddr3_we_n,
    output wire [13:0] ddr3_addr,
    output wire [2:0]  ddr3_ba,
    output wire [1:0]  ddr3_dm,
    inout  wire [1:0]  ddr3_dqs_p, ddr3_dqs_n,
    inout  wire [15:0] ddr3_dq
);
    wire ddr_cyc, critical;
    wire [31:0] critical_word;
    wire [127:0] aligned;
    wire [1:0] first_half;
    wire [27:4] ddr_addr;
    wire [15:0] ddr_sel;
    wire [127:0] ddr_wdata, ddr_rdata;
    wire [3:0] ddr_ack_aux;
    wire [1:0] ddr_id, ddr_ack_id;
    assign ddr_reply_we = ddr_ack_id[1];
    assign video_rdata = ddr_rdata;
    assign sc55_rdata = ddr_rdata;
    assign display_rdata = ddr_rdata;
    assign ddr_full_write = &ddr_sel;

    ram_cache cache (
        .clk(wb_clk), .reset(!clock_ready),
        .cyc, .stb, .we, .lock, .addr_stable, .addr, .sel, .wdata, .stall, .ack, .rdata,
        .ddr_cyc, .ddr_stb, .ddr_offer, .ddr_we, .ddr_id, .ddr_addr, .ddr_sel, .ddr_wdata,
        .ddr_stall, .ddr_ack, .ddr_ack_id, .ddr_rdata, .first_half, .critical, .critical_word, .aligned,
        .sync, .sync_done, .perf_hit, .perf_fill, .perf_read_drain, .perf_write_drain
    );

    wire controller_cyc, controller_stb, controller_we, controller_stall, controller_ack;
    wire [27:4] controller_addr;
    wire [15:0] controller_sel;
    wire [127:0] controller_wdata;
    wire [3:0] controller_aux;
    ddr_arbiter port (
        .clk(wb_clk), .reset(!clock_ready),
        .ram_cyc(ddr_cyc), .ram_stb(ddr_stb), .ram_offer(ddr_offer), .ram_lock(cyc && lock),
        .ram_we(ddr_we), .ram_id(ddr_id), .ram_addr(ddr_addr), .ram_sel(ddr_sel), .ram_wdata(ddr_wdata),
        .ram_stall(ddr_stall), .ram_ack(ddr_ack), .ram_ack_id(ddr_ack_id),
        .video_cyc, .video_stb, .video_we, .video_addr, .video_sel, .video_wdata,
        .video_stall, .video_ack,
        .sc55_cyc, .sc55_stb, .sc55_we, .sc55_addr, .sc55_sel, .sc55_wdata,
        .sc55_stall, .sc55_ack,
        .display_cyc, .display_stb, .display_urgent, .display_addr, .display_stall, .display_ack,
        .ctl_cyc(controller_cyc), .ctl_stb(controller_stb), .ctl_we(controller_we),
        .ctl_addr(controller_addr), .ctl_sel(controller_sel), .ctl_wdata(controller_wdata),
        .ctl_aux(controller_aux), .ctl_stall(controller_stall), .ctl_ack(controller_ack),
        .ctl_ack_aux(ddr_ack_aux)
    );

    ddr3_top #(
        .CONTROLLER_CLK_PERIOD(10_000), .DDR3_CLK_PERIOD(2_500),
        .ROW_BITS(14), .COL_BITS(10), .BA_BITS(3), .BYTE_LANES(2),
        .SDRAM_CAPACITY(3), .ODELAY_SUPPORTED(1), .BIST_MODE(0)
    ) memory (
        .i_cmd_clk(cmd_clk), .o_critical(critical), .o_word(critical_word), .o_aligned(aligned),
        .i_probe(probe), .i_probe_addr(probe_addr), .o_first_half(first_half),
        .i_controller_clk(wb_clk), .i_ddr3_clk(ddr_clk), .i_ref_clk(ref_clk),
        .i_ddr3_clk_90(1'b0), .i_rst_n(clock_ready),
        .i_wb_cyc(controller_cyc), .i_wb_stb(controller_stb), .i_wb_we(controller_we),
        .i_wb_addr(controller_addr), .i_wb_data(controller_wdata),
        .i_wb_sel(controller_sel), .i_aux(controller_aux),
        .o_wb_stall(controller_stall), .o_wb_ack(controller_ack),
        .o_wb_data(ddr_rdata), .o_wb_err(), .o_aux(ddr_ack_aux),
        .i_wb2_cyc(1'b0), .i_wb2_stb(1'b0), .i_wb2_we(1'b0),
        .i_wb2_addr(7'b0), .i_wb2_data(32'b0), .i_wb2_sel(4'b0),
        .o_wb2_stall(), .o_wb2_ack(), .o_wb2_data(),
        .o_ddr3_clk_p(ddr3_ck_p), .o_ddr3_clk_n(ddr3_ck_n),
        .o_ddr3_reset_n(ddr3_reset_n), .o_ddr3_cke(ddr3_cke), .o_ddr3_cs_n(),
        .o_ddr3_ras_n(ddr3_ras_n), .o_ddr3_cas_n(ddr3_cas_n), .o_ddr3_we_n(ddr3_we_n),
        .o_ddr3_addr(ddr3_addr), .o_ddr3_ba_addr(ddr3_ba), .o_ddr3_odt(ddr3_odt),
        .io_ddr3_dq(ddr3_dq), .io_ddr3_dqs(ddr3_dqs_p), .io_ddr3_dqs_n(ddr3_dqs_n),
        .o_ddr3_dm(ddr3_dm), .o_calib_complete(), .o_debug1(),
        .i_user_self_refresh(1'b0), .uart_tx()
    );
endmodule
