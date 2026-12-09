module hdmi_audio (
    input  wire        wb_clk, speaker, pixel_clk, pixel_reset,
    // The CT1745 mixer's controls on WB (sb_mixer).
    input  mixer_pkg::mixer_controls_t controls,
    // The keyboard's Mute key.
    input  wire        board_mute,
    // FM is in the pixel clock domain.
    input  wire        fm_valid,
    input  wire signed [15:0] fm_pcm [1:0],
    // The voice (DSP), line (synth) and CD (the CD-ROM drive) inputs each
    // ask their source for one sample per HDMI tick on WB.
    output wire        voice_request,
    input  wire        voice_valid,
    input  wire signed [15:0] voice_pcm [1:0],
    output wire        line_request,
    input  wire        line_valid,
    input  wire signed [15:0] line_pcm [1:0],
    output wire        cd_request,
    input  wire        cd_valid,
    input  wire signed [15:0] cd_pcm [1:0],
    output wire        audio_clk,
    output logic [15:0] samples [1:0]
);
    // At 74.25 MHz, 773 + 7/16 pixel clocks generate each 48 kHz half period.
    localparam logic [9:0] HALF_PERIOD = 10'd773;
    logic [9:0] audio_divider = '0;
    logic [3:0] audio_fraction = '0;
    logic audio_clock_q = 1'b0;
    wire [4:0] next_fraction = {1'b0, audio_fraction} + 5'd7;
    wire audio_edge = audio_divider == 0;
    wire sample_tick = audio_edge && audio_clock_q;
    always_ff @(posedge pixel_clk) begin
        if (pixel_reset) begin
            audio_divider <= '0;
            audio_fraction <= '0;
            audio_clock_q <= 1'b0;
        end else if (audio_edge) begin
            audio_divider <= next_fraction[4] ? HALF_PERIOD : HALF_PERIOD - 1'b1;
            audio_fraction <= next_fraction[3:0];
            audio_clock_q <= !audio_clock_q;
        end else
            audio_divider <= audio_divider - 1'b1;
    end
    BUFG audio_buffer (.I(audio_clock_q), .O(audio_clk));

    wire signed [15:0] speaker_pcm;
    pc_speaker_audio pc_speaker (
        .wb_clk, .speaker, .pixel_clk, .pixel_reset, .sample_tick,
        // Skip the fractional extension cycle so every window has equal gain.
        .measure_tick(audio_divider != HALF_PERIOD), .pcm(speaker_pcm)
    );

    // The controls cross to the pixel clock whenever they change.
    typedef struct packed {
        logic board_mute;
        mixer_pkg::mixer_controls_t controls;
    } audio_inputs_t;
    localparam int INPUT_BITS = $bits(audio_inputs_t);
    wire audio_inputs_t audio_inputs = '{board_mute: board_mute, controls: controls};
    audio_inputs_t sending = '0;
    wire [INPUT_BITS-1:0] received_bits;
    wire audio_inputs_t received = received_bits;
    wire mixer_pkg::mixer_controls_t mix = received.controls;
    logic send = 1'b0;
    wire received_ack;
    always_ff @(posedge wb_clk) begin
        if (received_ack)
            send <= 1'b0;
        else if (!send && sending != audio_inputs) begin
            sending <= audio_inputs;
            send <= 1'b1;
        end
    end
    xpm_cdc_handshake #(.WIDTH(INPUT_BITS), .DEST_EXT_HSK(0)) audio_crossing (
        .src_clk(wb_clk), .src_in(sending), .src_send(send), .src_rcv(received_ack),
        .dest_clk(pixel_clk), .dest_out(received_bits), .dest_req(), .dest_ack(1'b0)
    );

    // Each HDMI tick requests the next voice, line and CD samples, which
    // arrive well before the following tick and are mixed then.
    logic request_toggle = 1'b0;
    always_ff @(posedge pixel_clk)
        if (sample_tick) request_toggle <= !request_toggle;
    wire request_toggle_wb;
    xpm_cdc_single #(.SRC_INPUT_REG(0)) request_crossing (
        .src_clk(pixel_clk), .src_in(request_toggle), .dest_clk(wb_clk), .dest_out(request_toggle_wb)
    );
    logic request_toggle_seen = 1'b0;
    always_ff @(posedge wb_clk)
        request_toggle_seen <= request_toggle_wb;
    assign voice_request = request_toggle_wb != request_toggle_seen;
    assign line_request = voice_request;
    assign cd_request = voice_request;

    wire [2:0] stream_valid = {cd_valid, line_valid, voice_valid};
    wire [31:0] stream_pcm [2:0] = '{{cd_pcm[1], cd_pcm[0]}, {line_pcm[1], line_pcm[0]}, {voice_pcm[1], voice_pcm[0]}};
    logic signed [15:0] stream_samples [2:0][1:0];
    for (genvar i = 0; i < 3; i++) begin : stream
        logic [31:0] sending_pcm = '0;
        logic send_pcm = 1'b0;
        wire received_pcm_ack, arrived;
        wire [31:0] received_pcm;
        always_ff @(posedge wb_clk) begin
            if (received_pcm_ack)
                send_pcm <= 1'b0;
            else if (!send_pcm && stream_valid[i]) begin
                sending_pcm <= stream_pcm[i];
                send_pcm <= 1'b1;
            end
        end
        xpm_cdc_handshake #(.WIDTH(32), .DEST_EXT_HSK(0)) pcm_crossing (
            .src_clk(wb_clk), .src_in(sending_pcm), .src_send(send_pcm), .src_rcv(received_pcm_ack),
            .dest_clk(pixel_clk), .dest_out(received_pcm), .dest_req(arrived), .dest_ack(1'b0)
        );
        always_ff @(posedge pixel_clk) begin
            if (pixel_reset)
                stream_samples[i] <= '{default: '0};
            else if (arrived)
                {stream_samples[i][1], stream_samples[i][0]} <= received_pcm;
        end
    end

    // Interpolate between the previous and latest OPL3 samples at each HDMI tick.
    // The two clocks share an MMCM, so their sample-rate ratio is fixed.
    localparam real OPL_SAMPLE_PIXELS = 74.25e6 * opl3_pkg::CLK_DIV_COUNT / opl3_pkg::CLK_FREQ;
    localparam int OPL_PERIOD = $rtoi(OPL_SAMPLE_PIXELS);
    localparam int OPL_RECIPROCAL_Q21 = $rtoi(2097152.0 / OPL_SAMPLE_PIXELS + 0.5);
    logic [10:0] fm_age;
    wire [21:0] fm_scaled_age = fm_age * 11'(OPL_RECIPROCAL_Q21);
    logic signed [11:0] fm_fraction;
    always_ff @(posedge pixel_clk) begin
        if (pixel_reset || fm_valid) begin
            fm_age <= '0;
            fm_fraction <= '0;
        end else begin
            if (fm_age != 11'(OPL_PERIOD))
                fm_age <= fm_age + 1'b1;
            fm_fraction <= {1'b0, fm_scaled_age[20:10]};
        end
    end

    // The mix runs one clock after the tick, when the PC speaker's sample is ready.
    logic mix_tick;
    always_ff @(posedge pixel_clk)
        mix_tick <= !pixel_reset && sample_tick;
    wire signed [15:0] resampled_fm [1:0];
    for (genvar ch = 0; ch < 2; ch++) begin : fm_channel
        logic signed [15:0] previous_fm, latest_fm;
        wire signed [16:0] fm_delta = 17'(latest_fm) - 17'(previous_fm);
        wire signed [28:0] fm_step = fm_delta * fm_fraction;
        assign resampled_fm[ch] = previous_fm + 16'((fm_step + 29'sd1024) >>> 11);
        always_ff @(posedge pixel_clk) begin
            if (pixel_reset) begin
                previous_fm <= '0;
                latest_fm <= '0;
            end else if (fm_valid) begin
                previous_fm <= latest_fm;
                latest_fm <= fm_pcm[ch];
            end
        end
    end

    audio_mixer mixer (
        .clk(pixel_clk), .reset(pixel_reset), .tick(mix_tick), .speaker(speaker_pcm),
        .fm(resampled_fm), .voice(stream_samples[0]), .line(stream_samples[1]), .cd(stream_samples[2]),
        .master_volume('{mix.master_r, mix.master_l}), .voice_volume('{mix.voice_r, mix.voice_l}),
        .fm_volume('{mix.fm_r, mix.fm_l}), .line_volume('{mix.line_r, mix.line_l}),
        .cd_volume('{mix.cd_r, mix.cd_l}), .treble('{mix.treble_r, mix.treble_l}),
        .bass('{mix.bass_r, mix.bass_l}), .output_gain('{mix.output_gain_r, mix.output_gain_l}),
        .line_switch({mix.output_switches[3], mix.output_switches[4]}),
        .cd_switch({mix.output_switches[1], mix.output_switches[2]}),
        .pcm_filter(mix.pcm_filter), .board_mute(received.board_mute), .samples
    );
endmodule
