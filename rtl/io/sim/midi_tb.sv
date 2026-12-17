// Sound Blaster Pro DSP and MPU-401 sharing one MIDI port, for midi_tb.cpp.
module midi_tb (
    input  wire        clk, reset,
    input  wire        dsp_cyc, mpu_cyc, we,
    input  wire [3:2]  addr,
    input  wire [3:0]  sel,
    input  wire [31:0] wdata,
    output wire [31:0] dsp_rdata, mpu_rdata,
    output wire        dsp_ack, mpu_ack, mpu_irq, tx, byte_valid,
    output wire [7:0]  byte_data
);
    localparam int WB_HZ = 3_125_000;
    wire dsp_valid, mpu_valid, ready, mpu_ready;
    wire [7:0] dsp_data, mpu_data;
    sb_dsp #(.WB_HZ(WB_HZ)) dsp (
        .clk, .reset, .cyc(dsp_cyc), .stb(dsp_cyc), .we, .addr, .sel0(sel[0]), .sel2(sel[2]), .sel3(sel[3]),
        .wdata(wdata[7:0]), .reset_wdata(wdata[16]), .ack(dsp_ack), .rdata(dsp_rdata),
        .card_type(4'd6), .sbpro_stereo(1'b0), .dma16_on_dma8(1'b0), .irq(), .irq8_pending(), .irq16_pending(),
        .dreq8(), .dack8(1'b0), .dma8_rdata(8'h80), .dma8_wdata(), .dreq16(), .dack16(1'b0), .dma16_rdata(16'h0),
        .dma16_wdata(), .dac_valid(), .dac_left(), .dac_right(), .dac_phase(), .dac_streaming(), .dac_muted(),
        .midi_valid(dsp_valid), .midi_data(dsp_data), .midi_ready(ready)
    );
    mpu401 #(.CLOCK_HZ(WB_HZ)) mpu (
        .clk, .reset, .cyc(mpu_cyc), .stb(mpu_cyc), .we, .sel(sel[1:0]), .wdata(wdata[15:0]),
        .ack(mpu_ack), .rdata(mpu_rdata), .irq(mpu_irq),
        .midi_valid(mpu_valid), .midi_data(mpu_data), .midi_ready(mpu_ready)
    );
    midi_port #(.WB_HZ(WB_HZ)) port (
        .clk, .reset, .dsp_valid, .mpu_valid, .dsp_data, .mpu_data, .ready, .mpu_ready, .tx, .byte_valid, .byte_data
    );
endmodule
