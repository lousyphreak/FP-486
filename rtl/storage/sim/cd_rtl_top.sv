// SPDX-License-Identifier: GPL-2.0-or-later
// The CD-ROM drive as the RTL test bench (cd_rtl.cpp) runs it: cdrom_drive
// with its audio output (cd_audio), which its firmware programs through the
// drive's audio register port, as qmtech_486 connects them. The drive's data
// reads and the audio output's reads are separate card ports, as on
// sd_disk.
module cd_rtl_top #(
    parameter FIRMWARE = "cdrom_firmware.mem"
) (
    input  wire         clk, reset,
    input  wire         cyc, stb, we,
    input  wire [1:0]   region,
    input  wire         addr,
    input  wire [3:0]   sel,
    input  wire [31:0]  wdata,
    output wire         ack,
    output wire [31:0]  rdata,
    output wire         irq,
    output wire         sd_req,
    output wire [31:0]  sd_lba,
    output wire [5:0]   sd_count,
    input  wire         sd_accept, sd_done,
    input  wire [7:0]   sd_error,
    input  wire [11:0]  sd_buf_addr,
    input  wire         sd_buf_we,
    input  wire [31:0]  sd_buf_wdata,
    input  wire         mount,
    input  wire [31:0]  image_sectors,
    input  wire         master_enable,
    output wire         mem_req, mem_we,
    output wire [31:4]  mem_addr,
    output wire [127:0] mem_wdata,
    output wire [15:0]  mem_sel,
    input  wire         mem_ack,
    input  wire [127:0] mem_rdata,
    input  wire         freeze_usec,
    input  wire [1:0]   timer_fire,
    output wire [1:0]   timers_armed,
    output wire         firmware_busy,
    output wire         trap,
    output wire         watchdog,
    // The audio output's card port and samples.
    output wire         audio_req,
    output wire [31:0]  audio_lba,
    output wire [5:0]   audio_count,
    input  wire         audio_accept, audio_done,
    input  wire [7:0]   audio_error,
    input  wire [11:0]  audio_buf_addr,
    input  wire         audio_buf_we,
    input  wire [31:0]  audio_buf_wdata,
    input  wire         sim_tick,
    output wire         sample_valid,
    output wire signed [15:0] sample_left, sample_right, raw_left, raw_right,
    output wire         audio_ready, audio_events, audio_playing, audio_dry,
    // The firmware's writes to the audio output's registers.
    output wire         audio_we,
    output wire [2:0]   audio_waddr,
    output wire [31:0]  audio_wdata
);
    wire [2:0] audio_raddr;
    wire [31:0] audio_rdata;
    cdrom_drive #(.FIRMWARE(FIRMWARE)) drive (
        .clk, .reset, .cyc, .stb, .we, .region, .addr, .sel, .wdata, .ack, .rdata, .irq,
        .sd_req, .sd_lba, .sd_count, .sd_accept, .sd_done, .sd_error, .sd_buf_addr, .sd_buf_we, .sd_buf_wdata,
        .mount, .image_sectors, .master_enable, .mem_req, .mem_we, .mem_addr, .mem_wdata, .mem_sel, .mem_ack,
        .mem_rdata, .freeze_usec, .timer_fire, .timers_armed, .firmware_busy,
        .audio_we, .audio_waddr, .audio_raddr, .audio_wdata, .audio_rdata, .trap, .watchdog
    );
    cd_audio player (
        .clk, .reset, .reg_we(audio_we), .reg_waddr(audio_waddr), .reg_raddr(audio_raddr),
        .reg_wdata(audio_wdata), .reg_rdata(audio_rdata),
        .sd_req(audio_req), .sd_lba(audio_lba), .sd_count(audio_count), .sd_accept(audio_accept),
        .sd_done(audio_done), .sd_error(audio_error), .sd_buf_addr(audio_buf_addr), .sd_buf_we(audio_buf_we),
        .sd_buf_wdata(audio_buf_wdata), .sample_valid, .sample_left, .sample_right, .sample_phase(),
        .sim_tick_en(1'b1), .sim_tick, .raw_left, .raw_right, .ready(audio_ready), .events(audio_events),
        .playing(audio_playing), .dry(audio_dry)
    );
endmodule
