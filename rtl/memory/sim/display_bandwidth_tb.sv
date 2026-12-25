// The display at 1920x1200 with 32 bits per pixel beside other traffic, on the DDR3 controller
// itself. Lines have their real length, but a frame only has a few, which is enough: each row
// has to arrive within one line.
//
// Each of the other masters can be off, wait for each single random read as the CPU does after
// a cache miss, or ask for more all the time: random single blocks or longer runs.
module display_bandwidth_tb;
    import display_pkg::*;
    localparam int LINES = 40, FRAMES = 3;

    logic clk = 0, pixel_clk = 0, reset = 1, restart = 1;
    always #5000 clk = !clk;
    always #3247 pixel_clk = !pixel_clk;        // 154 MHz

    int ram, video, sc55, writes;               // 0 off, -1 single reads, otherwise the length of runs
    int limit;                                  // Longest time for a row. A line has 1351 clocks.
    wire [2:0] master_cyc, master_stb, master_we, master_stall, master_ack;
    wire [27:4] master_addr [3];
    int accepted [3], total_wait [3], worst_wait [3];
    logic measure = 0;
    for (genvar i = 0; i < 3; i++) begin : master
        logic stb = 0, we = 0;
        logic [27:4] addr = '0;
        int left = 0, waiting = 0, age = 0;
        wire signed [31:0] kind = i == 0 ? ram : i == 1 ? video : sc55;
        assign {master_cyc[i], master_stb[i], master_we[i], master_addr[i]} = {stb || waiting != 0, stb, we, addr};
        always @(posedge clk) if (!reset) begin
            waiting <= waiting + int'(stb && !master_stall[i]) - int'(master_ack[i]);
            age <= stb && master_stall[i] ? age + 1 : 0;
            if (stb && !master_stall[i] && measure) begin
                accepted[i] <= accepted[i] + 1;
                total_wait[i] <= total_wait[i] + age;
                if (age > worst_wait[i]) worst_wait[i] <= age;
            end
            if (!stb || !master_stall[i]) begin
                stb <= kind > 0 ? waiting < 60 : kind < 0 && !stb && waiting == 0 && $urandom_range(7) == 0;
                if (left > 1) begin
                    left <= left - 1;
                    addr <= addr + 1'b1;
                end else begin
                    left <= kind;
                    addr <= 24'($urandom) & 24'h7fffff;
                    we <= kind > 0 && int'($urandom_range(99)) < writes;
                end
            end
        end
    end

    // 1920x1200 as in the VESA timing, with fewer lines
    hdmi_pkg::video_mode_t mode;
    settings_t settings;
    logic [12:0] cx = '0;
    logic [11:0] cy = '0;
    always_comb begin
        mode = '0;
        {mode.h_active, mode.h_front, mode.h_sync, mode.h_total} = {13'd1920, 13'd48, 13'd32, 13'd2080};
        {mode.v_active, mode.v_front, mode.v_sync, mode.v_total} = {12'(LINES), 12'd3, 12'd6, 12'(LINES + 15)};
        settings = '0;
        settings.enabled = 1'b1;
        settings.format = XRGB8888;
        settings.square_pixels = 1'b1;
        settings.width = 12'd1920;
        settings.height = 11'(LINES);
        settings.pitch = 16'd7680;
        settings.split_line = '1;
    end
    always @(posedge pixel_clk)
        if (restart) {cx, cy} <= '0;
        else if (cx != mode.h_total - 1) cx <= cx + 1'b1;
        else begin
            cx <= '0;
            cy <= cy == mode.v_total - 1 ? '0 : cy + 1'b1;
        end

    wire underrun, request, request_ready, urgent, display_cyc, display_stb, display_stall, display_ack;
    wire [22:4] request_address;
    wire [4:0] request_count;
    wire [27:4] display_addr;
    display picture (
        .clk, .restart, .mode, .settings, .view(), .vblank(), .underrun,
        .request, .request_ready, .request_address, .request_count,
        .reply(display_ack), .reply_data('0), .urgent,
        .font_write(1'b0), .font_address('0), .font_select('0), .font_data('0),
        .crt_write(1'b0), .crt_address('0), .crt_data('0),
        .taken(), .read_voodoo(), .gamma_write(1'b0), .gamma_address('0), .gamma_data('0),
        .pixel_clk, .pixel_reset(restart), .cx, .cy, .rgb(), .frame(), .palette_index(), .palette_color('0)
    );
    display_port port (
        .clk, .reset, .request, .request_ready, .request_address({5'h1f, request_address}), .request_count,
        .cyc(display_cyc), .stb(display_stb), .addr(display_addr), .stall(display_stall), .ack(display_ack)
    );
    int refreshes = 0;
    logic refreshing = 0;
    always @(posedge clk) begin
        refreshing <= controller.instruction_address == 20;
        if (measure && !refreshing && controller.instruction_address == 20) refreshes <= refreshes + 1;
    end
    int row_time = 0, worst_row = 0, rows = 0, urgent_clocks = 0, clocks = 0;
    wire row_busy = picture.rows.state == picture.rows.READ;
    always @(posedge clk) begin
        row_time <= row_busy ? row_time + 1 : 0;
        if (measure) begin
            clocks <= clocks + 1;
            urgent_clocks <= urgent_clocks + int'(urgent);
            if (!row_busy && row_time != 0) begin
                rows <= rows + 1;
                if (row_time > worst_row) worst_row <= row_time;
            end
        end
    end

    wire ctl_cyc, ctl_stb, ctl_we, ctl_stall, ctl_ack;
    wire [27:4] ctl_addr;
    wire [3:0] ctl_aux, ctl_ack_aux;
    ddr_arbiter arbiter (
        .clk, .reset,
        .ram_cyc(master_cyc[0]), .ram_stb(master_stb[0]), .ram_offer(master_stb[0]), .ram_lock(1'b0),
        .ram_we(master_we[0]), .ram_id('0), .ram_addr(master_addr[0]), .ram_sel('1), .ram_wdata('0),
        .ram_stall(master_stall[0]), .ram_ack(master_ack[0]), .ram_ack_id(),
        .video_cyc(master_cyc[1]), .video_stb(master_stb[1]), .video_we(master_we[1]), .video_addr(master_addr[1]),
        .video_sel('1), .video_wdata('0), .video_stall(master_stall[1]), .video_ack(master_ack[1]),
        .sc55_cyc(master_cyc[2]), .sc55_stb(master_stb[2]), .sc55_we(master_we[2]), .sc55_addr(master_addr[2]),
        .sc55_sel('1), .sc55_wdata('0), .sc55_stall(master_stall[2]), .sc55_ack(master_ack[2]),
        .display_cyc, .display_stb, .display_urgent(urgent), .display_addr, .display_stall, .display_ack,
        .ctl_cyc, .ctl_stb, .ctl_we, .ctl_addr, .ctl_sel(), .ctl_wdata(), .ctl_aux, .ctl_stall, .ctl_ack, .ctl_ack_aux
    );
    ddr3_controller #(
        .CONTROLLER_CLK_PERIOD(10_000), .DDR3_CLK_PERIOD(2_500), .ROW_BITS(14), .COL_BITS(10), .BA_BITS(3),
        .DQ_BITS(8), .LANES(2), .AUX_WIDTH(4), .SDRAM_CAPACITY(3), .ODELAY_SUPPORTED(1), .BIST_MODE(0),
        .MICRON_SIM(1), .SPEED_BIN(3)
    ) controller (
        .i_controller_clk(clk), .i_rst_n(!reset), .i_wb_cyc(ctl_cyc), .i_wb_stb(ctl_stb), .i_wb_we(ctl_we),
        .i_probe(1'b0), .i_probe_addr('0), .i_wb_addr(ctl_addr), .i_wb_data('0), .i_wb_sel('1), .i_aux(ctl_aux),
        .o_wb_stall(ctl_stall), .o_wb_ack(ctl_ack), .o_aux(ctl_ack_aux),
        .i_wb2_cyc(1'b0), .i_wb2_stb(1'b0), .i_wb2_we(1'b0), .i_wb2_addr('0), .i_wb2_sel('0), .i_wb2_data('0),
        .raw_data('0), .i_phy_iserdes_dqs('0), .i_phy_iserdes_bitslip_reference('0), .i_phy_idelayctrl_rdy(1'b1),
        .i_user_self_refresh(1'b0)
    );

    initial begin
        if (!$value$plusargs("ram=%d", ram)) ram = 0;
        if (!$value$plusargs("video=%d", video)) video = 0;
        if (!$value$plusargs("sc55=%d", sc55)) sc55 = 0;
        if (!$value$plusargs("writes=%d", writes)) writes = 0;
        if (!$value$plusargs("limit=%d", limit)) limit = 1250;
        repeat (20) @(posedge clk);
        #1000 reset = 0;
        // The controller waits for the memory, then the calibration is skipped: it needs a real chip.
        repeat (21_000) @(posedge clk);
        @(negedge clk);
        controller.state_calibrate = 23;
        controller.initial_calibration_done = 1;
        controller.final_calibration_done = 1;
        repeat (100) @(posedge clk);
        #1000 restart = 0;
        repeat ((LINES + 15) * 1351) @(posedge clk);    // The first frame only starts the display
        measure = 1;
        repeat (FRAMES * (LINES + 15) * 1351) @(posedge clk);
        $display("ram %2d video %2d sc55 %2d writes %2d%%: slowest row %4d clocks, urgent %2d%%; MB/s %4d %4d %4d; mean wait %3d %3d %3d, longest %3d %3d %3d",
            ram, video, sc55, writes, worst_row, urgent_clocks * 100 / clocks,
            accepted[0] * 1600 / clocks, accepted[1] * 1600 / clocks, accepted[2] * 1600 / clocks,
            total_wait[0] / (accepted[0] + 1), total_wait[1] / (accepted[1] + 1), total_wait[2] / (accepted[2] + 1),
            worst_wait[0], worst_wait[1], worst_wait[2]);
        if (refreshes < clocks / 900) $fatal(1, "No refreshes: %0d", refreshes);
        if (underrun || rows < FRAMES * LINES || worst_row > limit) $fatal(1, "The display was too late");
        $finish;
    end
endmodule
