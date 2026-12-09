// pci_config behind wb_io_decode as on the board, for pci_tb.cpp. A stand-in
// for the bus master's block acknowledges with its port address, and one for
// the CD-ROM drive does the same for the block's secondary half, and one for
// the NIC for its BAR0 block.
module pci_tb (
    input  wire         clk, reset, load, cyc, stb, we,
    input  wire [15:2]  addr,
    input  wire [3:0]   sel,
    input  wire [31:0]  wdata,
    output wire         ack,
    output wire [31:0]  rdata,
    output wire         bm_selected, cd_selected, nic_selected, bm_io_enable, bm_master_enable, nic_io_enable,
    output wire [15:4]  bmiba,
    output wire [15:5]  nic_base,
    output wire [7:0]   nic_irq_route
);
    wire pci_cyc, pci_ack, bm_cyc;
    wire [31:0] pci_rdata;
    logic bm_ack = 1'b0;
    always_ff @(posedge clk)
        bm_ack <= bm_cyc && stb && !bm_ack;
    assign bm_selected = bm_cyc;
    wire cd_cyc;
    wire [1:0] cd_region;
    logic cd_ack = 1'b0;
    always_ff @(posedge clk)
        cd_ack <= cd_cyc && stb && !cd_ack;
    assign cd_selected = cd_cyc && cd_region == 2'd2;
    // The NIC's stand-in answers with its port address too.
    wire nic_cyc;
    logic nic_ack = 1'b0;
    always_ff @(posedge clk)
        nic_ack <= nic_cyc && stb && !nic_ack;
    assign nic_selected = nic_cyc;
    wb_io_decode #(.VGA_ENABLED(1'b0)) io_bus (
        .clk, .reset, .cyc, .stb, .load, .load_addr(addr), .load_sel(sel), .bmiba, .bm_io_enable,
        .nic_base, .nic_io_enable, .nic_cyc, .nic_ack, .nic_rdata({16'h0e0e, addr[15:4], 2'b00, addr[3:2]}),
        .com_cyc(), .com_baud_port(), .pic_cyc(), .pit_cyc(), .pit_system_port(), .rtc_cyc(), .kbd_cyc(),
        .fast_a20_port(), .sd_cyc(), .perf_cyc(), .vga_cyc(), .dma_cyc(), .dma_page_port(), .mixer_cyc(),
        .opl_cyc(), .dsp_cyc(), .vga_timing_port(), .vesa_port(), .mpu_cyc(), .sc55_cyc(), .sbcfg_cyc(),
        .com_ack(1'b0), .pic_ack(1'b0), .pit_ack(1'b0), .rtc_ack(1'b0), .kbd_ack(1'b0), .sd_ack(1'b0),
        .perf_ack(1'b0), .vga_ack(1'b0), .dma_ack(1'b0), .dma_busy(1'b0), .mixer_ack(1'b0), .opl_ack(1'b0),
        .dsp_ack(1'b0), .mpu_ack(1'b0), .sc55_ack(1'b0), .sbcfg_ack(1'b0),
        .com_rdata('1), .pic_rdata('1), .pit_rdata('1), .rtc_rdata('1), .kbd_rdata('1), .sd_rdata('1),
        .perf_rdata('1), .vga_rdata('1), .dma_rdata('1), .mixer_rdata('1), .opl_rdata('1), .dsp_rdata('1),
        .mpu_rdata('1), .sc55_rdata('1), .sbcfg_rdata('1),
        .pico_cyc(), .pico_ack(1'b0), .pico_rdata('1),
        .ide_cyc(), .ide_ctrl_cyc(), .ide_ack(1'b0), .ide_rdata('1),
        .fdc_cyc(), .fdc_ack(1'b0), .fdc_rdata('1),
        .pci_cyc, .pci_ack, .pci_rdata, .bm_cyc, .bm_ack, .bm_rdata({16'h0b0b, addr[15:4], 2'b00, addr[3:2]}),
        .cd_cyc, .cd_region, .cd_ack,
        .cd_rdata(cd_region == 2'd2 ? {16'h0c0c, addr[15:4], 2'b00, addr[3:2]} : '1),
        .vga_underrun(1'b0), .vga_frame_visible(1'b0), .vga_stall(1'b0),
        .ack, .stall(), .rdata
    );
    pci_config chipset (
        .clk, .reset, .cyc(pci_cyc), .stb, .we, .addr(addr[2]), .sel, .wdata, .ack(pci_ack), .rdata(pci_rdata),
        .bmiba, .bm_io_enable, .bm_master_enable, .nic_base, .nic_io_enable, .nic_irq_route
    );
endmodule
