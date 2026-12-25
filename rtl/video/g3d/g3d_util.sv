// First-word-fall-through FIFO in distributed RAM. DEPTH is a power of two.
module g3d_fifo #(
    parameter int W = 32,
    parameter int DEPTH = 16
) (
    input  wire clk, reset,
    input  wire push,
    input  wire [W-1:0] din,
    input  wire pop,
    output wire [W-1:0] dout,
    output wire valid, full,
    output logic [$clog2(DEPTH):0] count
);
    localparam int A = $clog2(DEPTH);
    (* ram_style = "distributed" *) logic [W-1:0] mem [DEPTH];
    logic [A-1:0] rp, wp;
    logic not_empty, is_full;
    assign valid = not_empty;
    assign full = is_full;
    assign dout = mem[rp];
    wire do_push = push && !is_full, do_pop = pop && not_empty;
    wire [A:0] next = count + (A+1)'(do_push) - (A+1)'(do_pop);
    always_ff @(posedge clk) begin
        if (do_push) mem[wp] <= din;
        if (reset) begin
            {rp, wp, count, not_empty, is_full} <= '0;
        end else begin
            wp <= wp + A'(do_push);
            rp <= rp + A'(do_pop);
            count <= next;
            not_empty <= next != 0;
            is_full <= next[A];
        end
    end
endmodule

// A small table in distributed RAM, read in the same clock. The memory is a
// plain vector: Vivado makes registers of one whose fields are read singly.
module g3d_table #(
    parameter int W = 32,
    parameter int DEPTH = 8
) (
    input  wire clk,
    input  wire we,
    input  wire [$clog2(DEPTH)-1:0] wa,
    input  wire [W-1:0] d,
    input  wire [$clog2(DEPTH)-1:0] ra,
    output wire [W-1:0] q
);
    (* ram_style = "distributed" *) logic [W-1:0] mem [DEPTH];
    always_ff @(posedge clk) if (we) mem[wa] <= d;
    assign q = mem[ra];
endmodule

// A FIFO in block RAM, for wide and deep queues: two clocks from push to
// valid. `count` includes the words in the output stages.
module g3d_bfifo #(
    parameter int W = 72,
    parameter int DEPTH = 512
) (
    input  wire clk, reset,
    input  wire push,
    input  wire [W-1:0] din,
    input  wire pop,
    output wire [W-1:0] dout,
    output wire valid,
    output logic [$clog2(DEPTH):0] count
);
    localparam int A = $clog2(DEPTH);
    (* ram_style = "block" *) logic [W-1:0] mem [DEPTH];
    logic [A-1:0] rp, wp;
    logic [A:0] stored;                    // in the RAM
    logic v1, v2;
    logic [W-1:0] q1, q2;
    // q1 is the RAM's own output latch, q2 its output register
    wire take2 = !v2 || pop;
    wire take1 = !v1 || take2;
    wire read = stored != 0 && take1;
    assign valid = v2;
    assign dout = q2;
    always_ff @(posedge clk) begin
        if (push) mem[wp] <= din;
        if (read) q1 <= mem[rp];
        if (take2) q2 <= q1;
        if (reset) begin
            {rp, wp, stored, v1, v2, count} <= '0;
        end else begin
            wp <= wp + A'(push);
            rp <= rp + A'(read);
            stored <= stored + (A+1)'(push) - (A+1)'(read);
            if (take1) v1 <= read;
            if (take2) v2 <= v1;
            count <= count + (A+1)'(push) - (A+1)'(pop && v2);
        end
    end
endmodule

// N clocks of delay, in shift register LUTs
module g3d_delay #(
    parameter int W = 1,
    parameter int N = 1
) (
    input  wire clk,
    input  wire [W-1:0] d,
    output wire [W-1:0] q
);
    if (N == 0) assign q = d;
    else begin : g
        logic [W-1:0] r [N];
        assign q = r[N-1];
        always_ff @(posedge clk) begin
            r[0] <= d;
            for (int i = 1; i < N; i++) r[i] <= r[i-1];
        end
    end
endmodule

// Valid bits that travel along a pipeline: N clocks, cleared by reset
module g3d_valid #(
    parameter int N = 1
) (
    input  wire clk, reset, d,
    output wire q,
    output wire any
);
    logic [N-1:0] r;
    assign q = r[N-1];
    assign any = |r;
    always_ff @(posedge clk)
        if (reset) r <= '0;
        else r <= N'({r, d});
endmodule

// Block RAM with a write and a read port, read in two clocks
module g3d_ram #(
    parameter int W = 32,
    parameter int DEPTH = 512
) (
    input  wire clk,
    input  wire we,
    input  wire [$clog2(DEPTH)-1:0] wa,
    input  wire [W-1:0] d,
    input  wire [$clog2(DEPTH)-1:0] ra,
    output logic [W-1:0] q
);
    (* ram_style = "block" *) logic [W-1:0] mem [DEPTH];
    logic [W-1:0] r;
    always_ff @(posedge clk) begin
        if (we) mem[wa] <= d;
        r <= mem[ra];
        q <= r;
    end
endmodule

// Block RAM with two read ports, read in two clocks; the first one also writes.
module g3d_ram2 #(
    parameter int W = 32,
    parameter int DEPTH = 1024
) (
    input  wire clk,
    input  wire we,
    input  wire [$clog2(DEPTH)-1:0] a0, a1,
    input  wire [W-1:0] d,
    output logic [W-1:0] q0, q1
);
    (* ram_style = "block" *) logic [W-1:0] mem [DEPTH];
    logic [W-1:0] r0, r1;
    always_ff @(posedge clk) begin
        if (we) mem[a0] <= d;
        r0 <= mem[a0];
        q0 <= r0;
    end
    always_ff @(posedge clk) begin
        r1 <= mem[a1];
        q1 <= r1;
    end
endmodule
