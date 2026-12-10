// The board's video output, shared by both display cores (vga_display and
// video_virge): the video clocks, the 1280x720 HDMI transmitter with its
// audio packets, and the TMDS output buffers. The core in front draws rgb
// for the raster position cx, cy on pixel_clk.
module video_output #(
    parameter bit HDMI_INVERT = 1'b1
) (
    input  wire clock_ready, ref_clk,
    output wire pixel_clk, pixel_reset, opl_clk,
    // The 48 kHz mix from hdmi_audio, on pixel_clk, for the HDMI audio packets.
    input  wire audio_clk,
    input  wire [15:0] audio_samples [1:0],
    input  wire [23:0] rgb,
    output wire [10:0] cx,
    output wire [9:0] cy,
    output wire [2:0] hdmi_p, hdmi_n,
    output wire hdmi_clk_p, hdmi_clk_n
);
    wire pixel_raw, serial_raw, opl_raw, serial_clk, feedback, video_locked;
    // Derive the same 742.5 MHz VCO as the standalone project from the
    // existing 200 MHz reference. Wishbone and DDR3 clocks are independent of it.
    MMCME2_BASE #(
        .CLKIN1_PERIOD(5.0), .DIVCLK_DIVIDE(10), .CLKFBOUT_MULT_F(37.125),
        .CLKOUT0_DIVIDE_F(opl3_pkg::CLK_OUT_DIVIDE), .CLKOUT1_DIVIDE(10), .CLKOUT2_DIVIDE(2)
    ) video_mmcm (
        .CLKIN1(ref_clk), .CLKFBIN(feedback), .CLKFBOUT(feedback),
        .CLKOUT0(opl_raw), .CLKOUT1(pixel_raw), .CLKOUT2(serial_raw), .LOCKED(video_locked),
        .PWRDWN(1'b0), .RST(!clock_ready),
        .CLKFBOUTB(), .CLKOUT0B(), .CLKOUT1B(), .CLKOUT2B(), .CLKOUT3(), .CLKOUT3B(), .CLKOUT4(), .CLKOUT5(),
        .CLKOUT6()
    );
    BUFG pixel_buffer (.I(pixel_raw), .O(pixel_clk));
    BUFG serial_buffer (.I(serial_raw), .O(serial_clk));
    BUFG opl_buffer (.I(opl_raw), .O(opl_clk));
    (* ASYNC_REG = "TRUE" *) logic [1:0] pixel_start = '0;
    always_ff @(posedge pixel_clk or negedge video_locked)
        if (!video_locked) pixel_start <= '0;
        else pixel_start <= {pixel_start[0], 1'b1};
    assign pixel_reset = !pixel_start[1];

    wire [2:0] tmds;
    wire tmds_clock;
    hdmi #(.VIDEO_ID_CODE(4), .VIDEO_REFRESH_RATE(60.0), .AUDIO_RATE(48_000),
           .XILINX_TMDS_INVERT(HDMI_INVERT)) transmitter (
        .clk_pixel(pixel_clk), .clk_pixel_x5(serial_clk), .clk_audio(audio_clk), .reset(pixel_reset),
        .rgb, .audio_sample_word(audio_samples), .tmds, .tmds_clock, .cx, .cy,
        .frame_width(), .frame_height(), .screen_width(), .screen_height()
    );
    for (genvar lane = 0; lane < 3; lane++) begin : tmds_output
        OBUFDS #(.IOSTANDARD("TMDS_33")) buffer_i (.I(tmds[lane]), .O(hdmi_p[lane]), .OB(hdmi_n[lane]));
    end
    OBUFDS #(.IOSTANDARD("TMDS_33")) clock_output (.I(tmds_clock), .O(hdmi_clk_p), .OB(hdmi_clk_n));
endmodule
