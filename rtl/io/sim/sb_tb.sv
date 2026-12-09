// The Sound Blaster DSP and mixer for sb_tb.cpp, with the board's I/O decode
// for 220h-22Fh and 52Ch, and the internal signals the testbench compares
// against the DOSBox reference.
module sb_tb #(parameter int CLOCK_HZ = 100_000_000) (
    input  wire        clk, reset, config_reset, cyc, stb, we, mpu_irq, midi_ready, volume_up, volume_down,
    input  wire [15:2] addr,
    input  wire [3:0]  sel,
    input  wire [31:0] wdata,
    output wire        ack,
    output wire [31:0] rdata,
    output wire        irq, irq8_pending, irq16_pending,
    output wire        dreq8, dreq16,
    input  wire        dack8, dack16,
    input  wire [7:0]  dma8_rdata,
    input  wire [15:0] dma16_rdata,
    output wire [7:0]  dma8_wdata,
    output wire [15:0] dma16_wdata,
    output wire        dac_valid, dac_streaming, dac_muted,
    output wire [15:0] dac_left, dac_right, dac_phase,
    output wire        midi_valid,
    output wire [7:0]  midi_data,
    output wire [3:0]  card_type, irq_select,
    output wire [2:0]  dma8_channel, dma16_channel,
    output wire [4:0]  master_l, master_r, voice_l, voice_r, fm_l, fm_r, line_l, line_r, cd_l, cd_r,
                       output_switches,
    output wire [1:0]  output_gain_l, output_gain_r,
    output wire [3:0]  treble_l, treble_r, bass_l, bass_r,
    output wire        pcm_stereo, pcm_filter,
    // Internal state.
    output wire        frame_ready, frame_input, busy, highspeed, input_mode, identify_pending, unit, late,
    output wire        speaker_on, frame_done, block_end, pcm, phase_hold,
    output wire [15:0] frame_left, frame_right,
    output wire [31:0] frame_increment,
    output wire [2:0]  run, format
);
    wire [15:0] port = {addr, 2'b00};
    wire mixer_cyc = cyc && port == 16'h0224 && |sel[1:0];
    wire dsp_cyc = cyc && (((port == 16'h0224 || port == 16'h0228) && sel[2]) ||
                           (port == 16'h022c && |(sel & 4'b1101)));
    wire config_cyc = cyc && port == 16'h052c;
    wire mixer_ack, config_ack, dsp_ack;
    wire [31:0] mixer_rdata, config_rdata, dsp_rdata;
    assign ack = mixer_ack || config_ack || dsp_ack;
    assign rdata = (mixer_cyc ? mixer_rdata : 32'hffffffff) & (dsp_cyc ? dsp_rdata : 32'hffffffff) &
                   (config_cyc ? config_rdata : 32'hffffffff);

    mixer_pkg::mixer_controls_t controls;
    assign {master_l, master_r, voice_l, voice_r, fm_l, fm_r, line_l, line_r, cd_l, cd_r, output_switches,
            output_gain_l, output_gain_r, treble_l, treble_r, bass_l, bass_r, pcm_filter} = controls;
    sb_mixer mixer (
        .clk, .reset, .config_reset, .cyc(mixer_cyc), .config_cyc, .stb, .we, .sel(sel[1:0]), .wdata(wdata[15:0]),
        .ack(mixer_ack), .config_ack, .rdata(mixer_rdata), .config_rdata,
        .irq8_pending, .irq16_pending, .mpu_irq, .volume_up, .volume_down,
        .card_type, .irq_select, .dma8_channel, .dma16_channel,
        .controls, .pcm_stereo
    );
    sb_dsp #(.WB_HZ(CLOCK_HZ)) dsp (
        .clk, .reset, .cyc(dsp_cyc), .stb, .we, .addr(addr[3:2]), .sel0(sel[0]), .sel2(sel[2]), .sel3(sel[3]),
        .wdata(wdata[7:0]), .reset_wdata(wdata[16]), .ack(dsp_ack), .rdata(dsp_rdata),
        .card_type, .sbpro_stereo(pcm_stereo), .dma16_on_dma8(dma16_channel == dma8_channel),
        .irq, .irq8_pending, .irq16_pending,
        .dreq8, .dack8, .dma8_rdata, .dma8_wdata, .dreq16, .dack16, .dma16_rdata, .dma16_wdata,
        .dac_valid, .dac_left, .dac_right, .dac_phase, .dac_streaming, .dac_muted,
        .midi_valid, .midi_data, .midi_ready
    );
    assign frame_ready = dsp.frame_ready;
    assign frame_input = dsp.frame_input;
    assign frame_left = dsp.frame_left;
    assign frame_right = dsp.frame_right;
    assign busy = dsp.busy;
    assign highspeed = dsp.highspeed;
    assign input_mode = dsp.input_mode;
    assign identify_pending = dsp.identify_pending;
    assign unit = dsp.unit;
    assign late = dsp.late;
    assign speaker_on = dsp.speaker_on;
    assign frame_done = dsp.frame_done;
    assign block_end = dsp.block_end;
    assign pcm = dsp.pcm;
    assign phase_hold = dsp.phase_hold || dsp.divide_busy;
    assign frame_increment = dsp.frame_increment;
    assign run = dsp.run;
    assign format = dsp.format;
endmodule
