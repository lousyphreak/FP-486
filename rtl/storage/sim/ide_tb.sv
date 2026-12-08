// ide_disk for ide_tb.cpp, with the command step and the reset timer
// visible so the test bench knows when the drive is waiting.
module ide_tb #(
    parameter int CLOCK_HZ = 100_000_000
) (
    input  wire         clk, reset,
    input  wire         cmd_cyc, ctrl_cyc, stb, we, addr,
    input  wire [3:0]   sel,
    input  wire [31:0]  wdata,
    output wire         ack,
    output wire [31:0]  rdata,
    output wire         irq,
    input  wire         mount, invalidate,
    input  wire [31:0]  image_sectors,
    output wire         sd_req, sd_write,
    output wire [31:0]  sd_lba,
    output wire [5:0]   sd_count,
    input  wire         sd_accept, sd_done,
    input  wire [7:0]   sd_error,
    input  wire [11:0]  sd_buf_addr,
    input  wire         sd_buf_we,
    input  wire [31:0]  sd_buf_wdata,
    output wire [31:0]  sd_buf_rdata,
    output wire         busy, resetting,
    output wire [2:0]   phase,
    output wire [23:0]  reset_count,
    output wire [15:0]  delay,
    output wire [7:0]   status,
    output wire         srst
);
    ide_disk #(.CLOCK_HZ(CLOCK_HZ)) dut (.*);
    assign phase = dut.phase;
    assign reset_count = dut.reset_count;
    assign delay = dut.delay;
    assign status = dut.status;
    assign srst = dut.srst;
endmodule
