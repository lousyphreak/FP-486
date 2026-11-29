module hdmi_audio (
    input  wire        wb_clk, speaker, pixel_clk, pixel_reset,
    input  wire [5:0]  master_volume, fm_volume, pcm_volume, line_volume,
    input  wire        pcm_filter_bypass,
    // FM is in the pixel clock domain. The DSP supplies signed bytes on WB.
    input  wire        fm_valid,
    input  wire signed [15:0] fm_pcm [1:0],
    input  wire [15:0] dsp_pcm,
    // The line input asks its source for one sample per HDMI tick on WB.
    output wire        line_request,
    input  wire        line_valid,
    input  wire signed [15:0] line_pcm [1:0],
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

    wire [40:0] audio_inputs = {line_volume, dsp_pcm, pcm_filter_bypass, master_volume, fm_volume, pcm_volume};
    logic [40:0] sending = '0;
    wire [40:0] received;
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
    xpm_cdc_handshake #(.WIDTH(41), .DEST_EXT_HSK(0)) audio_crossing (
        .src_clk(wb_clk), .src_in(sending), .src_send(send), .src_rcv(received_ack),
        .dest_clk(pixel_clk), .dest_out(received), .dest_req(), .dest_ack(1'b0)
    );

    logic [24:0] sample_controls;
    logic [1:0] mix_pipeline;
    always_ff @(posedge pixel_clk) begin
        mix_pipeline <= pixel_reset ? 2'b0 : {mix_pipeline[0], sample_tick};
        if (sample_tick)
            sample_controls <= {received[40:35], received[18:0]};
    end
    wire [5:0] line_levels = sample_controls[24:19];

    // Each HDMI tick requests the next line sample, which arrives well
    // before the following tick and is mixed then.
    logic line_toggle = 1'b0;
    always_ff @(posedge pixel_clk)
        if (sample_tick) line_toggle <= !line_toggle;
    wire line_toggle_wb;
    xpm_cdc_single #(.SRC_INPUT_REG(0)) line_request_crossing (
        .src_clk(pixel_clk), .src_in(line_toggle), .dest_clk(wb_clk), .dest_out(line_toggle_wb)
    );
    logic line_toggle_seen = 1'b0;
    always_ff @(posedge wb_clk)
        line_toggle_seen <= line_toggle_wb;
    assign line_request = line_toggle_wb != line_toggle_seen;
    logic [31:0] line_sending = '0;
    logic line_send = 1'b0;
    wire line_received_ack, line_arrived;
    wire [31:0] line_received;
    always_ff @(posedge wb_clk) begin
        if (line_received_ack)
            line_send <= 1'b0;
        else if (!line_send && line_valid) begin
            line_sending <= {line_pcm[1], line_pcm[0]};
            line_send <= 1'b1;
        end
    end
    xpm_cdc_handshake #(.WIDTH(32), .DEST_EXT_HSK(0)) line_crossing (
        .src_clk(wb_clk), .src_in(line_sending), .src_send(line_send), .src_rcv(line_received_ack),
        .dest_clk(pixel_clk), .dest_out(line_received), .dest_req(line_arrived), .dest_ack(1'b0)
    );
    logic signed [15:0] line_samples [1:0];
    always_ff @(posedge pixel_clk) begin
        if (pixel_reset)
            line_samples <= '{default: '0};
        else if (line_arrived)
            {line_samples[1], line_samples[0]} <= line_received;
    end
    wire bypass_filter = sample_controls[18];
    wire [5:0] master_levels = sample_controls[17:12];
    wire [5:0] fm_levels = sample_controls[11:6];
    wire [5:0] voice_levels = sample_controls[5:0];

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

    // Q10 gains for the CT1345's approximate attenuation curve.
    function automatic logic signed [11:0] gain(input logic [2:0] level);
        case (level)
            0: return 12'sd5;
            1: return 12'sd72;
            2: return 12'sd115;
            3: return 12'sd182;
            4: return 12'sd289;
            5: return 12'sd457;
            6: return 12'sd725;
            7: return 12'sd1024;
        endcase
    endfunction

    function automatic logic signed [15:0] scale(input logic signed [15:0] sample,
                                                  input logic [2:0] level);
        logic signed [27:0] product;
        product = sample * gain(level);
        return 16'((product + 28'sd512) >>> 10);
    endfunction

    for (genvar ch = 0; ch < 2; ch++) begin : channel
        localparam int LEVEL_OFFSET = 3 * (1 - ch);
        wire signed [15:0] voice_pcm = {received[19 + ch * 8 +: 8], 8'b0};
        logic signed [21:0] filtered_voice_q6;
        logic signed [15:0] current_voice;
        wire signed [22:0] filter_error = 23'($signed({voice_pcm, 6'b0})) - 23'(filtered_voice_q6);
        wire signed [26:0] filter_delta = 27'sd11 * filter_error;
        wire signed [15:0] voice = bypass_filter ? current_voice : 16'(filtered_voice_q6 >>> 6);
        logic signed [15:0] previous_fm, latest_fm, resampled_fm;
        wire signed [16:0] fm_delta = 17'(latest_fm) - 17'(previous_fm);
        wire signed [28:0] fm_step = fm_delta * fm_fraction;
        // Add 12 dB of FM input gain by using eight fractional bits in the
        // volume product. Keep the full result until the HDMI output clips.
        wire signed [27:0] fm_product = resampled_fm * gain(fm_levels[LEVEL_OFFSET +: 3]);
        wire signed [17:0] fm = 18'((fm_product + 28'sd128) >>> 8);
        logic signed [19:0] mixed;
        wire signed [31:0] master_product = mixed * gain(master_levels[LEVEL_OFFSET +: 3]);
        wire signed [19:0] output_sample = 20'((master_product + 32'sd512) >>> 10);

        always_ff @(posedge pixel_clk) begin
            if (pixel_reset) begin
                filtered_voice_q6 <= '0;
                current_voice <= '0;
                previous_fm <= '0;
                latest_fm <= '0;
                resampled_fm <= '0;
                mixed <= '0;
                samples[ch] <= '0;
            end else begin
                if (fm_valid) begin
                    previous_fm <= latest_fm;
                    latest_fm <= fm_pcm[ch];
                end
                if (sample_tick) begin
                    resampled_fm <= previous_fm + 16'((fm_step + 29'sd1024) >>> 11);
                    current_voice <= voice_pcm;
                    // 11/32 gives a one-pole cutoff near 3.2 kHz at 48 kHz.
                    filtered_voice_q6 <= 22'(27'(filtered_voice_q6) + (filter_delta >>> 5));
                end
                if (mix_pipeline[0])
                    mixed <= 20'(speaker_pcm) + 20'(fm) + 20'(scale(voice, voice_levels[LEVEL_OFFSET +: 3])) +
                             20'(scale(line_samples[ch], line_levels[LEVEL_OFFSET +: 3]));
                if (mix_pipeline[1])
                    samples[ch] <= output_sample > 32767 ? 16'sh7fff :
                                   output_sample < -32768 ? 16'sh8000 : 16'(output_sample);
            end
        end
    end
endmodule
