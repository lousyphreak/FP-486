// ide_disk and ide_busmaster for ide_tb.cpp, with the command step and the
// reset timer visible so the test bench knows when the drive is waiting.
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
    // The bus master's registers (bm_addr: dword in the 16-byte block) and
    // its memory line port.
    input  wire         bm_cyc, master_enable,
    input  wire [1:0]   bm_addr,
    output wire         bm_ack,
    output wire [31:0]  bm_rdata,
    output wire         mem_req, mem_we,
    output wire [31:4]  mem_addr,
    output wire [127:0] mem_wdata,
    output wire [15:0]  mem_sel,
    input  wire         mem_ack,
    input  wire [127:0] mem_rdata,
    output wire         busy, resetting, bm_busy, write_busy, write_buffered,
    output wire [2:0]   phase,
    output wire [23:0]  reset_count,
    output wire [15:0]  delay,
    output wire [7:0]   status,
    output wire         srst,
    output wire [3:0]   bm_state,
    output wire [16:0]  bm_count,
    output wire         bm_eot, bm_active, dma_pending_out, dmarq_out
);
    wire dmarq, dma_to_drive, dma_last_word, dma_pending, dma_stb, dma_wide, dma_abort, dma_flushed, dma_ack, irq_event;
    wire [31:0] dma_wdata;
    ide_disk #(.CLOCK_HZ(CLOCK_HZ)) dut (
        .clk, .reset, .cmd_cyc, .ctrl_cyc, .stb, .we, .addr, .sel, .wdata, .ack, .rdata, .irq,
        .mount, .mount_slave(1'b0), .sd_slave(), .invalidate, .image_sectors, .sd_req, .sd_write, .sd_lba, .sd_count, .sd_accept, .sd_done,
        .sd_error, .sd_buf_addr, .sd_buf_we, .sd_buf_wdata, .sd_buf_rdata,
        .dmarq, .dma_to_drive, .dma_last_word, .dma_pending, .dma_stb, .dma_wide, .dma_abort, .dma_flushed,
        .dma_wdata, .dma_ack, .irq_event, .busy, .resetting
    );
    ide_busmaster bm (
        .clk, .reset, .cyc(bm_cyc), .stb, .we, .addr(bm_addr), .sel, .wdata, .ack(bm_ack), .rdata(bm_rdata),
        .master_enable, .irq, .irq_event, .dmarq, .dma_to_drive, .dma_last_word, .dma_pending, .dma_ack, .dma_rdata(rdata),
        .dma_stb, .dma_wide, .dma_abort, .dma_flushed, .dma_wdata,
        .mem_req, .mem_we, .mem_addr, .mem_wdata, .mem_sel, .mem_ack, .mem_rdata, .busy(bm_busy)
    );
    // A commit asked for or running, which a soft reset may leave behind.
    assign write_busy = dut.write_want || (dut.port_busy && dut.port_write);
    // Sectors of a PIO write reported done but not yet sent to the card,
    // which 86Box has already written.
    assign write_buffered = dut.wb_count != 0;
    assign phase = dut.phase;
    assign reset_count = dut.reset_count;
    assign delay = dut.delay;
    assign status = dut.d.status;
    assign srst = dut.srst;
    assign bm_state = bm.state;
    assign bm_count = bm.count;
    assign bm_eot = bm.eot;
    assign bm_active = bm.active[0];
    assign dma_pending_out = dma_pending;
    assign dmarq_out = dmarq;
endmodule
