// Keeps the ViRGE's command ring (virge_cmd_dma.sv) in step between the CPU
// and DDR3. The core reads the ring straight from DDR3, past the CPU bus,
// the L1 cache and the RAM cache. The guard takes the part that a PC's
// chipset plays by snooping every read of a bus master:
//   - The ring becomes write-through in the L1 (wt_*, driven to WB/WT#), so
//     the CPU's writes to it always reach the RAM cache, which passes them on
//     to DDR3 itself.
//   - Lines that the L1 already held may be modified. Once per ring, each is
//     snooped with an invalidating request that moves no data (mem_sel 0).
//   - The RAM cache's write buffer empties what it holds (drain_req), at
//     every sync.
// After sync_ack, DDR3 has all that the CPU wrote to the ring before
// sync_req. A ring outside of memory gets sync_fault.
//
// The ring stays write-through until another one takes its place, so
// software can stop and start the DMA without another round of snoops.
module ring_guard (
    input  wire         clk, reset,
    input  wire [31:12] base,
    input  wire         size_64k,           // rather than 4 KiB
    input  wire         sync_req,           // holds until sync_ack
    output logic        sync_ack, sync_fault,
    output logic        wt_valid,
    output logic [31:12] wt_base,
    output logic        wt_64k,
    // To dma_line_mux: always a write, of no bytes.
    output logic        mem_req,
    output wire [31:4]  mem_addr,
    input  wire         mem_ack,
    output logic        drain_req,
    input  wire         drain_done
);
    typedef enum logic [1:0] {IDLE, SNOOP, DRAIN} state_t;
    state_t state;
    logic [15:4] line;                      // in the ring
    wire last_line = &line[11:4] && (&line[15:12] || !wt_64k);
    assign mem_addr = {wt_base[31:16], wt_base[15:12] | line[15:12], line[11:4]};
    wire in_memory = memory_map_pkg::memory_address({base, 10'h0}) && !memory_map_pkg::boot_alias({base, 10'h0});

    always_ff @(posedge clk) begin
        sync_ack <= 1'b0;
        sync_fault <= 1'b0;
        if (reset) begin
            state <= IDLE;
            wt_valid <= 1'b0;
            mem_req <= 1'b0;
            drain_req <= 1'b0;
        end else case (state)
            IDLE: if (sync_req && !sync_ack) begin
                if (!in_memory)
                    {sync_ack, sync_fault} <= 2'b11;
                else if (wt_valid && wt_base == base && wt_64k == size_64k) begin
                    drain_req <= 1'b1;
                    state <= DRAIN;
                end else begin
                    wt_valid <= 1'b1;
                    wt_base <= base;
                    wt_64k <= size_64k;
                    line <= '0;
                    state <= SNOOP;
                end
            end
            // The request drops for a clock between lines.
            SNOOP: if (mem_ack) begin
                mem_req <= 1'b0;
                line <= line + 1'b1;
                if (last_line) begin
                    drain_req <= 1'b1;
                    state <= DRAIN;
                end
            end else
                mem_req <= 1'b1;
            default: if (drain_done) begin
                drain_req <= 1'b0;
                sync_ack <= 1'b1;
                state <= IDLE;
            end
        endcase
    end
endmodule
