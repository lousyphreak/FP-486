// sd_host for sd_host_tb.cpp, whose card model drives the other end of the
// CMD and DAT0 lines. The lines are pulled up; the host's output enables are
// visible so the bench can catch both ends driving a line.
module sd_host_tb (
    input  wire         clk, reset,
    output wire         ready,
    output wire [31:0]  last_sector,
    input  wire         start, write,
    input  wire [31:0]  sector,
    input  wire [5:0]   count,
    output wire         done,
    output wire [7:0]   error,
    output wire [11:0]  buffer_addr,
    output wire         buffer_we,
    output wire [31:0]  buffer_wdata,
    input  wire [31:0]  buffer_rdata,
    output wire         sd_clk,
    input  wire         card_cmd_oe, card_cmd_out, card_dat_oe, card_dat_out,
    output wire         cmd_line, dat_line, host_cmd_oe, host_dat_oe
);
    wire sd_cmd, sd_dat0;
    assign sd_cmd = card_cmd_oe ? card_cmd_out : 1'bz;
    assign sd_dat0 = card_dat_oe ? card_dat_out : 1'bz;
    pullup (sd_cmd);
    pullup (sd_dat0);
    sd_host host (
        .clk, .reset, .sd_clk, .sd_cmd, .sd_dat0, .ready, .last_sector, .clock_hz(), .start, .write, .sector,
        .count, .done, .error, .buffer_addr, .buffer_we, .buffer_wdata, .buffer_rdata
    );
    assign cmd_line = sd_cmd;
    assign dat_line = sd_dat0;
    assign host_cmd_oe = host.link.cmd_oe;
    assign host_dat_oe = host.link.dat_oe;
endmodule
