// SPDX-License-Identifier: GPL-2.0-or-later
// Derived from Nuked-MT32, Copyright (C) 2024-2026 nukeykt.
//
// MT-32 sound section: the LA32, the reverb chip and the output mix, with
// the CPU-side decode of their registers.
//
// Time advances in partials. Each accepted step commits the next LA32
// partial and the reverb chip's two steps for that partial; step_ready
// returns when both are committed. Between steps both chips compute the
// next partial ahead without changing any state, so a step that comes 18 or
// more clocks after the previous one completes in its own clock for a
// synthesized partial and about six clocks plus the PCM reads for a PCM
// partial (the reads start in the step clock; pcm_valid may rise in it).
// CPU accesses are accepted only while idle, so an access takes effect after
// the partial that completed last and before the next one, whatever the PCM
// latency; a write that could change the next partial restarts its
// look-ahead. Reproducing the reference timing requires the CPU to run its
// share of each partial (11.72 CPU clocks of 12 MHz) after that partial
// completes and before the next step: the reference runs the CPU after every
// partial. A bus request takes priority over a step presented on the same
// clock.
//
// The mix of sample n uses the PWM volume after the CPU's share of partial
// 31, so it starts when the step of partial 0 of sample n + 1 is accepted. Its
// 121 clocks end long before the steps that replace its inputs: partial 24
// for the reverb output and partial 31 for the dry channels.
// sh3 is the LA32 sample phase input of the CPU (la32_sh3 in the reference):
// low from the step of partial 16, high from the step of partial 0 once a
// sample has completed.
//
// gen1 selects the first-generation MT-32 board. Its C8095 has a 16-bit bus
// with the LA32 on the low byte lane and the LA32's A0 on the CPU's A1, so
// LA32 register n sits at 0x0C00 + 2n and odd addresses do nothing. It feeds
// the reverb chip the LA32 output without the DAC bit shift (see mt32_mix).
module la32_sound (
    input  wire        clk, reset,
    input  wire        pcm_1mib, gen1,
    input  wire        step_valid,
    output wire        step_ready,
    output wire [4:0]  partial,
    // CPU bus: 16-bit CPU address. Decodes the LA32 (0x0C00-0x0FFF) and the
    // reverb control writes (0x0200-0x027F, 0x0400-0x047F, 0x0800-0x087F).
    // Other addresses complete with no effect and read 0xff.
    input  wire        bus_valid, bus_write,
    input  wire [15:0] bus_address,
    input  wire [7:0]  bus_wdata,
    output wire        bus_ready,
    output wire [7:0]  bus_rdata,
    output wire        irq,
    output logic       sh3,
    input  wire [7:0]  pwm,
    // PCM ROM, see la32.
    output wire        pcm_valid,
    output wire [19:0] pcm_address,
    input  wire        pcm_ready,
    input  wire [15:0] pcm_data,
    // Reverb program ROM and delay memory, see mt32_reverb.
    output wire [14:2] image_address,
    input  wire [31:0] image_rdata,
    output wire [13:0] delay_address_a, delay_address_b,
    output wire        delay_write_a, delay_write_b,
    output wire [15:0] delay_wdata_a, delay_wdata_b,
    input  wire [15:0] delay_rdata_a, delay_rdata_b,
    // 32 kHz output.
    output wire        sample_valid,
    output wire signed [15:0] sample_left, sample_right
);
    wire la32_busy, rv_busy;
    wire signed [15:0] dry [4];
    wire signed [15:0] rv_out0, rv_out1;
    wire [7:0] irq_status;
    logic signed [15:0] mix_dry [4];
    logic have_sample;

    wire idle = !la32_busy && !rv_busy;
    assign bus_ready = idle;
    assign step_ready = idle && !bus_valid;
    wire step = step_valid && step_ready;
    wire access = bus_valid && idle;

    wire la32_select = bus_address[15:10] == 6'b000011;
    wire [8:0] rv_page = bus_address[15:7];
    wire rv_select = rv_page == 9'd4 || rv_page == 9'd8 || rv_page == 9'd16;
    wire [1:0] rv_reg = rv_page == 9'd4 ? 2'd0 : rv_page == 9'd8 ? 2'd1 : 2'd2;
    wire [8:0] la32_address = gen1 ? bus_address[9:1] : bus_address[8:0];
    wire la32_lane = !gen1 || !bus_address[0];
    assign bus_rdata = la32_select && la32_lane && la32_address[8:6] != 3'b111 ? irq_status : 8'hff;

    // output_expand in the reference.
    function automatic logic signed [15:0] expand(input logic signed [15:0] s);
        return {s[15], s[13:0], s[14]};
    endfunction

    la32 core (
        .clk, .reset, .pcm_1mib, .start(step), .busy(la32_busy), .partial,
        .reg_write(access && bus_write && la32_select && la32_lane), .reg_address(la32_address),
        .reg_wdata(bus_wdata), .irq, .irq_status,
        .pcm_valid, .pcm_address, .pcm_ready, .pcm_data, .dry
    );

    mt32_reverb reverb (
        .clk, .reset, .image_address, .image_rdata, .delay_address_a, .delay_address_b,
        .delay_write_a, .delay_write_b, .delay_wdata_a, .delay_wdata_b, .delay_rdata_a, .delay_rdata_b,
        .start(step), .input4(gen1 ? dry[2] : expand(dry[2])), .input20(gen1 ? dry[0] : expand(dry[0])),
        .busy(rv_busy),
        .ctrl_write(access && bus_write && rv_select), .ctrl_select(rv_reg), .ctrl_data(bus_wdata),
        .out0(rv_out0), .out1(rv_out1)
    );

    mt32_mix mix (
        .clk, .reset, .start(step && partial == 5'd0 && have_sample), .dry(mix_dry),
        .reverb0(rv_out0), .reverb1(rv_out1), .pwm, .gen1,
        .valid(sample_valid), .left(sample_left), .right(sample_right)
    );

    always_ff @(posedge clk) begin
        if (reset) begin
            have_sample <= 1'b0;
            sh3 <= 1'b0;
            mix_dry <= '{default: '0};
        end else begin
            // The dry channels of the previous sample, before partial 31
            // replaces them.
            if (step && partial == 5'd31) mix_dry <= dry;
            if (step && partial == 5'd31) have_sample <= 1'b1;
            if (step && partial == 5'd16) sh3 <= 1'b0;
            if (step && partial == 5'd0 && have_sample) sh3 <= 1'b1;
        end
    end
endmodule
