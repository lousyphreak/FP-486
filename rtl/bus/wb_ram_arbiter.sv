module wb_ram_arbiter #(
    parameter bit DDR3_ENABLED = 1'b1
) (
    input  wire        clk, reset,
    input  wire        cpu_cyc, cpu_stb, cpu_we, cpu_lock, cpu_addr_stable,
    input  wire [27:2] cpu_addr,
    input  wire [3:0]  cpu_sel,
    input  wire [31:0] cpu_wdata,
    output wire        cpu_stall, cpu_ack,
    // DMA (the ISA controllers and the IDE bus master, through dma_line_mux)
    // moves one 16-byte line per request: the CPU is snooped for the line
    // once, then its 32-bit words go through the RAM cache. A write stores
    // only the bytes in dma_sel; a line outside RAM reads all ones and takes
    // no writes. The request holds until dma_ack.
    input  wire         dma_req, dma_we,
    input  wire [31:4]  dma_addr,
    input  wire [127:0] dma_wdata,
    input  wire [15:0]  dma_sel,
    output wire         dma_snoop_req,
    input  wire         dma_snoop_grant,
    output logic        dma_busy = 1'b0,
    output logic        dma_ack = 1'b0,
    output logic [127:0] dma_rdata,
    // Word writes that own the RAM path while copy_active is high.
    input  wire        copy_active, copy_stb,
    input  wire [27:2] copy_addr,
    input  wire [31:0] copy_wdata,
    output wire        copy_stall, copy_ack,
    output wire        ram_cyc, ram_stb, ram_we, ram_lock, ram_addr_stable,
    output wire [27:2] ram_addr,
    output wire [3:0]  ram_sel,
    output wire [31:0] ram_wdata,
    input  wire        ram_stall, ram_ack,
    input  wire [31:0] ram_rdata
);
    import memory_map_pkg::memory_address;
    logic dma_done = 1'b0;
    // Words of the line still to send, and words sent and not yet answered.
    logic [3:0] dma_issue = '0;
    logic [2:0] dma_waiting = '0;
    logic [1:0] dma_reply = '0;
    wire dma_in_ram = memory_address({dma_addr, 2'b00}, DDR3_ENABLED);
    wire [3:0] dma_words = dma_we ? {|dma_sel[15:12], |dma_sel[11:8], |dma_sel[7:4], |dma_sel[3:0]} : 4'hf;
    wire [1:0] dma_word = dma_issue[0] ? 2'd0 : dma_issue[1] ? 2'd1 : dma_issue[2] ? 2'd2 : 2'd3;
    wire dma_send = dma_busy && dma_issue != 0 && !ram_stall;
    wire dma_reply_ack = dma_busy && ram_ack;
    wire [3:0] dma_issue_next = dma_send ? dma_issue & ~(4'b0001 << dma_word) : dma_issue;
    wire [2:0] dma_waiting_next = dma_waiting + dma_send - dma_reply_ack;

    assign dma_snoop_req = dma_req && !dma_done;
    assign ram_cyc = copy_active || (dma_busy ? dma_in_ram : cpu_cyc);
    assign ram_stb = copy_active ? copy_stb : dma_busy ? dma_issue != 0 : cpu_stb;
    assign ram_we = copy_active || (dma_busy ? dma_we : cpu_we);
    assign ram_lock = !copy_active && !dma_busy && cpu_lock;
    assign ram_addr_stable = copy_active || dma_busy || cpu_addr_stable;
    assign ram_addr = copy_active ? copy_addr : dma_busy ? {dma_addr[27:4], dma_word} : cpu_addr;
    assign ram_sel = copy_active ? 4'hf : dma_busy ? (dma_we ? dma_sel[4 * dma_word +: 4] : 4'hf) : cpu_sel;
    assign ram_wdata = copy_active ? copy_wdata : dma_busy ? dma_wdata[32 * dma_word +: 32] : cpu_wdata;
    assign cpu_stall = copy_active || dma_busy || ram_stall;
    // The CPU port stalls while the copy or DMA owns the RAM, and the bridge
    // only takes an ACK for a request it has in flight, so the CPU ACK
    // needs no gate on the cache's hit path.
    assign cpu_ack = ram_ack;
    assign copy_stall = ram_stall;
    assign copy_ack = copy_active && ram_ack;

    always_ff @(posedge clk) begin
        dma_ack <= 1'b0;
        if (reset || !dma_snoop_grant)
            dma_done <= 1'b0;
        else if (dma_ack)
            dma_done <= 1'b1;

        if (reset || dma_ack) begin
            dma_busy <= 1'b0;
            dma_issue <= '0;
            dma_waiting <= '0;
        end else if (dma_busy) begin
            // Hold the CPU bus until the last word is answered. A line
            // outside RAM reads as all ones and drops writes.
            dma_issue <= dma_issue_next;
            dma_waiting <= dma_waiting_next;
            if (dma_reply_ack) begin
                dma_rdata[32 * dma_reply +: 32] <= ram_rdata;
                dma_reply <= dma_reply + 1'b1;
            end
            dma_ack <= dma_issue_next == 0 && dma_waiting_next == 0;
        end else if (dma_snoop_req && dma_snoop_grant) begin
            dma_busy <= 1'b1;
            dma_issue <= dma_in_ram ? dma_words : 4'b0000;
            dma_reply <= '0;
            dma_rdata <= '1;
        end
    end
endmodule
