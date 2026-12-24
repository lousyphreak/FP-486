// The flash load through the RAM arbiter and cache, for flash_loader_tb.cpp.
module flash_loader_tb (
    input  wire         clk, reset, start,
    output wire         busy,
    input  wire         flash_ready, flash_miso,
    output wire         flash_cs_n, flash_sck, flash_mosi,
    input  wire         cpu_cyc, cpu_stb, cpu_we,
    input  wire [31:2]  cpu_addr,
    input  wire [3:0]   cpu_sel,
    input  wire [31:0]  cpu_wdata,
    output wire         cpu_stall, cpu_ack,
    output wire [31:0]  cpu_rdata,
    input  wire         dma_req, dma_we, dma_snoop_grant,
    input  wire [31:4]  dma_addr,
    input  wire [127:0] dma_wdata,
    input  wire [15:0]  dma_sel,
    output wire         dma_snoop_req, dma_ack,
    output wire [127:0] dma_rdata,
    output wire         ddr_stb, ddr_we,
    output wire [1:0]   ddr_id,
    output wire [27:4]  ddr_addr,
    output wire [15:0]  ddr_sel,
    output wire [127:0] ddr_wdata,
    input  wire         ddr_stall, ddr_ack,
    input  wire [1:0]   ddr_ack_id,
    input  wire [127:0] ddr_rdata
);
    import memory_map_pkg::memory_location;
    wire copy_stb, copy_stall, copy_ack;
    wire [27:2] copy_addr;
    wire [31:0] copy_wdata;
    flash_loader loader (
        .clk, .reset, .start, .flash_ready, .busy, .stb(copy_stb), .addr(copy_addr), .wdata(copy_wdata),
        .stall(copy_stall), .ack(copy_ack), .flash_cs_n, .flash_sck, .flash_mosi, .flash_miso
    );
    wire ram_cyc, ram_stb, ram_we, ram_lock, ram_addr_stable, ram_stall, ram_ack;
    wire [27:2] ram_addr;
    wire [3:0] ram_sel;
    wire [31:0] ram_wdata;
    wb_ram_arbiter arbiter (
        .clk, .reset(reset || busy),
        .cpu_cyc, .cpu_stb, .cpu_we, .cpu_lock(1'b0), .cpu_addr_stable(1'b1), .cpu_addr(memory_location(cpu_addr)),
        .cpu_sel, .cpu_wdata, .cpu_stall, .cpu_ack,
        .dma_req, .dma_we, .dma_addr, .dma_wdata, .dma_sel, .dma_snoop_req,
        .dma_snoop_grant, .dma_busy(), .dma_ack, .dma_rdata,
        .copy_active(busy), .copy_stb, .copy_addr, .copy_wdata, .copy_stall, .copy_ack,
        .ram_cyc, .ram_stb, .ram_we, .ram_lock, .ram_addr_stable, .ram_addr, .ram_sel, .ram_wdata,
        .ram_stall, .ram_ack, .ram_rdata(cpu_rdata)
    );
    ram_cache #(.LINES(64)) cache (
        .clk, .reset, .cyc(ram_cyc), .stb(ram_stb), .we(ram_we), .lock(ram_lock), .addr_stable(ram_addr_stable),
        .addr(ram_addr), .sel(ram_sel), .wdata(ram_wdata), .stall(ram_stall), .ack(ram_ack), .rdata(cpu_rdata),
        .ddr_cyc(), .ddr_stb, .ddr_offer(), .ddr_we, .ddr_id, .ddr_addr, .ddr_sel, .ddr_wdata,
        .ddr_stall, .ddr_ack, .ddr_ack_id, .ddr_rdata,
        .critical(1'b0), .critical_word('0), .first_half('0), .aligned(ddr_rdata),
        .sync(1'b0), .sync_done(), .perf_hit(), .perf_fill(), .perf_read_drain(), .perf_write_drain()
    );
endmodule
