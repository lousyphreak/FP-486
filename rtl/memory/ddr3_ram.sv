module ddr3_ram #(
    parameter int DDR3_PERIOD_PS = 2500,
    parameter int RAM_CACHE_LINES = 16384,
    parameter int RAM_CACHE_WAYS = 2,
    parameter bit RAM_COMBINE_WRITES = 1'b1,
    parameter bit REGISTER_REPLY = 1'b0
) (
    input  wire         wb_clk, ddr_clk, ref_clk, clock_ready,
    input  wire         cyc, stb, we, lock,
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
                .cyc(cyc), .stb(stb), .we(we), .lock(lock),
                .addr, .sel, .wdata,
                .stall(stall), .ack(cache_ack), .rdata(cache_rdata),
                .ddr_cyc, .ddr_stb, .ddr_offer, .ddr_we, .ddr_id, .ddr_addr, .ddr_sel, .ddr_wdata,
                .ddr_stall, .ddr_ack, .ddr_ack_id, .ddr_rdata,
                .perf_hit, .perf_fill, .perf_read_drain, .perf_write_drain
            );
        end
        logic video_owner = 1'b0;
        logic [3:0] turn_beats;
        wire controller_stall, controller_ack;
        wire ram_locked = cyc && lock;
        // A turn can issue up to 16 beats while both masters have work.
        // Switch only between accepted requests. AUX routes in-flight replies
        // independently, and CYC remains asserted until both masters are done.
        always_ff @(posedge wb_clk) begin
            if (!clock_ready) begin
                video_owner <= 1'b0;
                turn_beats <= '0;
            end else if (video_owner) begin
                if (!video_stb) begin
                    video_owner <= 1'b0;
                    turn_beats <= '0;
                end else if (!controller_stall) begin
                    turn_beats <= turn_beats + 1'b1;
                    if (ram_locked || (&turn_beats && ddr_offer)) begin
                        video_owner <= 1'b0;
                        turn_beats <= '0;
                    end
                end
            end else if (!video_stb || ram_locked) begin
                turn_beats <= '0;
            end else if (!ddr_offer || (ddr_stb && !controller_stall && &turn_beats)) begin
                video_owner <= 1'b1;
                turn_beats <= '0;
            end else if (ddr_stb && !controller_stall) begin
                turn_beats <= turn_beats + 1'b1;
            end
        end
        assign ddr_stall = controller_stall || video_owner;
        assign video_stall = controller_stall || !video_owner;
        assign ddr_ack = controller_ack && !ddr_ack_aux[2];
        assign video_ack = controller_ack && ddr_ack_aux[2];

        ddr3_top #(
            .CONTROLLER_CLK_PERIOD(4 * DDR3_PERIOD_PS), .DDR3_CLK_PERIOD(DDR3_PERIOD_PS),
            .ROW_BITS(14), .COL_BITS(10), .BA_BITS(3), .BYTE_LANES(2),
            .SDRAM_CAPACITY(3), .ODELAY_SUPPORTED(1), .BIST_MODE(0)
        ) memory (
            .i_controller_clk(wb_clk), .i_ddr3_clk(ddr_clk), .i_ref_clk(ref_clk),
            .i_ddr3_clk_90(1'b0), .i_rst_n(clock_ready),
            .i_wb_cyc(ddr_cyc || video_cyc),
            .i_wb_stb(video_owner ? video_stb : ddr_stb),
            .i_wb_we(video_owner ? video_we : ddr_we),
            .i_wb_addr(video_owner ? video_addr : ddr_addr),
            .i_wb_data(video_owner ? video_wdata : ddr_wdata),
            .i_wb_sel(video_owner ? video_sel : ddr_sel), .i_aux({1'b0, video_owner, ddr_id}),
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
        assign {ack, stall, rdata, video_stall, video_ack, ddr_rdata} = '0;
        assign {ddr_stb, ddr_offer, ddr_we, ddr_stall, ddr_ack, ddr_sel, ddr_id, ddr_ack_aux} = '0;
        assign {perf_hit, perf_fill, perf_read_drain, perf_write_drain} = '0;
        assign {ddr3_reset_n, ddr3_cke, ddr3_odt, ddr3_addr, ddr3_ba, ddr3_dm} = '0;
        assign {ddr3_ras_n, ddr3_cas_n, ddr3_we_n} = '1;
        assign {ddr3_dq, ddr3_dqs_p, ddr3_dqs_n} = 'z;
        OBUFDS idle_ddr_clock (.I(1'b0), .O(ddr3_ck_p), .OB(ddr3_ck_n));
    end
endmodule
