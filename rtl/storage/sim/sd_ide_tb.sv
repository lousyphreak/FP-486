// sd_disk, ide_disk and fdc wired as on the board, with sd_host_model as the
// card, for sd_ide_tb.cpp. The floppy controller's DMA channel and the CD-ROM
// drive's card ports (data and audio) are the bench's.
module sd_ide_tb (
    input  wire         clk, reset, power_reset,
    input  wire         sd_cyc, ide_cyc, ide_ctrl_cyc, fdc_cyc, stb, we,
    input  wire [4:2]   addr,
    input  wire [3:0]   sel,
    input  wire [31:0]  wdata,
    output wire         ack,
    output wire [31:0]  rdata,
    output wire         irq, fdc_irq,
    output wire         fdc_dreq,
    input  wire         fdc_dack, fdc_terminal,
    input  wire [7:0]   fdc_dma_rdata,
    output wire [7:0]   fdc_dma_wdata,
    input  wire         cd_req,
    input  wire [31:0]  cd_lba,
    input  wire [5:0]   cd_count,
    output wire         cd_accept, cd_done, cd_buf_we, cd_mount,
    output wire [7:0]   cd_error,
    output wire [11:0]  cd_buf_addr,
    output wire [31:0]  cd_buf_wdata, cd_sectors,
    input  wire         audio_req,
    input  wire [31:0]  audio_lba,
    input  wire [5:0]   audio_count,
    output wire         audio_accept, audio_done, audio_buf_we,
    output wire [7:0]   audio_error,
    output wire [11:0]  audio_buf_addr,
    output wire [31:0]  audio_buf_wdata,
    output wire         drive_accept,  // the hard disk or the floppy took a turn
    output wire         card_active
);
    wire sd_ack, ide_ack, sd_clk, sd_cmd, sd_dat0;
    wire [31:0] sd_rdata, ide_rdata;
    wire ide_req, ide_write, ide_accept, ide_done, ide_buf_we, ide_mount, ide_mount_slave, ide_slave, ide_busy, ide_invalidate;
    wire [31:0] ide_lba, ide_buf_wdata, ide_buf_rdata, ide_sectors;
    wire [5:0] ide_count;
    wire [7:0] ide_error;
    wire [11:0] ide_buf_addr;
    wire fdc_ack, fdc_req, fdc_write, fdc_accept, fdc_done, fdc_buf_we, fdc_mount, fdc_read_only;
    wire [31:0] fdc_rdata, fdc_lba, fdc_buf_wdata, fdc_buf_rdata, fdc_sectors;
    wire [7:0] fdc_error;
    wire [11:0] fdc_buf_addr;
    assign drive_accept = ide_accept || fdc_accept;
    assign ack = sd_ack || ide_ack || fdc_ack;
    assign rdata = sd_cyc ? sd_rdata : fdc_cyc ? fdc_rdata : ide_rdata;

    sd_disk storage (
        .clk, .reset, .power_reset, .cyc(sd_cyc), .stb, .we, .addr, .sel, .wdata, .ack(sd_ack), .rdata(sd_rdata),
        .sd_clk, .sd_cmd, .sd_dat0,
        .ide_req, .ide_write, .ide_slave, .ide_busy, .ide_mount_slave, .ide_lba, .ide_count, .ide_accept, .ide_done, .ide_error,
        .ide_buf_addr, .ide_buf_we, .ide_buf_wdata, .ide_buf_rdata,
        .ide_mount, .ide_invalidate, .ide_sectors,
        .fdc_req, .fdc_write, .fdc_lba, .fdc_accept, .fdc_done, .fdc_error,
        .fdc_buf_addr, .fdc_buf_we, .fdc_buf_wdata, .fdc_buf_rdata, .fdc_mount, .fdc_sectors, .fdc_read_only,
        .cd_req, .cd_lba, .cd_count, .cd_accept, .cd_done, .cd_error,
        .cd_buf_addr, .cd_buf_we, .cd_buf_wdata, .cd_mount, .cd_sectors,
        .audio_req, .audio_lba, .audio_count, .audio_accept, .audio_done, .audio_error,
        .audio_buf_addr, .audio_buf_we, .audio_buf_wdata, .card_active
    );
    fdc floppy (
        .clk, .reset, .cyc(fdc_cyc), .stb, .we, .addr(addr[2]), .sel, .wdata, .ack(fdc_ack), .rdata(fdc_rdata),
        .irq(fdc_irq), .dreq(fdc_dreq), .dack(fdc_dack), .terminal(fdc_terminal), .dma_rdata(fdc_dma_rdata),
        .dma_wdata(fdc_dma_wdata), .mount(fdc_mount), .read_only(fdc_read_only), .image_sectors(fdc_sectors),
        .sd_req(fdc_req), .sd_write(fdc_write), .sd_lba(fdc_lba), .sd_accept(fdc_accept), .sd_done(fdc_done),
        .sd_error(fdc_error), .sd_buf_addr(fdc_buf_addr[6:0]), .sd_buf_we(fdc_buf_we), .sd_buf_wdata(fdc_buf_wdata),
        .sd_buf_rdata(fdc_buf_rdata), .busy(), .dbg_msr(), .dbg_dor(), .dbg_phase(), .dbg_dir(), .dbg_pos(),
        .dbg_len(), .dbg_timer(), .dbg_drives()
    );
    ide_disk hard_disk (
        .clk, .reset, .cmd_cyc(ide_cyc), .ctrl_cyc(ide_ctrl_cyc), .stb, .we,
        .addr(addr[2]), .sel, .wdata, .ack(ide_ack), .rdata(ide_rdata), .irq,
        .mount(ide_mount), .mount_slave(ide_mount_slave), .invalidate(ide_invalidate), .image_sectors(ide_sectors),
        .sd_req(ide_req), .sd_slave(ide_slave), .sd_write(ide_write), .sd_lba(ide_lba), .sd_count(ide_count),
        .sd_accept(ide_accept), .sd_done(ide_done), .sd_error(ide_error),
        .sd_buf_addr(ide_buf_addr), .sd_buf_we(ide_buf_we), .sd_buf_wdata(ide_buf_wdata),
        .sd_buf_rdata(ide_buf_rdata),
        .dmarq(), .dma_to_drive(), .dma_last_word(), .dma_pending(), .dma_stb(1'b0), .dma_wide(1'b0),
        .dma_abort(1'b0), .dma_flushed(1'b1), .dma_wdata(32'd0), .dma_ack(), .irq_event(),
        .busy(ide_busy), .resetting()
    );
endmodule
