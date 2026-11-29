module ddr_write_buffer (
    input  wire         clk, reset,
    input  wire         store,
    input  wire [27:4]  addr, prefetch_addr, next_addr,
    input  wire [15:0]  sel,
    input  wire [127:0] wdata,
    input  wire         force_drain, drain_start, drain_done,
    output wire         ready, pending, submitted, next_dependency, prefetch_pending, drain_ready,
    output wire [27:4]  drain_addr,
    output wire [15:0]  drain_sel,
    output wire [127:0] drain_data
);
    logic head, active;
    logic [27:4] addresses [0:1];
    logic [15:0] masks [0:1];
    logic [127:0] data [0:1];
    logic [5:0] age;
    wire head_valid = |masks[head];
    wire tail_valid = |masks[!head];
    wire head_match = head_valid && addresses[head] == addr;
    wire tail_match = tail_valid && addresses[!head] == addr;

    // Merge into the newest entry only. Once selected, the head is frozen until ACK.
    wire merge = tail_valid ? tail_match : head_match && !active;
    wire slot = head ^ (head_valid && (tail_valid || !merge));

    assign pending = head_valid;
    assign submitted = active;
    assign ready = merge || !tail_valid;
    // A read of next_addr on the next clock must wait for a buffered store to
    // that line, unless the store's drain has been accepted by then. This uses
    // the drain start and finish of this clock, so a register of it equals the
    // dependency evaluated on the next clock. Stores occur only in a write's
    // lookup, which is never followed directly by a read's lookup.
    wire next_head_match = head_valid && addresses[head] == next_addr;
    wire next_tail_match = tail_valid && addresses[!head] == next_addr;
    assign next_dependency = drain_done ? next_tail_match :
                             (next_head_match && !active && !drain_start) || next_tail_match;
    assign prefetch_pending = (head_valid && addresses[head] == prefetch_addr) ||
                              (tail_valid && addresses[!head] == prefetch_addr);
    assign {drain_addr, drain_sel, drain_data} = {addresses[head], masks[head], data[head]};
    assign drain_ready = head_valid && !active && (tail_valid || (&drain_sel) || (&age) || force_drain);

    always_ff @(posedge clk) begin
        if (reset) begin
            head <= 1'b0;
            active <= 1'b0;
            masks[0] <= '0;
            masks[1] <= '0;
            age <= '0;
        end else begin
            if (drain_start)
                active <= 1'b1;
            if (drain_done) begin
                active <= 1'b0;
                masks[head] <= '0;
                if (tail_valid || (store && slot != head))
                    head <= !head;
            end
            if (store) begin
                addresses[slot] <= addr;
                masks[slot] <= masks[slot] | sel;
                for (int lane = 0; lane < 16; lane++)
                    if (sel[lane])
                        data[slot][8 * lane +: 8] <= wdata[8 * lane +: 8];
                age <= '0;
            end else if (head_valid && !(&age))
                age <= age + 1'b1;
        end
    end
endmodule
