// The CT1745 mixer's controls as sb_mixer drives them and audio_mixer
// applies them: one bundle from the Sound Blaster to the HDMI audio path.
package mixer_pkg;
    typedef struct packed {
        // 5-bit volumes: 0 to 31 is -62 dB to 0 dB in 2 dB steps.
        logic [4:0] master_l, master_r, voice_l, voice_r, fm_l, fm_r, line_l, line_r, cd_l, cd_r;
        // 3Ch: bits 4 and 3 connect line left and right, bits 2 and 1 CD
        // left and right.
        logic [4:0] output_switches;
        logic [1:0] output_gain_l, output_gain_r;
        logic [3:0] treble_l, treble_r, bass_l, bass_r;
        // The SB Pro output low-pass filter: SB Pro 2 with 0Eh bit 5 clear.
        logic       pcm_filter;
    } mixer_controls_t;
endpackage
