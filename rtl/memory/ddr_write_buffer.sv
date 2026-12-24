module ddr_write_buffer (
    input  wire         clk, reset,
    input  wire         store,
    input  wire [27:4]  addr, next_addr,
    input  wire [15:0]  sel,
    input  wire [127:0] wdata,
    input  wire         force_drain, drain_start, drain_done,
    // drained follows drain once the stores held at its rising edge are in
    // memory. Hold drain until then.
    input  wire         drain,
    output logic        drained,
    output wire         ready, next_ready, pending, submitted, next_dependency, drain_ready,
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
    logic draining;
    logic [1:0] drain_left;             // stores to wait for
    always_ff @(posedge clk) begin
        draining <= drain && !reset;
        drained <= drain && draining && drain_left == 0 && !reset;
        if (reset)
            drain_left <= '0;
        else if (drain && !draining)
            drain_left <= 2'(head_valid) + 2'(tail_valid) - 2'(drain_done);
        else if (drain_done && drain_left != 0)
            drain_left <= drain_left - 1'b1;
    end
    logic drain_ready_q;
    logic [27:4] drain_addr_q;
    logic [15:0] drain_sel_q;
    logic [127:0] drain_data_q;
    // The drain payload copies the head entry. It is offered only when that
    // entry was not changed, started or retired in the previous clock.
    wire drain_now = head_valid && !active && (tail_valid || (&masks[head]) || (&age) || force_drain || drain_left != 0);
    wire head_changes = (store && slot == head) || drain_start || drain_done;
    always_ff @(posedge clk) begin
        drain_ready_q <= !reset && drain_now && !head_changes;
        {drain_addr_q, drain_sel_q, drain_data_q} <= {addresses[head], masks[head], data[head]};
    end
    // Whether a store to next_addr can be accepted on the next clock, for a
    // caller that registers it. Without a store this clock the tail stays,
    // unless the drain finishes and the tail moves to the head.
    assign next_ready = drain_done || !tail_valid || next_tail_match;
    assign drain_ready = drain_ready_q;
    assign {drain_addr, drain_sel, drain_data} = {drain_addr_q, drain_sel_q, drain_data_q};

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
