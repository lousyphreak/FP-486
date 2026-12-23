// The board's video output, shared by both display cores (vga_display and
// video_virge): the video clocks, the HDMI transmitter with its audio packets,
// the TMDS output buffers, and the port that changes the video mode. The core
// in front draws rgb for the raster position cx, cy on pixel_clk. Its colour
// comes one clock after the position.
//
// The port at 554h takes dwords only. A write has the register in bits 31:28
// and its value below:
//   0  which register to read, from then on
//   1  bits 12:0 active pixels, 25:13 front porch
//   2  bits 12:0 sync width, 25:13 total
//   3  bits 11:0 active lines, 23:12 front porch
//   4  bits 11:0 sync width, 23:12 total
//   5  as the low bits of video_mode_t: DVI, range, VIC, vsync and hsync positive
//   6  bits 6:0 serial divider, 16:7 multiplier in eighths, 23:17 divider of the
//      200 MHz reference. Switches to the mode in 1 to 6.
//   7  bits 1:0 filter (display_pkg), 2 CRT look
//   8  bits 15:0 gains of the CRT look, 20:16 their index (crt_pkg)
// Reads of 1 to 7 tell what is active. Register 0 reads as the status: "V" in
// bits 31:24, bit 0 the picture is on, 1 a row came too late, 7:4 switches,
// 11:8 modes that did not start, 15:12 times the clock was lost.
// A CPU reset goes back to 720p without filters. The gains stay.
module video_output (
    input  wire clk, reset, ref_clk, cpu_reset,
    input  wire io_write,
    input  wire [31:0] io_wdata,
    output logic [31:0] io_rdata,           // Follows a write by two clocks

    // In its reset, the pixel clock may stop and the mode change. restart
    // tells it to clk, and lasts longer than that reset.
    output wire pixel_clk, pixel_reset, restart,
    output hdmi_pkg::video_mode_t mode,
    output display_pkg::filter_t filter,
    output logic crt, crt_write,
    output logic [4:0] crt_address,
    output logic [15:0] crt_data,
    input  wire underrun,

    // The 48 kHz mix from hdmi_audio, for the HDMI audio packets.
    input  wire audio_clk,
    input  wire [15:0] audio_samples [1:0],
    input  wire [23:0] rgb,
    output wire [12:0] cx,
    output wire [11:0] cy,
    output wire [2:0] hdmi_p, hdmi_n,
    output wire hdmi_clk_p, hdmi_clk_n
);
    import hdmi_pkg::*;
    import mmcm_settings_pkg::*;
    localparam video_mode_t DEFAULT_MODE = cta_video_mode(4);
    localparam clock_settings_t DEFAULT_CLOCK = '{7'd10, 10'd297, 7'd2};

    video_mode_t new_mode;
    clock_settings_t new_clock, clock_settings;
    logic request, last_cpu_reset;
    logic [3:0] read_register;
    wire serial_clk, running;
    wire [7:0] switches, fallbacks, lock_losses;
    assign restart = !running;

    always_ff @(posedge clk) begin
        request <= 1'b0;
        crt_write <= 1'b0;
        last_cpu_reset <= cpu_reset;
        if (reset || cpu_reset) begin
            read_register <= '0;
            filter <= display_pkg::NEAREST;
            crt <= 1'b0;
            new_mode <= DEFAULT_MODE;
            new_clock <= DEFAULT_CLOCK;
            // Not if nothing was changed: the monitor would go dark for it.
            request <= !reset && last_cpu_reset && !request &&
                       (mode != DEFAULT_MODE || clock_settings != DEFAULT_CLOCK) && running;
        end else if (io_write) begin
            case (io_wdata[31:28])
                0: read_register <= io_wdata[3:0];
                1: {new_mode.h_front, new_mode.h_active} <= io_wdata[25:0];
                2: {new_mode.h_total, new_mode.h_sync} <= io_wdata[25:0];
                3: {new_mode.v_front, new_mode.v_active} <= io_wdata[23:0];
                4: {new_mode.v_total, new_mode.v_sync} <= io_wdata[23:0];
                5: {new_mode.hsync_positive, new_mode.vsync_positive, new_mode.video_id_code,
                    new_mode.rgb_quantization_range, new_mode.dvi} <= io_wdata[11:0];
                6: begin
                    new_clock <= io_wdata[23:0];
                    request <= 1'b1;
                end
                7: {crt, filter} <= {io_wdata[2], display_pkg::filter_t'(io_wdata[1:0])};
                8: begin
                    {crt_address, crt_data} <= io_wdata[20:0];
                    crt_write <= 1'b1;
                end
                default: ;
            endcase
        end
        case (read_register)
            0: io_rdata <= {8'h56, 8'b0, lock_losses[3:0], fallbacks[3:0], switches[3:0], 2'b0, underrun, running};
            1: io_rdata <= {6'b0, mode.h_front, mode.h_active};
            2: io_rdata <= {6'b0, mode.h_total, mode.h_sync};
            3: io_rdata <= {8'b0, mode.v_front, mode.v_active};
            4: io_rdata <= {8'b0, mode.v_total, mode.v_sync};
            5: io_rdata <= {20'b0, mode.hsync_positive, mode.vsync_positive, mode.video_id_code,
                            mode.rgb_quantization_range, mode.dvi};
            6: io_rdata <= {8'b0, clock_settings};
            default: io_rdata <= {29'b0, crt, filter};
        endcase
    end

    // The dividers here are those of the fastest mode, 1920x1200 at 154 MHz.
    // Vivado takes the timing from them.
    video_clock #(
        .REFERENCE_PERIOD(5.0), .DEFAULT_MODE(DEFAULT_MODE), .DEFAULT_CLOCK(DEFAULT_CLOCK),
        .MAX_REFERENCE_DIVIDE(10), .MAX_MULTIPLY(38.5), .MAX_SERIAL_DIVIDE(1)
    ) clocks (
        .clk, .reset, .reference_clk(ref_clk), .request, .request_mode(new_mode), .request_clock(new_clock),
        .mode, .clock_settings, .running, .switches, .fallbacks, .lock_losses,
        .pixel_clk, .serial_clk, .pixel_reset
    );

    wire [2:0] tmds;
    wire tmds_clock;
    hdmi #(.BIT_WIDTH(13), .BIT_HEIGHT(12), .AUDIO_RATE(48_000)) transmitter (
        .clk_pixel(pixel_clk), .clk_pixel_x5(serial_clk), .clk_audio(audio_clk), .reset(pixel_reset), .video_mode(mode),
        .rgb, .audio_sample_word(audio_samples), .tmds, .tmds_clock, .cx, .cy,
        .frame_width(), .frame_height(), .screen_width(), .screen_height()
    );
    for (genvar lane = 0; lane < 3; lane++) begin : tmds_output
        OBUFDS #(.IOSTANDARD("TMDS_33")) buffer_i (.I(tmds[lane]), .O(hdmi_p[lane]), .OB(hdmi_n[lane]));
    end
    OBUFDS #(.IOSTANDARD("TMDS_33")) clock_output (.I(tmds_clock), .O(hdmi_clk_p), .OB(hdmi_clk_n));
endmodule
