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
    wire dsp_valid, mpu_valid, ready;
    wire [7:0] dsp_data, mpu_data;
    sbpro_dsp #(.WB_HZ(WB_HZ)) dsp (
        .clk, .reset, .cyc(dsp_cyc), .stb(dsp_cyc), .we, .addr, .sel, .wdata, .ack(dsp_ack), .rdata(dsp_rdata),
        .stereo(1'b0), .irq(), .dreq(), .dack(1'b0), .dma_data(8'h80), .adc_sample(8'h80),
        .dma_write_data(), .pcm(), .midi_valid(dsp_valid), .midi_data(dsp_data), .midi_ready(ready)
    );
    mpu401 #(.CLOCK_HZ(WB_HZ)) mpu (
        .clk, .reset, .cyc(mpu_cyc), .stb(mpu_cyc), .we, .sel(sel[1:0]), .wdata(wdata[15:0]),
        .ack(mpu_ack), .rdata(mpu_rdata), .irq(mpu_irq),
        .midi_valid(mpu_valid), .midi_data(mpu_data), .midi_ready(ready)
    );
    midi_port #(.WB_HZ(WB_HZ)) port (
        .clk, .reset, .dsp_valid, .mpu_valid, .dsp_data, .mpu_data, .ready, .tx, .byte_valid, .byte_data
    );
endmodule
