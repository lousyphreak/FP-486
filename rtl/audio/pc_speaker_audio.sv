module pc_speaker_audio (
    input  wire        wb_clk, speaker, pixel_clk, pixel_reset, sample_tick, measure_tick,
    output logic signed [15:0] pcm = '0
);
    wire speaker_level;
    xpm_cdc_single #(.SRC_INPUT_REG(1), .DEST_SYNC_FF(2)) speaker_crossing (
        .src_clk(wb_clk), .src_in(speaker), .dest_clk(pixel_clk), .dest_out(speaker_level)
    );

    logic [10:0] high_ticks = '0;
    // Eight PCM units per high tick, with six fractional bits in the filter.
    wire signed [20:0] level_q6 = $signed({1'b0, high_ticks, 9'b0});
    logic signed [20:0] lowpass_q6 = '0, dc_q6 = '0;
    wire signed [20:0] lowpass_error = level_q6 - lowpass_q6;
    wire signed [20:0] ac_q6 = lowpass_q6 - dc_q6;

    always_ff @(posedge pixel_clk) begin
        if (pixel_reset) begin
            high_ticks <= '0;
            lowpass_q6 <= '0;
            dc_q6 <= '0;
            pcm <= '0;
        end else if (sample_tick) begin
            high_ticks <= 11'(speaker_level);
            // One-pole filters at approximately 4.5 kHz and 240 Hz.
            lowpass_q6 <= lowpass_q6 + (lowpass_error >>> 1) - (lowpass_error >>> 4);
            dc_q6 <= dc_q6 + (ac_q6 >>> 5);
            pcm <= 16'((ac_q6 + 21'sd32) >>> 6);
        end else if (speaker_level && measure_tick) begin
            high_ticks <= high_ticks + 1'b1;
        end
    end
endmodule
