// Implementation of HDMI Spec v1.4a
// By Sameer Puri https://github.com/sameer

module hdmi 
#(
    // The IT content bit indicates that image samples are generated in an ad-hoc
    // manner (e.g. directly from values in a framebuffer, as by a PC video
    // card) and therefore aren't suitable for filtering or analog
    // reconstruction.  This is probably what you want if you treat pixels
    // as "squares".  If you generate a properly bandlimited signal or obtain
    // one from elsewhere (e.g. a camera), this can be turned off.
    //
    // This flag also tends to cause receivers to treat RGB values as full
    // range (0-255).
    parameter bit IT_CONTENT = 1'b1,

    // Bit lengths of the position outputs. The defaults fit every mode that video_mode_t can describe.
    // If you make these smaller, no mode may have a larger h_total or v_total than they can represent.
    parameter int BIT_WIDTH = 13,
    parameter int BIT_HEIGHT = 12,

    // Pixel clock frequency in Hz. ONLY used to configure Altera's ALTLVDS_TX serializer.
    parameter real VIDEO_RATE = 25.2E6,

    // **All parameters below matter ONLY IF you plan on sending auxiliary data (video_mode.dvi == 1'b0)**

    // As specified in Section 7.3, the minimal audio requirements are met: 16-bit or more L-PCM audio at 32 kHz, 44.1 kHz, or 48 kHz.
    // See Table 7-4 or README.md for an enumeration of sampling frequencies supported by HDMI.
    // Note that sinks may not support rates above 48 kHz.
    parameter int AUDIO_RATE = 44100,

    // Defaults to 16-bit audio, the minmimum supported by HDMI sinks. Can be anywhere from 16-bit to 24-bit.
    parameter int AUDIO_BIT_WIDTH = 16,

    // Some HDMI sinks will show the source product description below to users (i.e. in a list of inputs instead of HDMI 1, HDMI 2, etc.).
    // If you care about this, change it below.
    parameter bit [8*8-1:0] VENDOR_NAME = {"Unknown", 8'd0}, // Must be 8 bytes null-padded 7-bit ASCII
    parameter bit [8*16-1:0] PRODUCT_DESCRIPTION = {"FPGA", 96'd0}, // Must be 16 bytes null-padded 7-bit ASCII
    parameter bit [7:0] SOURCE_DEVICE_INFORMATION = 8'h00, // See README.md or CTA-861-G for the list of valid codes

    // Starting screen coordinate when module comes out of reset.
    //
    // Setting these to something other than (0, 0) is useful when positioning
    // an external video signal within a larger overall frame (e.g.
    // letterboxing an input video signal). This allows you to synchronize the
    // negative edge of reset directly to the start of the external signal
    // instead of to some number of clock cycles before.
    //
    // You probably don't need to change these parameters if you are
    // generating a signal from scratch instead of processing an
    // external signal.
    parameter int START_X = 0,
    parameter int START_Y = 0
)
(
    input logic clk_pixel_x5,
    input logic clk_pixel,
    input logic clk_audio,
    // synchronous reset back to 0,0
    input logic reset,
    // Video mode to output, see hdmi_pkg.sv. It is captured while reset is high and ignored otherwise.
    //
    // To change modes: assert reset, change video_mode and the pixel clocks, and release reset at least
    // 4 pixel clocks after both are stable. The first reset is needed even if the mode never changes.
    // clk_audio may keep running throughout and does not need to be related to clk_pixel.
    input hdmi_pkg::video_mode_t video_mode,
    // Color for the position that cx and cy had one clk_pixel cycle earlier, so register it (see below).
    // If it is combinational instead, the picture moves left by one pixel.
    input logic [23:0] rgb,
    input logic [AUDIO_BIT_WIDTH-1:0] audio_sample_word [1:0],

    // These outputs go to your HDMI port
    output logic [2:0] tmds,
    output logic tmds_clock,
    
    // All outputs below this line stay inside the FPGA
    // They are used (by you) to pick the color each pixel should have
    // i.e. always_ff @(posedge pixel_clk) rgb <= {8'd0, 8'(cx), 8'(cy)};
    output logic [BIT_WIDTH-1:0] cx = START_X,
    output logic [BIT_HEIGHT-1:0] cy = START_Y,

    // The screen is at the upper left corner of the frame.
    // 0,0 = 0,0 in video
    // the frame includes extra space for sending auxiliary data
    output logic [BIT_WIDTH-1:0] frame_width,
    output logic [BIT_HEIGHT-1:0] frame_height,
    output logic [BIT_WIDTH-1:0] screen_width,
    output logic [BIT_HEIGHT-1:0] screen_height
);

localparam int NUM_CHANNELS = 3;
logic hsync;
logic vsync;

// The mode in use.
hdmi_pkg::video_mode_t mode_active = hdmi_pkg::cta_video_mode(1);
always_ff @(posedge clk_pixel)
    if (reset)
        mode_active <= video_mode;

assign frame_width = BIT_WIDTH'(mode_active.h_total);
assign frame_height = BIT_HEIGHT'(mode_active.v_total);
assign screen_width = BIT_WIDTH'(mode_active.h_active);
assign screen_height = BIT_HEIGHT'(mode_active.v_active);

// Positions derived from the mode. These are registered so that the per-pixel logic only has comparisons.
logic [BIT_WIDTH-1:0] cx_last, hsync_start, hsync_end, video_guard_start, video_preamble_start;
logic [BIT_WIDTH-1:0] data_island_preamble_start, data_island_guard_start, data_island_start, data_island_end, data_island_guard_end;
logic [BIT_HEIGHT-1:0] cy_last, cy_last_active, vsync_first_line, vsync_last_line;

// See Section 5.2.3.1
localparam int DATA_ISLAND_OVERHEAD = 2 /* V guard */ + 8 /* V preamble */ + 4 /* Min V control period */ + 2 /* DI trailing guard */ + 2 /* DI leading guard */ + 8 /* DI premable */ + 4 /* Min DI control period */;
logic [12:0] h_blank;
assign h_blank = mode_active.h_total - mode_active.h_active;
logic [4:0] num_packets_alongside;

always_ff @(posedge clk_pixel)
begin
    cx_last <= BIT_WIDTH'(mode_active.h_total - 1);
    cy_last <= BIT_HEIGHT'(mode_active.v_total - 1);
    cy_last_active <= BIT_HEIGHT'(mode_active.v_active - 1);

    hsync_start <= BIT_WIDTH'(mode_active.h_active + mode_active.h_front);
    hsync_end <= BIT_WIDTH'(mode_active.h_active + mode_active.h_front + mode_active.h_sync);
    vsync_first_line <= BIT_HEIGHT'(mode_active.v_active + mode_active.v_front - 1);
    vsync_last_line <= BIT_HEIGHT'(mode_active.v_active + mode_active.v_front + mode_active.v_sync - 1);

    video_preamble_start <= BIT_WIDTH'(mode_active.h_total - 10);
    video_guard_start <= BIT_WIDTH'(mode_active.h_total - 2);

    if (h_blank < 13'(DATA_ISLAND_OVERHEAD))
        num_packets_alongside <= 5'd0;
    else if (h_blank >= 13'(DATA_ISLAND_OVERHEAD + 18 * 32))
        num_packets_alongside <= 5'd18;
    else
        num_packets_alongside <= 5'((h_blank - 13'(DATA_ISLAND_OVERHEAD)) / 32);
    data_island_preamble_start <= BIT_WIDTH'(mode_active.h_active + 4);
    data_island_guard_start <= BIT_WIDTH'(mode_active.h_active + 12);
    data_island_start <= BIT_WIDTH'(mode_active.h_active + 14);
    data_island_end <= BIT_WIDTH'(mode_active.h_active + 14 + num_packets_alongside * 32);
    data_island_guard_end <= BIT_WIDTH'(mode_active.h_active + 16 + num_packets_alongside * 32);
end

// Registered to stay aligned with video_data_period and the data island signals.
logic hsync_instantaneous;
assign hsync_instantaneous = cx >= hsync_start && cx < hsync_end;
logic vsync_instantaneous;
always_comb
begin
    // vsync pulses should begin and end at the start of hsync, so special
    // handling is required for the lines on which vsync starts and ends
    if (cy == vsync_first_line)
        vsync_instantaneous = cx >= hsync_start;
    else if (cy == vsync_last_line)
        vsync_instantaneous = cx < hsync_start;
    else
        vsync_instantaneous = cy > vsync_first_line && cy < vsync_last_line;
end
always_ff @(posedge clk_pixel)
begin
    hsync <= !mode_active.hsync_positive ^ (hsync_instantaneous && !reset);
    vsync <= !mode_active.vsync_positive ^ (vsync_instantaneous && !reset);
end

// Wrap-around pixel position counters indicating the pixel to be generated by the user in THIS clock and sent out in the NEXT clock.
always_ff @(posedge clk_pixel)
begin
    if (reset)
    begin
        cx <= BIT_WIDTH'(START_X);
        cy <= BIT_HEIGHT'(START_Y);
    end
    else
    begin
        cx <= cx == cx_last ? BIT_WIDTH'(0) : cx + 1'b1;
        cy <= cx == cx_last ? cy == cy_last ? BIT_HEIGHT'(0) : cy + 1'b1 : cy;
    end
end

// See Section 5.2
logic video_data_period = 0;
always_ff @(posedge clk_pixel)
begin
    if (reset)
        video_data_period <= 0;
    else
        video_data_period <= cx < screen_width && cy < screen_height;
end

logic [2:0] mode = 3'd1;
logic [23:0] video_data = 24'd0;
logic [5:0] control_data = 6'd0;
logic [11:0] data_island_data = 12'd0;

logic video_guard = 1;
logic video_preamble = 0;
logic next_line_has_video;
assign next_line_has_video = cy == cy_last || cy < cy_last_active; /* no VG or VP at end of last line */
always_ff @(posedge clk_pixel)
begin
    if (reset)
    begin
        video_guard <= 1;
        video_preamble <= 0;
    end
    else
    begin
        video_guard <= cx >= video_guard_start && next_line_has_video;
        video_preamble <= cx >= video_preamble_start && cx < video_guard_start && next_line_has_video;
    end
end

logic data_island_period_instantaneous;
assign data_island_period_instantaneous = cx >= data_island_start && cx < data_island_end;
logic packet_enable;
assign packet_enable = data_island_period_instantaneous && 5'(cx - data_island_start) == 5'd0;

logic data_island_guard = 0;
logic data_island_preamble = 0;
logic data_island_period = 0;
logic data_island_first = 0;
always_ff @(posedge clk_pixel)
begin
    if (reset)
    begin
        data_island_guard <= 0;
        data_island_preamble <= 0;
        data_island_period <= 0;
        data_island_first <= 0;
    end
    else
    begin
        data_island_guard <= num_packets_alongside > 0 && (
            (cx >= data_island_guard_start && cx < data_island_start) /* leading guard */ ||
            (cx >= data_island_end && cx < data_island_guard_end) /* trailing guard */
        );
        data_island_preamble <= num_packets_alongside > 0 && cx >= data_island_preamble_start && cx < data_island_guard_start;
        data_island_period <= data_island_period_instantaneous;
        data_island_first <= cx == data_island_start;
    end
end

// See Section 5.2.3.4
logic [23:0] header;
logic [55:0] sub [3:0];
logic video_field_end;
assign video_field_end = cx == screen_width - 1'b1 && cy == cy_last_active;
logic [4:0] packet_pixel_counter;
packet_picker #(
    .IT_CONTENT(IT_CONTENT),
    .AUDIO_RATE(AUDIO_RATE),
    .AUDIO_BIT_WIDTH(AUDIO_BIT_WIDTH),
    .VENDOR_NAME(VENDOR_NAME),
    .PRODUCT_DESCRIPTION(PRODUCT_DESCRIPTION),
    .SOURCE_DEVICE_INFORMATION(SOURCE_DEVICE_INFORMATION)
) packet_picker (.clk_pixel(clk_pixel), .clk_audio(clk_audio), .reset(reset), .video_id_code(mode_active.video_id_code), .rgb_quantization_range(mode_active.rgb_quantization_range), .video_field_end(video_field_end), .packet_enable(packet_enable), .packet_pixel_counter(packet_pixel_counter), .audio_sample_word(audio_sample_word), .header(header), .sub(sub));
logic [8:0] packet_data;
packet_assembler packet_assembler (.clk_pixel(clk_pixel), .reset(reset), .data_island_period(data_island_period), .header(header), .sub(sub), .packet_data(packet_data), .counter(packet_pixel_counter));

always_ff @(posedge clk_pixel)
begin
    if (reset)
    begin
        mode <= mode_active.dvi ? 3'd0 : 3'd2;
        video_data <= 24'd0;
        control_data <= 6'd0;
        data_island_data <= 12'd0;
    end
    else
    begin
        video_data <= rgb;
        if (mode_active.dvi)
        begin
            mode <= video_data_period ? 3'd1 : 3'd0;
            control_data <= {4'b0000, {vsync, hsync}}; // ctrl3, ctrl2, ctrl1, ctrl0, vsync, hsync
        end
        else
        begin
            mode <= data_island_guard ? 3'd4 : data_island_period ? 3'd3 : video_guard ? 3'd2 : video_data_period ? 3'd1 : 3'd0;
            control_data <= {{1'b0, data_island_preamble}, {1'b0, video_preamble || data_island_preamble}, {vsync, hsync}}; // ctrl3, ctrl2, ctrl1, ctrl0, vsync, hsync
        end
        data_island_data[11:4] <= packet_data[8:1];
        // D3 of channel 0 is 0 in the first clock of the data island (first packet) and 1 otherwise (HDMI 1.3, Figure 5-3).
        data_island_data[3] <= !data_island_first;
        data_island_data[2] <= packet_data[0];
        data_island_data[1:0] <= {vsync, hsync};
    end
end

// All logic below relates to the production and output of the 10-bit TMDS code.
logic [9:0] tmds_internal [NUM_CHANNELS-1:0] /* verilator public_flat */ ;
genvar i;
generate
    // TMDS code production.
    for (i = 0; i < NUM_CHANNELS; i++)
    begin: tmds_gen
        tmds_channel #(.CN(i)) tmds_channel (.clk_pixel(clk_pixel), .video_data(video_data[i*8+7:i*8]), .data_island_data(data_island_data[i*4+3:i*4]), .control_data(control_data[i*2+1:i*2]), .mode(mode), .tmds(tmds_internal[i]));
    end
endgenerate

serializer #(.NUM_CHANNELS(NUM_CHANNELS), .VIDEO_RATE(VIDEO_RATE)) serializer(.clk_pixel(clk_pixel), .clk_pixel_x5(clk_pixel_x5), .reset(reset), .tmds_internal(tmds_internal), .tmds(tmds), .tmds_clock(tmds_clock));

endmodule
