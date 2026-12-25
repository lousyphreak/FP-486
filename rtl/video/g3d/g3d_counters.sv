// Performance counters: how many clocks each of N events is there. They
// always count. A snapshot copies all of them within 2 * N clocks, and two
// readers take it from there at their leisure; what happened in between two
// snapshots is the difference.
//
// Every event has 8 bits of its own, which are added to 48 bits in a block
// RAM in turn. So the events should be registers near where they arise, and
// nothing else has to be close to anything.
module g3d_counters #(
    parameter int N = 96
) (
    input  wire clk, reset,
    input  wire [N-1:0] events,
    input  wire ask,                       // a pulse: take a snapshot
    output logic busy,                     // until it is there
    // The value follows its index within 8 clocks.
    input  wire [1:0][6:0] index,
    output logic [1:0][47:0] value
);
    localparam int GROUPS = (N + 7) / 8;
    logic phase;                           // two clocks an index: one for the total, one for the snapshot
    logic [6:0] at;
    logic [N-1:0] seen;
    logic [N-1:0][7:0] few;
    logic [GROUPS-1:0][7:0] some;          // few[] of the lowest bits of `at`
    logic [3:0] some_group;
    always_ff @(posedge clk) begin
        phase <= !phase;
        if (phase) at <= at == 7'(N - 1) ? '0 : at + 1'b1;
        seen <= events;
        for (int i = 0; i < N; i++)
            if (!phase && at == 7'(i)) few[i] <= 8'(seen[i]);
            else few[i] <= few[i] + 8'(seen[i]);
        for (int g = 0; g < GROUPS; g++) some[g] <= 8*g + 32'(at[2:0]) < N ? few[8*g + 32'(at[2:0])] : '0;
        some_group <= at[6:3];
        if (reset) {phase, at} <= '0;
    end

    // {snapshot, index}
    (* ram_style = "block" *) logic [47:0] mem [256];
    initial for (int i = 0; i < 256; i++) mem[i] = '0;
    logic [7:0] ra, wa;
    logic we;
    logic [47:0] wd, read1, read2;
    logic [6:0] at1, at2, at3;
    logic [4:1] first;                     // the clocks after `at` was new
    logic [3:1][1:0] reader;               // the snapshot is read for reader 0, 1
    logic [7:0] add2, add3;
    logic asked, keeps;
    always_ff @(posedge clk) begin
        // Clock 0, !phase: an event's few bits, and the address of its total.
        // Then the address of what a reader wants.
        ra <= !phase ? {1'b0, at} : {1'b1, index[at[0]]};
        first <= {first[3:1], !phase};
        reader <= {reader[2:1], phase ? 2'b01 << at[0] : 2'b00};
        // 1, 2: the memory with its output register
        read1 <= mem[ra];
        read2 <= read1;
        {at1, add2} <= {at, some[some_group]};
        {at2, add3} <= {at1, add2};
        // 3: the sum. 4: it is written, 5: once more for the snapshot
        if (first[3]) begin
            wd <= read2 + 48'(add3);
            at3 <= at2;
        end
        we <= first[3] || (first[4] && keeps);
        wa <= first[3] ? {1'b0, at2} : {1'b1, at3};
        if (we) mem[wa] <= wd;
        for (int r = 0; r < 2; r++) if (reader[3][r]) value[r] <= read2;

        // A snapshot begins with event 0.
        if (first[3] && at2 == 0) begin
            keeps <= asked;
            asked <= 1'b0;
        end
        if (ask) asked <= 1'b1;
        busy <= ask || asked || keeps;
        if (reset) {asked, keeps, we, first, reader, busy} <= '0;
    end
endmodule
