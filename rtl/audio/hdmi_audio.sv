// The board's sound: the PC speaker, FM, voice, line and CD inputs, mixed at 48 kHz with the
// CT1745 mixer's controls (sb_mixer) for the audio packets of HDMI. The video clocks do not matter
// here, so sound continues while they change.
module hdmi_audio (
    input  wire        clk, reset, speaker,
    input  mixer_pkg::mixer_controls_t controls,
    // The keyboard's Mute key.
    input  wire        board_mute,
    input  wire        fm_valid,
    input  wire signed [15:0] fm_pcm [1:0],
    // The voice (DSP), line (synth) and CD (the CD-ROM drive) inputs each
    // ask their source for one sample per HDMI tick.
    output wire        voice_request,
    input  wire        voice_valid,
    input  wire signed [15:0] voice_pcm [1:0],
    output wire        line_request,
    input  wire        line_valid,
    input  wire signed [15:0] line_pcm [1:0],
    output wire        cd_request,
    input  wire        cd_valid,
    input  wire signed [15:0] cd_pcm [1:0],
    // samples changes well after the falling edge of audio_clk.
    output wire        audio_clk,
    output logic [15:0] samples [1:0]
);
    // At 100 MHz, 1041 2/3 clocks generate each 48 kHz half period.
    localparam logic [10:0] LONG_HALF = 11'd1042;
    logic [10:0] audio_divider = '0;
    logic [1:0] audio_third = '0;
    logic audio_phase = 1'b0, audio_clock_q = 1'b0;
    wire audio_edge = audio_divider == 0;
    // Only the buffer may use audio_clock_q: paths from a clock's own register are not timed.
    wire sample_tick = audio_edge && audio_phase;
    always_ff @(posedge clk) begin
        audio_clock_q <= audio_phase;
        if (audio_edge) begin
            audio_divider <= audio_third == 2 ? LONG_HALF - 2'd2 : LONG_HALF - 2'd1;
            audio_third <= audio_third == 2 ? 2'd0 : audio_third + 1'b1;
            audio_phase <= !audio_phase;
        end else
            audio_divider <= audio_divider - 1'b1;
    end
    BUFG audio_buffer (.I(audio_clock_q), .O(audio_clk));

    wire signed [15:0] speaker_pcm;
    pc_speaker_audio pc_speaker (
        .clk, .reset, .speaker, .sample_tick,
        // Skip the additional cycle of long half periods so every window has equal gain.
        .measure_tick(audio_divider != LONG_HALF - 1'b1), .pcm(speaker_pcm)
    );

    // Each HDMI tick requests the next voice, line and CD samples, which
    // arrive well before the following tick and are mixed then.
    assign voice_request = sample_tick;
    assign line_request = sample_tick;
    assign cd_request = sample_tick;
    logic signed [15:0] voice_sample [1:0], line_sample [1:0], cd_sample [1:0];
    always_ff @(posedge clk)
        if (reset) begin
            voice_sample <= '{default: '0};
            line_sample <= '{default: '0};
            cd_sample <= '{default: '0};
        end else begin
            if (voice_valid) voice_sample <= voice_pcm;
            if (line_valid) line_sample <= line_pcm;
            if (cd_valid) cd_sample <= cd_pcm;
        end

    // Interpolate between the previous and latest OPL3 samples at each HDMI tick.
    // The two clocks share an MMCM, so their sample-rate ratio is fixed.
    localparam real OPL_SAMPLE_CLKS = 100.0e6 / opl3_pkg::CLK_FREQ * opl3_pkg::SAMPLE_CLKS_X7 / 7.0;
    localparam int OPL_PERIOD = $rtoi(OPL_SAMPLE_CLKS);
    localparam int OPL_RECIPROCAL_Q21 = $rtoi(2097152.0 / OPL_SAMPLE_CLKS);   // Rounded down to stay below 1
    logic [10:0] fm_age;
    wire [21:0] fm_scaled_age = fm_age * 11'(OPL_RECIPROCAL_Q21);
    logic signed [11:0] fm_fraction;
    always_ff @(posedge clk) begin
        if (reset || fm_valid) begin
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
    always_ff @(posedge clk)
        mix_tick <= !reset && sample_tick;
    wire signed [15:0] resampled_fm [1:0];
    for (genvar ch = 0; ch < 2; ch++) begin : fm_channel
        logic signed [15:0] previous_fm, latest_fm;
        wire signed [16:0] fm_delta = 17'(latest_fm) - 17'(previous_fm);
        wire signed [28:0] fm_step = fm_delta * fm_fraction;
        assign resampled_fm[ch] = previous_fm + 16'((fm_step + 29'sd1024) >>> 11);
        always_ff @(posedge clk) begin
            if (reset) begin
                previous_fm <= '0;
                latest_fm <= '0;
            end else if (fm_valid) begin
                previous_fm <= latest_fm;
                latest_fm <= fm_pcm[ch];
            end
        end
    end

    audio_mixer mixer (
        .clk, .reset, .tick(mix_tick), .speaker(speaker_pcm),
        .fm(resampled_fm), .voice(voice_sample), .line(line_sample), .cd(cd_sample),
        .master_volume('{controls.master_r, controls.master_l}), .voice_volume('{controls.voice_r, controls.voice_l}),
        .fm_volume('{controls.fm_r, controls.fm_l}), .line_volume('{controls.line_r, controls.line_l}),
        .cd_volume('{controls.cd_r, controls.cd_l}), .treble('{controls.treble_r, controls.treble_l}),
        .bass('{controls.bass_r, controls.bass_l}), .output_gain('{controls.output_gain_r, controls.output_gain_l}),
        .line_switch({controls.output_switches[3], controls.output_switches[4]}),
        .cd_switch({controls.output_switches[1], controls.output_switches[2]}),
        .pcm_filter(controls.pcm_filter), .board_mute, .samples
    );
endmodule
