// Mixes one 48 kHz HDMI sample per channel ([0] left, [1] right) at each
// tick with the CT1745 mixer's controls, as Creative's Sound Blaster Series
// Hardware Programming Guide describes them:
// - 5-bit master, voice, FM, line and CD volumes: 0 to 31 is -62 dB to 0 dB
//   in 2 dB steps.
// - Output switches 3Ch bit 4 (line left) and bit 3 (line right) connect the
//   line input to the output mixer, bit 2 (CD left) and bit 1 (CD right)
//   the CD input.
// - 2-bit output gain: x1, x2, x4 or x8.
// - 4-bit treble and bass: 0 to 7 is -14 dB to 0 dB and 8 to 15 is 0 dB to
//   +14 dB, in 2 dB steps.
// The guide gives no corner frequencies. Bass and treble are symmetric
// first-order shelves with midpoints at 350 Hz and 3.5 kHz, the corners
// 86Box uses for the CT1745: a shelf of gain G is x + (G - 1) lowpass(x) for
// bass and x + (G - 1) (x - lowpass(x)) for treble, with one-pole lowpass
// filters at 350 Hz / sqrt(G) and 3.5 kHz * sqrt(G) by the bilinear
// transform.
//
// board_mute (the keyboard's Mute key, media_keys.sv) silences the output.
// The CT1745 has no master mute, so the guest neither sees nor resets it.
//
// The PC speaker enters at a fixed level. FM has 12 dB of input gain over
// voice, line and CD, as before. Voice reaches the mixer through a coupling
// capacitor, as on the cards: the DSP holds its DAC at the last sample after
// a transfer, and the card passes no such level on. A one-pole DC estimate
// (2^-12 per sample, a corner near 1.9 Hz) is subtracted, so a held level
// fades with an 85 ms time constant. pcm_filter applies the SB Pro's one-pole
// 3.2 kHz output filter to voice after that. Sums keep 18 dB of headroom with 4 fractional bits
// until the output saturates to 16 bits.
module audio_mixer (
    input  wire        clk, reset, tick,
    input  wire signed [15:0] speaker,
    input  wire signed [15:0] fm [1:0],
    input  wire signed [15:0] voice [1:0],
    input  wire signed [15:0] line [1:0],
    input  wire signed [15:0] cd [1:0],
    input  wire [4:0]  master_volume [1:0], voice_volume [1:0], fm_volume [1:0], line_volume [1:0],
    input  wire [4:0]  cd_volume [1:0],
    input  wire        board_mute,
    input  wire [1:0]  line_switch, cd_switch,
    input  wire [1:0]  output_gain [1:0],
    input  wire [3:0]  treble [1:0], bass [1:0],
    input  wire        pcm_filter,
    output logic [15:0] samples [1:0]
);
    // Q15 volumes, 2 dB per step.
    function automatic logic signed [16:0] volume(input logic [4:0] level);
        case (level)
            0: return 17'sd26;       1: return 17'sd33;       2: return 17'sd41;       3: return 17'sd52;
            4: return 17'sd65;       5: return 17'sd82;       6: return 17'sd104;      7: return 17'sd130;
            8: return 17'sd164;      9: return 17'sd207;      10: return 17'sd260;     11: return 17'sd328;
            12: return 17'sd413;     13: return 17'sd519;     14: return 17'sd654;     15: return 17'sd823;
            16: return 17'sd1036;    17: return 17'sd1305;    18: return 17'sd1642;    19: return 17'sd2068;
            20: return 17'sd2603;    21: return 17'sd3277;    22: return 17'sd4125;    23: return 17'sd5193;
            24: return 17'sd6538;    25: return 17'sd8231;    26: return 17'sd10362;   27: return 17'sd13045;
            28: return 17'sd16423;   29: return 17'sd20675;   30: return 17'sd26029;   31: return 17'sd32768;
        endcase
    endfunction

    // Shelf gain minus one, Q14. Levels 7 and 8 are flat.
    function automatic logic signed [17:0] shelf_gain(input logic [3:0] level);
        case (level)
            0: return -18'sd13115;   1: return -18'sd12269;   2: return -18'sd11203;   3: return -18'sd9861;
            4: return -18'sd8173;    5: return -18'sd6046;    6: return -18'sd3370;    7: return 18'sd0;
            8: return 18'sd0;        9: return 18'sd4242;     10: return 18'sd9583;    11: return 18'sd16306;
            12: return 18'sd24771;   13: return 18'sd35427;   14: return 18'sd48842;   15: return 18'sd65731;
        endcase
    endfunction

    // Lowpass coefficients 2K / (1 + K), Q17, K = tan(pi * corner / 48 kHz).
    function automatic logic signed [17:0] bass_pole(input logic [3:0] level);
        case (level)
            0: return 18'sd12799;    1: return 18'sd11466;    2: return 18'sd10266;    3: return 18'sd9188;
            4: return 18'sd8219;     5: return 18'sd7350;     6: return 18'sd6570;     7: return 18'sd5872;
            8: return 18'sd5872;     9: return 18'sd5246;     10: return 18'sd4685;    11: return 18'sd4184;
            12: return 18'sd3735;    13: return 18'sd3334;    14: return 18'sd2976;    15: return 18'sd2655;
        endcase
    endfunction

    function automatic logic signed [17:0] treble_pole(input logic [3:0] level);
        case (level)
            0: return 18'sd24411;    1: return 18'sd27104;    2: return 18'sd30063;    3: return 18'sd33307;
            4: return 18'sd36859;    5: return 18'sd40738;    6: return 18'sd44966;    7: return 18'sd49566;
            8: return 18'sd49566;    9: return 18'sd54561;    10: return 18'sd59975;   11: return 18'sd65835;
            12: return 18'sd72171;   13: return 18'sd79018;   14: return 18'sd86420;   15: return 18'sd94435;
        endcase
    endfunction

    // Saturates a Q4 value to +/-8 full scale.
    function automatic logic signed [23:0] headroom(input logic signed [31:0] value);
        if (value > 32'sh7fffff) return 24'sh7fffff;
        if (value < -32'sh800000) return -24'sh800000;
        return 24'(value);
    endfunction

    logic [11:0] stage;
    always_ff @(posedge clk)
        stage <= reset ? '0 : {stage[10:0], tick};

    for (genvar ch = 0; ch < 2; ch++) begin : channel
        logic [4:0] master_level, voice_level, fm_level, line_level, cd_level;
        logic board_off;
        logic [1:0] gain_shift;
        logic [3:0] treble_level, bass_level;
        logic line_on, cd_on, filter_on;
        logic signed [15:0] speaker_s, fm_s, line_s, cd_s;
        // The coupling capacitor: the voice input less its DC level, which
        // has 16 fractional bits. A step across full scale needs 17 bits.
        logic signed [32:0] voice_dc_q16;
        wire signed [33:0] dc_error = 34'($signed({voice[ch], 16'b0})) - 34'(voice_dc_q16);
        wire signed [16:0] coupled_voice = 17'(voice[ch]) - 17'((voice_dc_q16 + 33'sd32768) >>> 16);
        logic signed [16:0] voice_s;
        // The SB Pro filter, as a one-pole lowpass with six fractional bits.
        logic signed [22:0] filtered_voice_q6;
        wire signed [23:0] filter_error = 24'($signed({coupled_voice, 6'b0})) - 24'(filtered_voice_q6);
        wire signed [27:0] filter_delta = 28'sd11 * filter_error;
        wire signed [16:0] voice_in = filter_on ? 17'(filtered_voice_q6 >>> 6) : voice_s;
        logic signed [32:0] fm_product, voice_product, line_product, cd_product;
        logic signed [15:0] speaker_d;
        logic signed [23:0] mixed;
        logic signed [39:0] master_product;
        logic signed [23:0] direct, direct_d, previous, bass_out, bass_d, bass_d2, bass_previous;
        logic signed [41:0] bass_lowpass, treble_lowpass;
        logic signed [42:0] bass_product, treble_product;
        logic signed [24:0] highpass;
        wire signed [24:0] bass_average = (25'(direct) + 25'(previous)) >>> 1;
        wire signed [24:0] bass_error = bass_average - 25'(bass_lowpass >>> 17);
        wire signed [24:0] treble_average = (25'(bass_out) + 25'(bass_previous)) >>> 1;
        wire signed [24:0] treble_error = treble_average - 25'(treble_lowpass >>> 17);
        logic signed [23:0] treble_out;
        wire signed [27:0] boosted = 28'(treble_out) <<< gain_shift;
        wire signed [27:0] rounded = (boosted + 28'sd8) >>> 4;

        always_ff @(posedge clk) begin
            if (reset) begin
                voice_dc_q16 <= '0;
                filtered_voice_q6 <= '0;
                direct <= '0;
                previous <= '0;
                bass_out <= '0;
                bass_previous <= '0;
                bass_lowpass <= '0;
                treble_lowpass <= '0;
                samples[ch] <= '0;
            end else begin
                // Tick: controls and inputs.
                if (tick) begin
                    master_level <= master_volume[ch];
                    board_off <= board_mute;
                    voice_level <= voice_volume[ch];
                    fm_level <= fm_volume[ch];
                    line_level <= line_volume[ch];
                    line_on <= line_switch[ch];
                    cd_level <= cd_volume[ch];
                    cd_on <= cd_switch[ch];
                    filter_on <= pcm_filter;
                    gain_shift <= output_gain[ch];
                    treble_level <= treble[ch];
                    bass_level <= bass[ch];
                    speaker_s <= speaker;
                    fm_s <= fm[ch];
                    line_s <= line[ch];
                    cd_s <= cd[ch];
                    voice_s <= coupled_voice;
                    voice_dc_q16 <= 33'(34'(voice_dc_q16) + (dc_error >>> 12));
                    // 11/32 gives a one-pole cutoff near 3.2 kHz at 48 kHz.
                    filtered_voice_q6 <= 23'(28'(filtered_voice_q6) + (filter_delta >>> 5));
                end
                // Source volumes.
                if (stage[0]) begin
                    fm_product <= fm_s * volume(fm_level);
                    voice_product <= voice_in * volume(voice_level);
                    line_product <= line_on ? line_s * volume(line_level) : 33'sd0;
                    cd_product <= cd_on ? cd_s * volume(cd_level) : 33'sd0;
                    speaker_d <= speaker_s;
                end
                // The mix in Q4.
                if (stage[1])
                    mixed <= 24'((35'($signed({speaker_d, 15'b0})) + (35'(fm_product) <<< 2) +
                                  35'(voice_product) + 35'(line_product) + 35'(cd_product) + 35'sd1024) >>> 11);
                if (stage[2])
                    master_product <= board_off ? 40'sd0 : mixed * volume(master_level);
                if (stage[3]) begin
                    direct <= 24'((master_product + 40'sd16384) >>> 15);
                    previous <= direct;
                end
                // Bass: lowpass, then the shelf.
                if (stage[4]) begin
                    bass_lowpass <= bass_lowpass + 42'(bass_error * bass_pole(bass_level));
                    direct_d <= direct;
                end
                if (stage[5])
                    bass_product <= shelf_gain(bass_level) * 25'(bass_lowpass >>> 17);
                if (stage[6]) begin
                    bass_out <= headroom(32'(direct_d) + 32'((bass_product + 43'sd8192) >>> 14));
                    bass_previous <= bass_out;
                end
                // Treble: lowpass, then the shelf on what is above it.
                if (stage[7]) begin
                    treble_lowpass <= treble_lowpass + 42'(treble_error * treble_pole(treble_level));
                    bass_d <= bass_out;
                end
                if (stage[8]) begin
                    highpass <= 25'(bass_d) - 25'(treble_lowpass >>> 17);
                    bass_d2 <= bass_d;
                end
                if (stage[9])
                    treble_product <= shelf_gain(treble_level) * highpass;
                if (stage[10])
                    treble_out <= headroom(32'(bass_d2) + 32'((treble_product + 43'sd8192) >>> 14));
                // Output gain, then 16 bits.
                if (stage[11])
                    samples[ch] <= rounded > 28'sd32767 ? 16'sh7fff : rounded < -28'sd32768 ? 16'sh8000 : 16'(rounded);
            end
        end
    end
endmodule
