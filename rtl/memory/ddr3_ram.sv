module ddr3_ram #(
    parameter int DDR3_PERIOD_PS = 2500,
    parameter int RAM_CACHE_LINES = 16384,
    parameter int RAM_CACHE_WAYS = 2,
    parameter bit RAM_COMBINE_WRITES = 1'b1,
    parameter bit REGISTER_REPLY = 1'b0
) (
    input  wire         wb_clk, ddr_clk, ref_clk, clock_ready,
    input  wire         cyc, stb, we, lock, addr_stable,
    input  wire [27:2]  addr,
    input  wire [3:0]   sel,
    input  wire [31:0]  wdata,
    output wire         stall, ack,
    output wire [31:0]  rdata,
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
    output wire         ddr_stb, ddr_offer, ddr_we, ddr_stall, ddr_ack, ddr_full_write,
    output wire [1:0]   ddr_id, ddr_ack_id,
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
    wire ddr_cyc;
    wire [27:4] ddr_addr;
    wire [15:0] ddr_sel;
    wire [127:0] ddr_wdata, ddr_rdata;
    wire [3:0] ddr_ack_aux;
    assign ddr_ack_id = ddr_ack_aux[1:0];
    assign video_rdata = ddr_rdata;
    assign sc55_rdata = ddr_rdata;
    assign ddr_full_write = &ddr_sel;

    if (DDR3_PERIOD_PS != 0) begin : generate_ram
        if (RAM_CACHE_LINES == 0) begin : uncached
            // Route each dword to its lane in the 16-byte DDR3 burst.
            assign ddr_cyc = cyc;
            assign ddr_stb = cyc && stb;
            assign ddr_offer = ddr_stb;
            assign ddr_id = {we, 1'b0};
            assign ddr_we = we;
            assign ddr_addr = addr[27:4];
            assign ddr_sel = {12'b0, sel} << {addr[3:2], 2'b00};
            assign ddr_wdata = {4{wdata}};
            assign {stall, ack} = {ddr_stall, ddr_ack};
            assign rdata = ddr_rdata[32 * addr[3:2] +: 32];
            assign {perf_hit, perf_fill, perf_read_drain, perf_write_drain} = '0;
        end else begin : cached
            wire cache_ack;
            wire [31:0] cache_rdata;
            if (REGISTER_REPLY) begin : registered_reply
                logic reply_ack;
                logic [31:0] reply_data;
                // The address and reply share a phase, leaving a fabric tick before the next reply.
                always_ff @(posedge wb_clk) begin
                    reply_ack <= clock_ready && cache_ack;
                    reply_data <= cache_rdata;
                end
                assign ack = reply_ack;
                assign rdata = reply_data;
            end else begin : direct_reply
                assign ack = cache_ack;
                assign rdata = cache_rdata;
            end
            ram_cache #(.LINES(RAM_CACHE_LINES), .WAYS(RAM_CACHE_WAYS), .COMBINE_WRITES(RAM_COMBINE_WRITES)) cache (
                .clk(wb_clk), .reset(!clock_ready),
                .cyc(cyc), .stb(stb), .we(we), .lock(lock), .addr_stable,
                .addr, .sel, .wdata,
                .stall(stall), .ack(cache_ack), .rdata(cache_rdata),
                .ddr_cyc, .ddr_stb, .ddr_offer, .ddr_we, .ddr_id, .ddr_addr, .ddr_sel, .ddr_wdata,
                .ddr_stall, .ddr_ack, .ddr_ack_id, .ddr_rdata,
                .perf_hit, .perf_fill, .perf_read_drain, .perf_write_drain
            );
        end
        wire controller_cyc, controller_stb, controller_we, controller_stall, controller_ack;
        wire [27:4] controller_addr;
        wire [15:0] controller_sel;
        wire [127:0] controller_wdata;
        wire [3:0] controller_aux;
        ddr_arbiter port (
            .clk(wb_clk), .reset(!clock_ready),
            .ram_cyc(ddr_cyc), .ram_stb(ddr_stb), .ram_offer(ddr_offer), .ram_lock(cyc && lock),
            .ram_we(ddr_we), .ram_id(ddr_id), .ram_addr(ddr_addr), .ram_sel(ddr_sel), .ram_wdata(ddr_wdata),
            .ram_stall(ddr_stall), .ram_ack(ddr_ack), .ram_ack_id(),
            .video_cyc, .video_stb, .video_we, .video_addr, .video_sel, .video_wdata,
            .video_stall, .video_ack,
            .sc55_cyc, .sc55_stb, .sc55_we, .sc55_addr, .sc55_sel, .sc55_wdata,
            .sc55_stall, .sc55_ack,
            .ctl_cyc(controller_cyc), .ctl_stb(controller_stb), .ctl_we(controller_we),
            .ctl_addr(controller_addr), .ctl_sel(controller_sel), .ctl_wdata(controller_wdata),
            .ctl_aux(controller_aux), .ctl_stall(controller_stall), .ctl_ack(controller_ack),
            .ctl_ack_aux(ddr_ack_aux)
        );

        ddr3_top #(
            .CONTROLLER_CLK_PERIOD(4 * DDR3_PERIOD_PS), .DDR3_CLK_PERIOD(DDR3_PERIOD_PS),
            .ROW_BITS(14), .COL_BITS(10), .BA_BITS(3), .BYTE_LANES(2),
            .SDRAM_CAPACITY(3), .ODELAY_SUPPORTED(1), .BIST_MODE(0)
        ) memory (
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
    end else begin : no_ram
        assign {ack, stall, rdata, video_stall, video_ack, sc55_stall, sc55_ack, ddr_rdata} = '0;
        assign {ddr_stb, ddr_offer, ddr_we, ddr_stall, ddr_ack, ddr_sel, ddr_id, ddr_ack_aux} = '0;
        assign {perf_hit, perf_fill, perf_read_drain, perf_write_drain} = '0;
        assign {ddr3_reset_n, ddr3_cke, ddr3_odt, ddr3_addr, ddr3_ba, ddr3_dm} = '0;
        assign {ddr3_ras_n, ddr3_cas_n, ddr3_we_n} = '1;
        assign {ddr3_dq, ddr3_dqs_p, ddr3_dqs_n} = 'z;
        OBUFDS idle_ddr_clock (.I(1'b0), .O(ddr3_ck_p), .OB(ddr3_ck_n));
    end
endmodule
