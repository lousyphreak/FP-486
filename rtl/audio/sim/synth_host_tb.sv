// SPDX-License-Identifier: GPL-2.0-or-later
//
// The synth host with taps on its cores for the C++ driver.
module synth_host_tb (
    input  wire         clk, reset,
    input  wire         io_cyc, io_stb, io_we,
    input  wire [3:2]   io_addr,
    input  wire [3:0]   io_sel,
    input  wire [31:0]  io_wdata,
    output wire         io_ack,
    output wire [31:0]  io_rdata,
    input  wire         midi_valid,
    input  wire [7:0]   midi_data,
    output wire         ddr_cyc, ddr_stb, ddr_we,
    output wire [27:4]  ddr_addr,
    output wire [15:0]  ddr_sel,
    output wire [127:0] ddr_wdata,
    input  wire         ddr_stall, ddr_ack,
    input  wire [127:0] ddr_rdata,
    output wire         pcm_valid,
    output wire signed [15:0] pcm_left, pcm_right,
    output wire [2:0]   model,
    output wire [4:0]   voice_slots,
    output wire         la32,
    output wire         running,
    output wire         la32_sample_start,
    output wire         gp_write,
    output wire [5:0]   gp_addr,
    output wire [7:0]   gp_data,
    output wire         rom_valid, rom_ready,
    output wire [21:0]  rom_addr,
    output wire [31:0]  rom_data
);
    synth_host host (.*);
    assign la32_sample_start = host.core.la.synth.sample_start;
    assign gp_write = host.core.gs.synth.gp_write;
    assign gp_addr = host.core.gs.synth.gp_addr;
    assign gp_data = host.core.gs.synth.gp_data;
    assign rom_valid = host.core.word_valid;
    assign rom_ready = host.core.word_ready;
    assign rom_addr = {host.core.word_addr, 2'b00};
    assign rom_data = host.core.word_data;
endmodule
