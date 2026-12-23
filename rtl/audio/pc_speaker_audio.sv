module pc_speaker_audio (
    input  wire        clk, reset, speaker, sample_tick, measure_tick,
    output logic signed [15:0] pcm = '0
);
    logic [11:0] high_ticks = '0;           // Up to 2082 of a sample
    // Six PCM units per high tick, with six fractional bits in the filter.
    wire signed [20:0] level_q6 = $signed({1'b0, high_ticks, 8'b0}) + $signed({2'b0, high_ticks, 7'b0});
    logic signed [20:0] lowpass_q6 = '0, dc_q6 = '0;
    wire signed [20:0] lowpass_error = level_q6 - lowpass_q6;
    wire signed [20:0] ac_q6 = lowpass_q6 - dc_q6;

    always_ff @(posedge clk) begin
        if (reset) begin
            high_ticks <= '0;
            lowpass_q6 <= '0;
            dc_q6 <= '0;
            pcm <= '0;
        end else if (sample_tick) begin
            high_ticks <= 12'(speaker);
            // One-pole filters at approximately 4.5 kHz and 240 Hz.
            lowpass_q6 <= lowpass_q6 + (lowpass_error >>> 1) - (lowpass_error >>> 4);
            dc_q6 <= dc_q6 + (ac_q6 >>> 5);
            pcm <= 16'((ac_q6 + 21'sd32) >>> 6);
        end else if (speaker && measure_tick) begin
            high_ticks <= high_ticks + 1'b1;
        end
    end
endmodule
