// ring_guard with everything between the 486's pins and the DDR3 controller:
// the bus bridge, the memory decode, the RAM arbiter with its DMA line port,
// a small RAM cache and the DDR3 arbiter. ring_tb.cpp models the 486 with a
// write-back L1, the ViRGE's side (its registers and its reads of the ring)
// and the controller.
module FDRE #(parameter logic INIT = 1'b0) (input wire C, R, CE, D, output logic Q = INIT);
    always_ff @(posedge C) if (R) Q <= 1'b0; else if (CE) Q <= D;
endmodule

module ring_tb (
    input  wire         clk, reset, sample_bus, launch_reply, complete_reply,
    // The 486.
    input  wire         cpu_ads_n, cpu_mem, cpu_dc, cpu_write, cpu_blast_n, cpu_cache_n, cpu_hlda, cpu_hitm_n,
    input  wire  [31:2] cpu_addr,
    input  wire  [3:0]  cpu_be_n,
    input  wire  [31:0] cpu_data_in,
    output wire  [31:0] cpu_data_out,
    output wire         cpu_rdy_n, cpu_brdy_n, cpu_wb_wt, cpu_hold, cpu_eads_n, cpu_inv,
    output wire  [31:4] cpu_snoop_addr,
    // Register writes outside of memory.
    output wire         device_cyc, device_stb, device_we,
    input  wire         device_ack, device_stall,
    // The core's ring.
    input  wire  [31:12] ring_base,
    input  wire         ring_64k, ring_sync,
    output wire         ring_synced, ring_fault,
    // Another bus master, which only reads.
    input  wire         dma_req,
    input  wire  [31:4] dma_addr,
    output wire         dma_ack,
    // The core's reads.
    input  wire         video_stb,
    input  wire  [27:4] video_addr,
    output wire         video_stall, video_ack,
    // The controller.
    output wire         ctl_stb, ctl_we,
    output wire  [27:4] ctl_addr,
    output wire  [15:0] ctl_sel,
    output wire  [127:0] ctl_wdata,
    output wire  [3:0]  ctl_aux,
    input  wire         ctl_stall, ctl_ack,
    input  wire  [3:0]  ctl_ack_aux,
    input  wire  [127:0] ctl_rdata
);
    import memory_map_pkg::*;
    wire wt_valid, wt_64k, snoop_req, snoop_grant, line_req, line_we, line_ack, ring_req, ring_ack, drain, drained;
    wire [31:12] wt_base;
    wire [31:4] line_addr, ring_addr;
    wire [127:0] line_wdata;
    wire [15:0] line_sel;
    wire mem_cyc, mem_stb, mem_lock, mem_we, mem_addr_stable, mem_stall, mem_ack;
    wire [31:2] mem_addr;
    wire [3:0] mem_sel;
    wire [31:0] mem_wdata, mem_rdata;
    wire in_memory = memory_address(cpu_addr);
    cpu486_wishbone bridge (
        .clk, .reset, .memory_reset(reset), .sample_bus, .launch_reply, .complete_reply,
        .cpu_ads_n, .cpu_mem, .cpu_dc, .cpu_write, .cpu_blast_n, .cpu_lock_n(1'b1), .cpu_cache_n,
        .force_read_burst(1'b0), .memory_cacheable(in_memory), .memory_writeback(in_memory), .post_memory_write(cpu_mem),
        .wt_valid, .wt_64k, .wt_base, .cpu_addr, .cpu_be_n, .cpu_data_in,
        .cpu_hlda, .cpu_hitm_n, .dma_snoop_req(snoop_req), .dma_snoop_write(line_we), .dma_snoop_addr(line_addr),
        .cpu_hold, .cpu_eads_n, .cpu_inv, .cpu_addr_oe(), .dma_snoop_grant(snoop_grant), .cpu_snoop_addr,
        .cpu_rdy_n, .cpu_brdy_n, .cpu_ken_n(), .cpu_wb_wt, .irq(1'b0), .irq_vector('0), .cpu_intr(), .inta_start(),
        .inta_first(), .inta_second(), .cpu_data_t(), .cpu_data_out,
        .mem_cyc, .mem_stb, .mem_lock, .mem_we, .mem_addr_stable, .mem_addr, .mem_sel, .mem_wdata, .mem_rdata, .mem_stall, .mem_ack,
        .io_cyc(), .io_stb(), .io_we(), .io_addr(), .io_sel(), .io_wdata(), .io_rdata('1), .io_stall(1'b0), .io_ack(1'b1),
        .trace_hold(1'b0), .cycle_start(), .cycle_pending(), .beat_done(), .cycle_done(), .lock_released(), .beat_burst(),
        .read_wait_slot(), .read_reply_held(), .post_wait_slot()
    );

    wire ram_cyc, ram_ack, ram_stall;
    wire [31:0] ram_rdata;
    wb_mem_decode #(.VIRGE(1'b1)) decode (
        .clk, .reset, .cyc(mem_cyc), .stb(mem_stb), .we(mem_we), .addr(mem_addr[31:16]),
        .ram_cyc, .ram_ack, .ram_stall, .ram_rdata,
        .vga_cyc(device_cyc), .vga_ack(device_ack), .vga_stall(device_stall), .vga_rdata('1),
        .ack(mem_ack), .stall(mem_stall), .rdata(mem_rdata)
    );
    assign device_stb = mem_stb;
    assign device_we = mem_we;

    ring_guard dut (
        .clk, .reset, .base(ring_base), .size_64k(ring_64k), .sync_req(ring_sync), .sync_ack(ring_synced),
        .sync_fault(ring_fault), .wt_valid, .wt_base, .wt_64k,
        .mem_req(ring_req), .mem_addr(ring_addr), .mem_ack(ring_ack), .drain_req(drain), .drain_done(drained)
    );
    dma_line_mux lines (
        .clk, .reset, .a_req(dma_req), .a_we(1'b0), .a_addr(dma_addr), .a_wdata('0), .a_sel('1), .a_ack(dma_ack),
        .b_req(ring_req), .b_we(1'b1), .b_addr(ring_addr), .b_wdata('0), .b_sel('0), .b_ack(ring_ack),
        .req(line_req), .we(line_we), .addr(line_addr), .wdata(line_wdata), .sel(line_sel), .ack(line_ack)
    );

    wire s_cyc, s_stb, s_we, s_lock, s_stable, s_stall, s_ack;
    wire [27:2] s_addr;
    wire [3:0] s_sel;
    wire [31:0] s_wdata;
    wb_ram_arbiter arbiter (
        .clk, .reset, .cpu_cyc(ram_cyc), .cpu_stb(mem_stb), .cpu_we(mem_we), .cpu_lock(mem_lock),
        .cpu_addr_stable(mem_addr_stable), .cpu_addr(memory_location(mem_addr)), .cpu_sel(mem_sel), .cpu_wdata(mem_wdata),
        .cpu_stall(ram_stall), .cpu_ack(ram_ack),
        .dma_req(line_req), .dma_we(line_we), .dma_addr(line_addr), .dma_wdata(line_wdata), .dma_sel(line_sel),
        .dma_snoop_req(snoop_req), .dma_snoop_grant(snoop_grant), .dma_busy(), .dma_ack(line_ack), .dma_rdata(),
        .copy_active(1'b0), .copy_stb(1'b0), .copy_addr('0), .copy_wdata('0), .copy_stall(), .copy_ack(),
        .ram_cyc(s_cyc), .ram_stb(s_stb), .ram_we(s_we), .ram_lock(s_lock), .ram_addr_stable(s_stable), .ram_addr(s_addr),
        .ram_sel(s_sel), .ram_wdata(s_wdata), .ram_stall(s_stall), .ram_ack(s_ack), .ram_rdata
    );
    wire ddr_cyc, ddr_stb, ddr_offer, ddr_we, ddr_stall, ddr_ack;
    wire [1:0] ddr_id, ddr_ack_id;
    wire [27:4] ddr_addr;
    wire [15:0] ddr_sel;
    wire [127:0] ddr_wdata;
    ram_cache #(.LINES(64)) cache (
        .clk, .reset, .cyc(s_cyc), .stb(s_stb), .we(s_we), .lock(s_lock), .addr_stable(s_stable), .addr(s_addr),
        .sel(s_sel), .wdata(s_wdata), .stall(s_stall), .ack(s_ack), .rdata(ram_rdata),
        .ddr_cyc, .ddr_stb, .ddr_offer, .ddr_we, .ddr_id, .ddr_addr, .ddr_sel, .ddr_wdata,
        .ddr_stall, .ddr_ack, .ddr_ack_id, .ddr_rdata(ctl_rdata),
        .critical(1'b0), .critical_word('0), .first_half('0), .aligned(ctl_rdata),
        .sync(drain), .sync_done(drained), .perf_hit(), .perf_fill(), .perf_read_drain(), .perf_write_drain()
    );
    ddr_arbiter port (
        .clk, .reset, .ram_cyc(ddr_cyc), .ram_stb(ddr_stb), .ram_offer(ddr_offer), .ram_lock(s_cyc && s_lock), .ram_we(ddr_we),
        .ram_id(ddr_id), .ram_addr(ddr_addr), .ram_sel(ddr_sel), .ram_wdata(ddr_wdata),
        .ram_stall(ddr_stall), .ram_ack(ddr_ack), .ram_ack_id(ddr_ack_id),
        .video_cyc(video_stb), .video_stb, .video_we(1'b0), .video_addr, .video_sel('1), .video_wdata('0), .video_stall, .video_ack,
        .sc55_cyc(1'b0), .sc55_stb(1'b0), .sc55_we(1'b0), .sc55_addr('0), .sc55_sel('0), .sc55_wdata('0), .sc55_stall(), .sc55_ack(),
        .display_cyc(1'b0), .display_stb(1'b0), .display_urgent(1'b0), .display_addr('0), .display_stall(), .display_ack(),
        .ctl_cyc(), .ctl_stb, .ctl_we, .ctl_addr, .ctl_sel, .ctl_wdata, .ctl_aux, .ctl_stall, .ctl_ack, .ctl_ack_aux
    );
endmodule
