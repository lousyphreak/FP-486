// Both ISA DMA controllers behind the I/O decode, with the RAM arbiter and a
// 64-line RAM cache, for dma_tb.cpp. The C++ side models the CPU, the 486
// bridge's snoop handshake, the devices and the DDR3 controller.
module dma_tb (
    input  wire          clk, reset,
    input  wire          io_cyc, io_stb, io_we,
    input  wire  [15:2]  io_addr,
    input  wire  [3:0]   io_sel,
    input  wire  [31:0]  io_wdata,
    output wire          io_ack, io_stall,
    output wire  [31:0]  io_rdata,
    input  wire          cpu_cyc, cpu_stb, cpu_we,
    input  wire  [27:2]  cpu_addr,
    input  wire  [3:0]   cpu_sel,
    input  wire  [31:0]  cpu_wdata,
    output wire          cpu_stall, cpu_ack,
    output wire  [31:0]  cpu_rdata,
    // Each channel's device write data, channel n in [16n+15:16n]. The
    // board passes the data of the channel that receives DACK.
    input  wire  [7:0]   dreq,
    input  wire  [127:0] device_data,
    output wire  [7:0]   dack, terminal,
    output wire  [15:0]  read_data,
    output wire          dma_snoop_req, dma_snoop_write,
    output wire  [23:4]  dma_snoop_addr,
    input  wire          dma_snoop_grant,
    // The RAM side of the arbiter, and its line ACK.
    output wire          dma_busy, dma_line_ack,
    output wire  [15:0]  dma_line_sel,
    output wire          ram_stb, ram_we, ram_stall,
    output wire  [27:2]  ram_addr,
    output wire  [3:0]   ram_sel,
    output wire  [31:0]  ram_wdata,
    // Each byte access of an I/O cycle as the controller handles it.
    output wire          io_step,
    output wire  [7:0]   io_port,
    output wire          ddr_stb, ddr_we,
    output wire  [1:0]   ddr_id,
    output wire  [27:4]  ddr_addr,
    output wire  [15:0]  ddr_sel,
    output wire  [127:0] ddr_wdata,
    input  wire          ddr_stall, ddr_ack,
    input  wire  [1:0]   ddr_ack_id,
    input  wire  [127:0] ddr_rdata
);
    wire dma_cyc, dma_ack;
    wire [31:0] dma_rdata;
    wb_io_decode #(.VGA_ENABLED(1'b0)) io_bus (
        .clk, .reset, .cyc(io_cyc), .stb(io_stb), .load(!io_cyc), .load_addr(io_addr), .load_sel(io_sel),
        .bmiba(12'h000), .bm_io_enable(1'b0), .pci_cyc(), .pci_ack(1'b0), .pci_rdata('1), .bm_cyc(), .bm_ack(1'b0),
        .bm_rdata('1), .cd_cyc(), .cd_region(), .cd_ack(1'b0), .cd_rdata('1),
        .nic_base(11'h000), .nic_io_enable(1'b0), .nic_cyc(), .nic_ack(1'b0), .nic_rdata('1),
        .com_cyc(), .com_baud_port(), .pic_cyc(), .pic_elcr_port(), .pit_cyc(), .pit_system_port(), .rtc_cyc(), .kbd_cyc(),
        .fast_a20_port(), .sd_cyc(), .perf_cyc(), .pace_cyc(), .pace_rdata('1), .video_port_cyc(), .video_port_rdata('1), .vga_cyc(), .dma_cyc, .dma_page_port(), .mixer_cyc(),
        .opl_cyc(), .dsp_cyc(), .vga_timing_port(), .vesa_port(), .mpu_cyc(), .sc55_cyc(), .sbcfg_cyc(),
        .com_ack(1'b0), .pic_ack(1'b0), .pit_ack(1'b0), .rtc_ack(1'b0), .kbd_ack(1'b0), .sd_ack(1'b0),
        .perf_ack(1'b0), .vga_ack(1'b0), .dma_ack, .dma_busy(1'b0), .mixer_ack(1'b0), .opl_ack(1'b0),
        .dsp_ack(1'b0), .mpu_ack(1'b0), .sc55_ack(1'b0), .sbcfg_ack(1'b0),
        .com_rdata('1), .pic_rdata('1), .pit_rdata('1), .rtc_rdata('1), .kbd_rdata('1), .sd_rdata('1),
        .perf_rdata('1), .vga_rdata('1), .dma_rdata, .mixer_rdata('1), .opl_rdata('1), .dsp_rdata('1),
        .mpu_rdata('1), .sc55_rdata('1), .sbcfg_rdata('1),
        .pico_cyc(), .pico_ack(1'b0), .pico_rdata('1),
        .ide_cyc(), .ide_ctrl_cyc(), .ide_ack(1'b0), .ide_rdata('1),
        .fdc_cyc(), .fdc_ack(1'b0), .fdc_rdata('1),
        .vga_underrun(1'b0), .vga_frame_visible(1'b0), .vga_stall(1'b0),
        .ack(io_ack), .stall(io_stall), .rdata(io_rdata)
    );

    logic [15:0] write_data;
    always_comb begin
        write_data = '0;
        for (int i = 0; i < 8; i++)
            if (dack[i]) write_data = device_data[16 * i +: 16];
    end

    wire mem_req, mem_we, mem_ack;
    wire [23:4] mem_addr;
    wire [127:0] mem_wdata, mem_rdata;
    wire [15:0] mem_sel;
    isa_dma dut (
        .clk, .reset, .cyc(dma_cyc), .stb(io_stb), .we(io_we), .addr(io_addr[7:2]), .sel(io_sel),
        .wdata(io_wdata), .ack(dma_ack), .rdata(dma_rdata),
        .dreq, .dack, .terminal, .read_data, .write_data,
        .mem_req, .mem_we, .mem_addr, .mem_wdata, .mem_sel, .mem_ack, .mem_rdata
    );
    assign dma_snoop_write = mem_we;
    assign dma_snoop_addr = mem_addr;
    assign dma_line_ack = mem_ack;
    assign dma_line_sel = mem_sel;
    assign io_step = dut.step;
    assign io_port = dut.port;

    wire ram_cyc, ram_lock, ram_addr_stable, ram_ack;
    wire [31:0] ram_rdata;
    wb_ram_arbiter arbiter (
        .clk, .reset,
        .cpu_cyc, .cpu_stb, .cpu_we, .cpu_lock(1'b0), .cpu_addr_stable(1'b1), .cpu_addr, .cpu_sel, .cpu_wdata, .cpu_stall, .cpu_ack,
        .dma_req(mem_req), .dma_we(mem_we), .dma_addr({8'b0, mem_addr}), .dma_wdata(mem_wdata), .dma_sel(mem_sel),
        .dma_snoop_req, .dma_snoop_grant, .dma_busy, .dma_ack(mem_ack), .dma_rdata(mem_rdata),
        .copy_active(1'b0), .copy_stb(1'b0), .copy_addr('0), .copy_wdata('0), .copy_stall(), .copy_ack(),
        .ram_cyc, .ram_stb, .ram_we, .ram_lock, .ram_addr_stable, .ram_addr, .ram_sel, .ram_wdata, .ram_stall, .ram_ack, .ram_rdata
    );
    assign cpu_rdata = ram_rdata;
    ram_cache #(.LINES(64)) cache (
        .clk, .reset, .cyc(ram_cyc), .stb(ram_stb), .we(ram_we), .lock(ram_lock), .addr_stable(ram_addr_stable),
        .addr(ram_addr), .sel(ram_sel), .wdata(ram_wdata), .stall(ram_stall), .ack(ram_ack), .rdata(ram_rdata),
        .ddr_cyc(), .ddr_stb, .ddr_offer(), .ddr_we, .ddr_id, .ddr_addr, .ddr_sel, .ddr_wdata,
        .ddr_stall, .ddr_ack, .ddr_ack_id, .ddr_rdata,
        .critical(1'b0), .critical_word('0), .first_half('0), .aligned(ddr_rdata),
        .sync(1'b0), .sync_done(), .perf_hit(), .perf_fill(), .perf_read_drain(), .perf_write_drain()
    );
endmodule
