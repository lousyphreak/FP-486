// RAM cache and write-combining buffer for ram_cache_tb.cpp.
module ram_cache_tb #(parameter int LINES = 64) (
    input  wire         clk, reset,
    input  wire         cyc, stb, we, lock, addr_stable,
    input  wire [27:2]  addr,
    input  wire [3:0]   sel,
    input  wire [31:0]  wdata,
    output wire         stall, ack,
    output wire [31:0]  rdata,
    output wire         ddr_cyc, ddr_stb, ddr_we,
    output wire [1:0]   ddr_id,
    output wire [27:4]  ddr_addr,
    output wire [15:0]  ddr_sel,
    output wire [127:0] ddr_wdata,
    input  wire         ddr_stall, ddr_ack,
    input  wire [1:0]   ddr_ack_id,
    input  wire [127:0] ddr_rdata
);
    ram_cache #(.LINES(LINES)) cache (
        .clk, .reset, .cyc, .stb, .we, .lock, .addr_stable, .addr, .sel, .wdata, .stall, .ack, .rdata,
        .ddr_cyc, .ddr_stb, .ddr_offer(), .ddr_we, .ddr_id, .ddr_addr, .ddr_sel, .ddr_wdata,
        .ddr_stall, .ddr_ack, .ddr_ack_id, .ddr_rdata,
        .critical(1'b0), .critical_word('0), .first_half('0), .aligned(ddr_rdata),
        .sync(1'b0), .sync_done(), .perf_hit(), .perf_fill(), .perf_read_drain(), .perf_write_drain()
    );
endmodule
