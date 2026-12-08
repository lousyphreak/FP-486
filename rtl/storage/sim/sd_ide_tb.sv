// sd_disk and ide_disk wired as on the board, with sd_host_model as the card,
// for sd_ide_tb.cpp.
module sd_ide_tb (
    input  wire         clk, reset,
    input  wire         sd_cyc, ide_cyc, ide_ctrl_cyc, stb, we,
    input  wire [4:2]   addr,
    input  wire [3:0]   sel,
    input  wire [31:0]  wdata,
    output wire         ack,
    output wire [31:0]  rdata,
    output wire         irq
);
    wire sd_ack, ide_ack, sd_clk, sd_cmd, sd_dat0;
    wire [31:0] sd_rdata, ide_rdata;
    wire ide_req, ide_write, ide_accept, ide_done, ide_buf_we, ide_mount, ide_invalidate;
    wire [31:0] ide_lba, ide_buf_wdata, ide_buf_rdata, ide_sectors;
    wire [5:0] ide_count;
    wire [7:0] ide_error;
    wire [11:0] ide_buf_addr;
    assign ack = sd_ack || ide_ack;
    assign rdata = sd_cyc ? sd_rdata : ide_rdata;

    sd_disk storage (
        .clk, .reset, .cyc(sd_cyc), .stb, .we, .addr, .sel, .wdata, .ack(sd_ack), .rdata(sd_rdata),
        .sd_clk, .sd_cmd, .sd_dat0,
        .ide_req, .ide_write, .ide_lba, .ide_count, .ide_accept, .ide_done, .ide_error,
        .ide_buf_addr, .ide_buf_we, .ide_buf_wdata, .ide_buf_rdata,
        .ide_mount, .ide_invalidate, .ide_sectors
    );
    ide_disk hard_disk (
        .clk, .reset, .cmd_cyc(ide_cyc), .ctrl_cyc(ide_ctrl_cyc), .stb, .we,
        .addr(addr[2]), .sel, .wdata, .ack(ide_ack), .rdata(ide_rdata), .irq,
        .mount(ide_mount), .invalidate(ide_invalidate), .image_sectors(ide_sectors),
        .sd_req(ide_req), .sd_write(ide_write), .sd_lba(ide_lba), .sd_count(ide_count),
        .sd_accept(ide_accept), .sd_done(ide_done), .sd_error(ide_error),
        .sd_buf_addr(ide_buf_addr), .sd_buf_we(ide_buf_we), .sd_buf_wdata(ide_buf_wdata),
        .sd_buf_rdata(ide_buf_rdata), .busy(), .resetting()
    );
endmodule
