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

// The same with lanes that are written singly
module g3d_lane_ram #(
    parameter int LANES = 4,
    parameter int W = 9,
    parameter int DEPTH = 512
) (
    input  wire clk,
    input  wire [LANES-1:0] we,
    input  wire [$clog2(DEPTH)-1:0] wa,
    input  wire [LANES*W-1:0] d,
    input  wire [$clog2(DEPTH)-1:0] ra,
    output logic [LANES*W-1:0] q
);
    (* ram_style = "block" *) logic [LANES*W-1:0] mem [DEPTH];
    logic [LANES*W-1:0] r;
    always_ff @(posedge clk) begin
        for (int i = 0; i < LANES; i++) if (we[i]) mem[wa][W*i +: W] <= d[W*i +: W];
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

// (d - a, or d + a if not `minus`; without a if `zero`) * b + c in a DSP
// slice. Vivado does not find the slice's subtraction ahead of the
// multiplier by itself: the slice is written out for it. b goes in a clock
// after a, d, minus and zero if INPUT, otherwise with them; c a clock after
// b; q is there two clocks after b, 2 or 3 registers further.
module g3d_presub #(
    parameter int W = 21,
    parameter int INPUT = 1                // a register for a, d, minus and zero
) (
    input  wire clk,
    input  wire signed [10:0] a, d,
    input  wire minus, zero,
    input  wire signed [9:0] b,
    input  wire signed [W-1:0] c,
    output wire signed [W-1:0] q
);
`ifdef SYNTHESIS
    wire [47:0] p;
    DSP48E1 #(
        .USE_DPORT("TRUE"), .AREG(INPUT), .ACASCREG(INPUT), .BREG(1), .BCASCREG(1), .DREG(INPUT), .ADREG(1), .CREG(1), .MREG(1), .PREG(1),
        .INMODEREG(INPUT), .OPMODEREG(0), .ALUMODEREG(0), .CARRYINREG(0), .CARRYINSELREG(0)
    ) slice (
        .CLK(clk), .A(30'(a)), .D(25'(d)), .B(18'(b)), .C(48'(c)), .P(p),
        .INMODE({1'b0, minus, 1'b1, zero, 1'b0}), .OPMODE(7'b0110101), .ALUMODE(4'b0000),
        .CARRYIN(1'b0), .CARRYINSEL(3'b000), .CEC(1'b1), .CEM(1'b1), .CEP(1'b1),
        .CEA1(1'b0), .CEA2(1'(INPUT)), .CEB1(1'b0), .CEB2(1'b1), .CED(1'(INPUT)), .CEAD(1'b1), .CECTRL(1'b0), .CEALUMODE(1'b0), .CEINMODE(1'(INPUT)),
        .CECARRYIN(1'b0),
        .RSTA(1'b0), .RSTB(1'b0), .RSTC(1'b0), .RSTD(1'b0), .RSTM(1'b0), .RSTP(1'b0), .RSTCTRL(1'b0), .RSTALUMODE(1'b0), .RSTINMODE(1'b0),
        .RSTALLCARRYIN(1'b0), .ACIN(30'b0), .BCIN(18'b0), .PCIN(48'b0), .CARRYCASCIN(1'b0), .MULTSIGNIN(1'b0),
        .ACOUT(), .BCOUT(), .PCOUT(), .CARRYCASCOUT(), .MULTSIGNOUT(), .CARRYOUT(), .OVERFLOW(), .UNDERFLOW(), .PATTERNDETECT(), .PATTERNBDETECT()
    );
    assign q = p[W-1:0];
`else
    logic signed [10:0] a1, d1;
    logic minus1, zero1;
    if (INPUT != 0) always_ff @(posedge clk) {a1, d1, minus1, zero1} <= {a, d, minus, zero};
    else assign {a1, d1, minus1, zero1} = {a, d, minus, zero};
    logic signed [11:0] ad;
    logic signed [9:0] b2;
    logic signed [W-1:0] m, c3, p;
    always_ff @(posedge clk) begin
        ad <= zero1 ? 12'(d1) : minus1 ? 12'(d1) - 12'(a1) : 12'(d1) + 12'(a1);
        b2 <= b;
        m <= W'(ad * b2);
        c3 <= c;
        p <= m + c3;
    end
    assign q = p;
`endif
endmodule

// d + 1, or d. The carry chain is written out so that what makes d goes into
// the same LUTs; Vivado takes a LUT more for every bit.
module g3d_plus1 #(
    parameter int W = 9
) (
    input  wire [W-1:0] d,
    input  wire one,
    output wire [W-1:0] q
);
`ifdef SYNTHESIS
    localparam int N = (W + 3) / 4;
    wire [4*N-1:0] o, c;
    wire [4*N-1:0] s = (4*N)'(d);
    assign q = o[W-1:0];
    for (genvar i = 0; i < N; i++) begin : g
        if (i == 0) CARRY4 chain (.CO(c[3:0]), .O(o[3:0]), .CI(1'b0), .CYINIT(one), .DI(4'b0), .S(s[3:0]));
        else CARRY4 chain (.CO(c[4*i +: 4]), .O(o[4*i +: 4]), .CI(c[4*i - 1]), .CYINIT(1'b0), .DI(4'b0), .S(s[4*i +: 4]));
    end
`else
    assign q = d + W'(one);
`endif
endmodule
