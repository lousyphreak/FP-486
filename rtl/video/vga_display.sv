module vga_display #(
    parameter int WB_HZ = 100_000_000,
    parameter bit COMBINE_WRITES = 1'b0,
    parameter bit HDMI_INVERT = 1'b1
) (
    input  wire clk, clock_ready, ref_clk, cpu_reset, speaker,
    // CT1745 mixer controls, passed to hdmi_audio.
    input  wire [4:0] master_l, master_r, voice_l, voice_r, fm_l, fm_r, line_l, line_r, cd_l, cd_r,
    input  wire [4:0] output_switches,
    input  wire [1:0] output_gain_l, output_gain_r,
    input  wire [3:0] treble_l, treble_r, bass_l, bass_r,
    input  wire pcm_filter,
    input  wire board_mute,
    output wire pixel_clk, opl_clk,
    input  wire fm_valid,
    input  wire signed [15:0] fm_pcm [1:0],
    output wire voice_request,
    input  wire voice_valid,
    input  wire signed [15:0] voice_pcm [1:0],
    output wire line_request,
    input  wire line_valid,
    input  wire signed [15:0] line_pcm [1:0],
    output wire cd_request,
    input  wire cd_valid,
    input  wire signed [15:0] cd_pcm [1:0],
    input  wire io_cyc, io_stb, io_we, io_timing_port, io_vesa_port,
    input  wire [5:2] io_addr,
    input  wire [3:0] io_sel,
    input  wire [31:0] io_wdata,
    output wire io_ack, io_stall,
    output wire [31:0] io_rdata,
    input  wire mem_cyc, mem_stb, mem_we, mem_linear, mem_lock,
    input  wire [22:2] mem_addr,
    input  wire [3:0] mem_sel,
    input  wire [31:0] mem_wdata,
    output wire mem_stall, mem_ack,
    output wire [31:0] mem_rdata,
    output wire ddr_cyc, ddr_stb, ddr_we,
    output wire [27:4] ddr_addr,
    output wire [15:0] ddr_sel,
    output wire [127:0] ddr_wdata,
    input  wire ddr_stall, ddr_ack,
    input  wire [127:0] ddr_rdata,
    output wire underrun, frame_visible,
    output wire [2:0] hdmi_p, hdmi_n,
    output wire hdmi_clk_p, hdmi_clk_n
);
    import memory_map_pkg::*;
    import vga_types::*;
    wire pixel_raw, serial_raw, opl_raw, serial_clk, feedback, video_locked;
    // Derive the same 742.5 MHz VCO as the standalone project from the
    // existing 200 MHz reference. Wishbone and DDR3 clocks are independent of it.
    MMCME2_BASE #(
        .CLKIN1_PERIOD(5.0), .DIVCLK_DIVIDE(10), .CLKFBOUT_MULT_F(37.125),
        .CLKOUT0_DIVIDE_F(opl3_pkg::CLK_OUT_DIVIDE), .CLKOUT1_DIVIDE(10), .CLKOUT2_DIVIDE(2)
    ) video_mmcm (
        .CLKIN1(ref_clk), .CLKFBIN(feedback), .CLKFBOUT(feedback),
        .CLKOUT0(opl_raw), .CLKOUT1(pixel_raw), .CLKOUT2(serial_raw), .LOCKED(video_locked),
        .PWRDWN(1'b0), .RST(!clock_ready)
    );
    BUFG pixel_buffer (.I(pixel_raw), .O(pixel_clk));
    BUFG serial_buffer (.I(serial_raw), .O(serial_clk));
    BUFG opl_buffer (.I(opl_raw), .O(opl_clk));
    (* ASYNC_REG = "TRUE" *) logic [1:0] pixel_start = '0;
    always_ff @(posedge pixel_clk or negedge video_locked)
        if (!video_locked) pixel_start <= '0;
        else pixel_start <= {pixel_start[0], 1'b1};
    wire pixel_reset = !pixel_start[1];

    wire [10:0] cx;
    wire [9:0] cy;
    wire hdmi_vblank;
    xpm_cdc_single #(.SRC_INPUT_REG(1)) vblank_crossing (
        .src_clk(pixel_clk), .src_in(cy >= 10'd720), .dest_clk(clk), .dest_out(hdmi_vblank)
    );

    // Register accesses follow posted stores, including page flips and font setup.
    wire vram_writes_pending;
    wire register_stb = io_stb && !io_stall;
    assign io_stall = vram_writes_pending;
    logic legacy_refresh, timing_ack;
    wire timing_access = io_cyc && register_stb && io_timing_port;
    always_ff @(posedge clk) begin
        timing_ack <= !cpu_reset && timing_access;
        if (cpu_reset)
            legacy_refresh <= 1'b0;
        else if (timing_access && io_we && io_sel[0])
            legacy_refresh <= io_wdata[0];
    end

    wire registers_ack, vesa_ack;
    wire [31:0] registers_rdata, vesa_rdata;
    assign io_ack = timing_ack || registers_ack || vesa_ack;
    assign io_rdata = timing_ack ? {31'b0, legacy_refresh} : vesa_ack ? vesa_rdata : registers_rdata;

    vesa_config_t vesa;
    wire [6:0] vesa_bank;
    vesa_registers svga (
        .clk, .reset(cpu_reset), .cyc(io_cyc && io_vesa_port), .stb(register_stb), .we(io_we),
        .addr(io_addr[4:2]), .wdata(io_wdata), .ack(vesa_ack), .rdata(vesa_rdata),
        .config_o(vesa), .bank(vesa_bank)
    );

    aperture_config_t aperture;
    display_config_t display, scan_config;
    always_comb begin
        scan_config = display;
        scan_config.vesa = vesa;
    end
    wire [7:0] pixel_index;
    wire [17:0] pixel_color;
    vga_registers #(.WB_HZ(WB_HZ)) registers (
        .clk, .reset(cpu_reset), .pixel_clk, .legacy_refresh(legacy_refresh && vesa.format == VESA_OFF), .hdmi_vblank,
        .cyc(io_cyc && !io_timing_port && !io_vesa_port), .stb(register_stb), .we(io_we), .addr(io_addr), .sel(io_sel),
        .wdata(io_wdata), .ack(registers_ack), .rdata(registers_rdata),
        .aperture, .display, .pixel_index, .pixel_color
    );

    wire vram_cyc, vram_stb, vram_we, vram_ack;
    wire [27:4] vram_addr;
    wire [15:0] vram_sel;
    wire [127:0] vram_wdata;
    wire line_cyc, line_stb;
    wire [27:4] line_addr;

    // Finish a line or aperture transaction before switching between the two.
    typedef enum logic [1:0] {IDLE, LINE, APERTURE} owner_t;
    owner_t owner;
    always_ff @(posedge clk) begin
        if (!clock_ready) owner <= IDLE;
        else case (owner)
            IDLE: begin
                if (line_cyc) owner <= LINE;
                else if (vram_cyc) owner <= APERTURE;
            end
            LINE: if (!line_cyc) owner <= IDLE;
            APERTURE: if (!vram_cyc) owner <= IDLE;
            default: owner <= IDLE;
        endcase
    end
    assign ddr_cyc = owner == LINE ? line_cyc : owner == APERTURE && vram_cyc;
    assign ddr_stb = owner == LINE ? line_stb : owner == APERTURE && vram_stb;
    assign ddr_we = owner == APERTURE && vram_we;
    assign ddr_addr = owner == LINE ? line_addr : vram_addr;
    assign ddr_sel = owner == LINE ? 16'hffff : vram_sel;
    assign ddr_wdata = vram_wdata;
    assign vram_ack = owner == APERTURE && ddr_ack;

    vga_memory #(.COMBINE_WRITES(COMBINE_WRITES)) aperture_bus (
        .clk, .reset(!clock_ready), .config_i(aperture),
        .vesa_active(vesa.format != VESA_OFF), .vesa_bank, .linear(mem_linear),
        .cyc(mem_cyc), .stb(mem_stb), .we(mem_we), .lock(mem_lock),
        .flush_writes(io_cyc), .addr(mem_addr), .sel(mem_sel),
        .wdata(mem_wdata), .ack(mem_ack), .stall(mem_stall), .rdata(mem_rdata), .writes_pending(vram_writes_pending),
        .vram_cyc, .vram_stb, .vram_we, .vram_addr, .vram_sel, .vram_wdata,
        .vram_stall(owner != APERTURE || ddr_stall), .vram_ack, .vram_rdata(ddr_rdata)
    );

    wire [23:0] rgb;
    wire legacy_vram = vram_addr[27:18] == VGA_VRAM_BASE[27:18];
    vga_scanout scanout (
        .clk, .reset(!clock_ready), .pixel_clk, .pixel_reset, .config_i(scan_config),
        .font_block(vram_addr[17:4]), .font_data(vram_wdata), .font_sel(vram_sel),
        .font_write(vram_ack && vram_we && legacy_vram), .pixel_index, .pixel_color, .cx, .cy, .rgb, .underrun, .frame_visible,
        .read_cyc(line_cyc), .read_stb(line_stb), .read_addr(line_addr),
        .read_stall(owner != LINE || ddr_stall), .read_ack(owner == LINE && ddr_ack),
        .read_data(ddr_rdata)
    );

    wire audio_clk;
    wire [15:0] samples [1:0];
    hdmi_audio audio (
        .wb_clk(clk), .speaker, .pixel_clk, .pixel_reset,
        .master_l, .master_r, .voice_l, .voice_r, .fm_l, .fm_r, .line_l, .line_r, .cd_l, .cd_r, .output_switches,
        .output_gain_l, .output_gain_r, .treble_l, .treble_r, .bass_l, .bass_r, .pcm_filter,
        .board_mute, .fm_valid, .fm_pcm, .voice_request, .voice_valid, .voice_pcm, .line_request, .line_valid, .line_pcm,
        .cd_request, .cd_valid, .cd_pcm, .audio_clk, .samples
    );

    wire [2:0] tmds;
    wire tmds_clock;
    hdmi #(.VIDEO_ID_CODE(4), .VIDEO_REFRESH_RATE(60.0), .AUDIO_RATE(48_000),
           .XILINX_TMDS_INVERT(HDMI_INVERT)) transmitter (
        .clk_pixel(pixel_clk), .clk_pixel_x5(serial_clk), .clk_audio(audio_clk), .reset(pixel_reset),
        .rgb, .audio_sample_word(samples), .tmds, .tmds_clock, .cx, .cy,
        .frame_width(), .frame_height(), .screen_width(), .screen_height()
    );
    for (genvar lane = 0; lane < 3; lane++) begin : tmds_output
        OBUFDS #(.IOSTANDARD("TMDS_33")) buffer_i (.I(tmds[lane]), .O(hdmi_p[lane]), .OB(hdmi_n[lane]));
    end
    OBUFDS #(.IOSTANDARD("TMDS_33")) clock_output (.I(tmds_clock), .O(hdmi_clk_p), .OB(hdmi_clk_n));
endmodule
