module wb_ram_arbiter #(
    parameter bit DDR3_ENABLED = 1'b1
) (
    input  wire        clk, reset,
    input  wire        cpu_cyc, cpu_stb, cpu_we, cpu_lock,
    input  wire [27:2] cpu_addr,
    input  wire [3:0]  cpu_sel,
    input  wire [31:0] cpu_wdata,
    output wire        cpu_stall, cpu_ack,
    input  wire        dma_req, dma_we,
    input  wire [23:0] dma_addr,
    input  wire [7:0]  dma_wdata,
    output wire        dma_snoop_req,
    input  wire        dma_snoop_grant,
    output logic       dma_busy = 1'b0,
    output wire        dma_ack,
    output wire [31:0] dma_rdata,
    // Word writes that own the RAM path while copy_active is high.
    input  wire        copy_active, copy_stb,
    input  wire [27:2] copy_addr,
    input  wire [31:0] copy_wdata,
    output wire        copy_stall, copy_ack,
    output wire        ram_cyc, ram_stb, ram_we, ram_lock,
    output wire [27:2] ram_addr,
    output wire [3:0]  ram_sel,
    output wire [31:0] ram_wdata,
    input  wire        ram_stall, ram_ack,
    input  wire [31:0] ram_rdata
);
    import memory_map_pkg::memory_address;
    logic dma_issued = 1'b0;
    logic dma_done = 1'b0;
    wire dma_in_ram = memory_address({8'b0, dma_addr[23:2]}, DDR3_ENABLED);

    assign dma_snoop_req = dma_req && !dma_done;
    assign ram_cyc = copy_active || (dma_busy ? dma_in_ram : cpu_cyc);
    assign ram_stb = copy_active ? copy_stb : dma_busy ? !dma_issued : cpu_stb;
    assign ram_we = copy_active || (dma_busy ? dma_we : cpu_we);
    assign ram_lock = !copy_active && !dma_busy && cpu_lock;
    assign ram_addr = copy_active ? copy_addr : dma_busy ? {4'b0, dma_addr[23:2]} : cpu_addr;
    assign ram_sel = copy_active ? 4'hf : dma_busy ? (dma_we ? 4'b0001 << dma_addr[1:0] : 4'hf) : cpu_sel;
    assign ram_wdata = copy_active ? copy_wdata : dma_busy ? {4{dma_wdata}} : cpu_wdata;
    assign cpu_stall = copy_active || dma_busy || ram_stall;
    // The CPU port stalls while the copy or DMA owns the RAM, and the bridge
    // only takes an ACK for a request it has in flight, so the CPU ACK
    // needs no gate on the cache's hit path.
    assign cpu_ack = ram_ack;
    assign copy_stall = ram_stall;
    assign copy_ack = copy_active && ram_ack;
    assign dma_ack = dma_busy && (!dma_in_ram || ram_ack);
    assign dma_rdata = dma_in_ram ? ram_rdata : 32'hffffffff;

    always_ff @(posedge clk) begin
        if (reset || !dma_snoop_grant)
            dma_done <= 1'b0;
        else if (dma_ack)
            dma_done <= 1'b1;

        if (reset || dma_ack) begin
            dma_busy <= 1'b0;
            dma_issued <= 1'b0;
        end else if (dma_busy) begin
            if (!ram_stall)
                dma_issued <= 1'b1;
        end else if (dma_snoop_req && dma_snoop_grant) begin
            // Hold the CPU bus through RAM ACK in either direction.
            dma_busy <= 1'b1;
        end
    end
endmodule
