// The vertex engine: a 4-lane floating point processor that runs a program
// for every vertex. 64 threads share it. A thread issues one instruction and
// goes back to the ready queue when that has written its result, so that
// instructions never wait for each other and the pipeline takes one every
// clock while enough vertices are there.
//
//   clock 0-1  instruction fetch
//         2-3  operands from the register files
//         4    swizzle, negate, literals
//         5-8  multiply          (5-13 the scalar functions)
//         9-13 add, or the first two sums of a dot product
//        14-18 the dot product's last sum
//        19    result, then written to the registers and the vertex buffer
//
// Instruction (65 bits, bit 0 first): op 4, saturate, destination 3,
// output, mask 4 (x first), constant 8, + clip plane, operands a b c of
// {file 2, index 3, swizzle 8, negate}, end. Files: 0 registers, 1 inputs
// (one input register per instruction), 2 the constant, 3 literals. Writes
// to an output also go to the register of the same number.
module g3d_vs (
    input  wire clk, reset,
    input  wire ucode_we,
    input  wire [8:0] ucode_addr,
    input  wire [64:0] ucode_data,
    input  wire const_we,
    input  wire [g3d_pkg::VERW+7:0] const_addr,
    input  wire [127:0] const_data,
    // A free thread, whose registers can be loaded
    output wire free_valid,
    output wire [g3d_pkg::THW-1:0] free_thread,
    input  wire free_take,
    input  wire [3:0] in_we,
    input  wire [g3d_pkg::THW-1:0] in_thread,
    input  wire [2:0] in_reg,
    input  wire [3:0][31:0] in_data,
    input  wire tmp_we,
    output wire tmp_ready,
    input  wire [2:0] tmp_reg,
    // Starts a loaded thread
    input  wire start,
    output wire start_ready,
    input  wire [g3d_pkg::THW-1:0] start_thread,
    input  wire [8:0] start_pc,
    input  wire [2:0] start_rel,
    input  wire [g3d_pkg::SLOTW-1:0] start_slot,
    input  wire [5:0] start_present,       // inputs that were loaded
    input  wire [g3d_pkg::VERW-1:0] start_version,     // of the constants
    // Results
    output logic out_valid,
    output logic [g3d_pkg::SLOTW-1:0] out_slot,
    output logic [2:0] out_reg,
    output logic [3:0] out_mask,
    output logic [3:0][31:0] out_data,
    output logic done,
    output logic [g3d_pkg::SLOTW-1:0] done_slot,
    output wire idle
);
    import g3d_pkg::*;
    localparam int L = 20;                 // clocks from issue to the result
    typedef struct packed {
        logic neg;
        logic [3:0][1:0] swz;
        logic [2:0] idx;
        logic [1:0] file;
    } operand_t;
    typedef struct packed {
        logic last;
        operand_t c, b, a;
        logic rel;
        logic [7:0] k;
        logic [3:0] mask;
        logic out;
        logic [2:0] dst;
        logic sat;
        logic [3:0] op;
    } ins_t;

    // ------------------------------------------------------------- threads
    logic [THW:0] used;
    wire free_none;
    // The free list starts with all threads: counted out once, then recycled
    logic [THW:0] fresh;
    wire recycled_valid;
    wire [THW-1:0] recycled;
    logic retire;
    logic [THW-1:0] retire_thread;
    assign free_valid = !fresh[THW] || recycled_valid;
    assign free_thread = !fresh[THW] ? fresh[THW-1:0] : recycled;
    g3d_fifo #(.W(THW), .DEPTH(1 << THW)) free_list (
        .clk, .reset, .push(retire), .din(retire_thread), .pop(free_take && fresh[THW]), .dout(recycled),
        .valid(recycled_valid), .full(), .count()
    );
    assign free_none = used == 0;
    assign idle = free_none;
    always_ff @(posedge clk)
        if (reset) {fresh, used} <= '0;
        else begin
            if (free_take && !fresh[THW]) fresh <= fresh + 1'b1;
            used <= used + (THW+1)'(free_take) - (THW+1)'(retire);
        end

    (* ram_style = "distributed" *) logic [VERW+SLOTW+8:0] info [1 << THW];
    always_ff @(posedge clk) if (start) info[start_thread] <= {start_version, start_rel, start_slot, start_present};

    // Ready queue: a thread and its program counter
    logic back_valid;
    logic [THW+8:0] back;
    wire ready_valid;
    wire [THW+8:0] ready;
    assign start_ready = !back_valid;
    g3d_fifo #(.W(THW + 9), .DEPTH(1 << THW)) ready_queue (
        .clk, .reset, .push(back_valid || start), .din(back_valid ? back : {start_thread, start_pc}),
        .pop(ready_valid), .dout(ready), .valid(ready_valid), .full(), .count()
    );

    // --------------------------------------------------------------- fetch
    logic [L:0] v;                         // v[n]: an instruction in clock n
    logic [THW+8:0] at0;
    always_ff @(posedge clk) begin
        at0 <= ready;
        v <= reset ? '0 : {v[L-1:0], ready_valid};
    end
    wire [64:0] ucode_q;
    g3d_ram #(.W(65), .DEPTH(512)) ucode (
        .clk, .we(ucode_we), .wa(ucode_addr), .d(ucode_data), .ra(at0[8:0]), .q(ucode_q)
    );
    wire ins_t ins = ucode_q;              // clock 2
    logic [THW+8:0] at1, at2;
    always_ff @(posedge clk) {at2, at1} <= {at1, at0};
    wire [THW-1:0] th2 = at2[9 +: THW];
    wire [VERW+SLOTW+8:0] info2 = info[th2];

    // The thread returns with its result written: the read of the next
    // instruction starts 5 clocks after the queue.
    localparam int BACK = L - 3;
    wire end2 = ins.last;
    wire [THW+8:0] back_d;
    wire back_last;
    g3d_delay #(.W(THW + 10), .N(BACK - 2)) back_delay (.clk, .d({end2, th2, at2[8:0] + 9'd1}), .q({back_last, back_d}));
    assign back = back_d;
    assign back_valid = v[BACK] && !back_last;

    // ------------------------------------------------------------ operands
    logic wb_valid;
    logic [THW-1:0] wb_thread;
    logic [2:0] wb_reg;
    logic [3:0] wb_mask;
    logic [3:0][31:0] wb_data;
    assign tmp_ready = !wb_valid;
    wire tmp_load = tmp_we && tmp_ready;
    wire [3:0] tw = wb_valid ? wb_mask : {4{tmp_load}};
    wire [THW+2:0] twa = wb_valid ? {wb_thread, wb_reg} : {in_thread, tmp_reg};
    wire [3:0][31:0] twd = wb_valid ? wb_data : in_data;
    wire [2:0] in_idx = ins.a.file == 2'd1 ? ins.a.idx : ins.b.file == 2'd1 ? ins.b.idx : ins.c.idx;
    logic [7:0] k_addr;
    assign k_addr = ins.k + (ins.rel ? 8'(info2[SLOTW+6 +: 3]) : 8'd0);
    wire [3:0][31:0] ta, tb, tc, vi;
    wire [127:0] ki;
    for (genvar l = 0; l < 4; l++) begin : lane_ram
        g3d_ram #(.W(32), .DEPTH(8 << THW)) ra (.clk, .we(tw[l]), .wa(twa), .d(twd[l]), .ra({th2, ins.a.idx}), .q(ta[l]));
        g3d_ram #(.W(32), .DEPTH(8 << THW)) rb (.clk, .we(tw[l]), .wa(twa), .d(twd[l]), .ra({th2, ins.b.idx}), .q(tb[l]));
        g3d_ram #(.W(32), .DEPTH(8 << THW)) rc (.clk, .we(tw[l]), .wa(twa), .d(twd[l]), .ra({th2, ins.c.idx}), .q(tc[l]));
        g3d_ram #(.W(32), .DEPTH(8 << THW)) ri (.clk, .we(in_we[l]), .wa({in_thread, in_reg}), .d(in_data[l]),
                                           .ra({th2, in_idx}), .q(vi[l]));
    end
    g3d_ram #(.W(128), .DEPTH(256 << VERW)) constants (
        .clk, .we(const_we), .wa(const_addr), .d(const_data), .ra({info2[SLOTW+9 +: VERW], k_addr}), .q(ki)
    );

    ins_t i3, i4;
    logic [5:0] present3, present4;
    always_ff @(posedge clk) begin
        {i4, i3} <= {i3, ins};
        {present4, present3} <= {present3, info2[5:0]};
    end

    // Inputs a vertex does not have: colours 1, everything else 0 0 0 1
    localparam logic [31:0] ONE = 32'h3f800000;
    function automatic logic [31:0] literal(input logic [2:0] n);
        case (n)
            3'd0: return 32'h0;
            3'd1: return ONE;
            3'd2: return 32'h3f000000;
            3'd3: return 32'h40000000;
            3'd4: return 32'hbf800000;
            3'd5: return 32'h3e800000;
            3'd6: return 32'h41200000;
            default: return 32'h3b808081;
        endcase
    endfunction
    function automatic logic [3:0][31:0] pick(input operand_t o, input logic [3:0][31:0] t, input logic [3:0][31:0] in,
                                              input logic [3:0][31:0] k, input logic [5:0] present);
        logic [3:0][31:0] v, w, fixed;
        logic [1:0] source;
        source = o.file == 2'd1 && !(o.idx < 3'd6 && present[o.idx]) ? 2'd3 : o.file;
        for (int l = 0; l < 4; l++) begin
            fixed[l] = o.file[1] ? literal(o.idx) : l == 3 || o.idx == 3'd2 ? ONE : 32'h0;
            case (source)
                2'd0: v[l] = t[l];
                2'd1: v[l] = in[l];
                2'd2: v[l] = k[l];
                default: v[l] = fixed[l];
            endcase
        end
        for (int l = 0; l < 4; l++) begin
            w[l] = v[o.swz[l]];
            w[l][31] = w[l][31] ^ o.neg;
        end
        return w;
    endfunction
    logic [3:0][31:0] a5, b5, c5;
    logic [3:0] op5;
    always_ff @(posedge clk) begin
        a5 <= pick(i4.a, ta, vi, ki, present4);
        b5 <= pick(i4.b, tb, vi, ki, present4);
        c5 <= pick(i4.c, tc, vi, ki, present4);
        op5 <= i4.op;
    end

    // ---------------------------------------------------------- arithmetic
    // Operands are registered in clock 5, products in 9, sums in 14, the
    // last sum in 19. Minimum, maximum and the comparisons take c's place, and
    // the product is 0.
    function automatic logic less(input logic [31:0] x, input logic [31:0] y);
        logic xz, yz;
        xz = x[30:23] == 0;
        yz = y[30:23] == 0;
        if (xz && yz) return 1'b0;
        if (xz) return !y[31];
        if (yz) return x[31];
        if (x[31] != y[31]) return x[31];
        return x[31] ? x[30:0] > y[30:0] : x[30:0] < y[30:0];
    endfunction
    wire compares = op5 >= 4'd3 && op5 <= 4'd6;
    logic [3:0][31:0] c6;
    always_ff @(posedge clk)
        for (int l = 0; l < 4; l++) begin
            automatic logic lt;
            automatic logic [1:0] source;
            lt = less(a5[l], b5[l]);
            source = !compares ? 2'd0 : op5[2:1] == 2'b11 || op5[0] && op5[2] ? 2'd3 : lt == op5[0] ? 2'd1 : 2'd2;
            for (int b = 0; b < 32; b++)
                case (source)
                    2'd0: c6[l][b] <= c5[l][b];
                    2'd1: c6[l][b] <= a5[l][b];
                    2'd2: c6[l][b] <= b5[l][b];
                    default: c6[l][b] <= ONE[b] && lt == op5[0];
                endcase
        end
    wire [3:0][31:0] product, sum, c9;
    wire [31:0] dot, sfu14;
    wire [3:0] op9, op14, op19;
    g3d_delay #(.W(4), .N(4)) od1 (.clk, .d(op5), .q(op9));
    g3d_delay #(.W(4), .N(5)) od2 (.clk, .d(op9), .q(op14));
    g3d_delay #(.W(4), .N(5)) od3 (.clk, .d(op14), .q(op19));
    g3d_delay #(.W(128), .N(3)) cd (.clk, .d(c6), .q(c9));
    wire dot9 = op9 == 4'd1 || op9 == 4'd2;
    for (genvar l = 0; l < 4; l++) begin : lane
        g3d_fmul multiply (.clk, .zero(compares), .a(a5[l]), .b(b5[l]), .q(product[l]));
    end
    g3d_fadd add0 (.clk, .a(product[0]), .b(dot9 ? product[1] : c9[0]), .q(sum[0]));
    g3d_fadd add1 (.clk, .a(dot9 ? product[2] : product[1]), .b(!dot9 ? c9[1] : op9 == 4'd1 ? 32'h0 : product[3]), .q(sum[1]));
    g3d_fadd add2 (.clk, .a(product[2]), .b(c9[2]), .q(sum[2]));
    g3d_fadd add3 (.clk, .a(product[3]), .b(c9[3]), .q(sum[3]));
    g3d_fadd last_sum (.clk, .a(sum[0]), .b(sum[1]), .q(dot));
    logic [1:0] function5;
    assign function5 = 2'(op5 - 4'd7);
    g3d_sfu functions (.clk, .op(function5), .a(a5[0]), .q(sfu14));

    logic [3:0][31:0] other15;
    wire [3:0][31:0] other19;
    always_ff @(posedge clk) other15 <= op14 >= 4'd7 ? {4{sfu14}} : sum;
    g3d_delay #(.W(128), .N(4)) otherd (.clk, .d(other15), .q(other19));

    // -------------------------------------------------------------- result
    logic last20;
    typedef struct packed {
        logic last, out, sat;
        logic [THW-1:0] thread;
        logic [SLOTW-1:0] slot;
        logic [2:0] dst;
        logic [3:0] mask;
    } side_t;
    wire side_t side19;
    g3d_delay #(.W($bits(side_t)), .N(17)) sided (
        .clk, .d(side_t'{last: ins.last, out: ins.out, sat: ins.sat, thread: th2, slot: info2[6 +: SLOTW], dst: ins.dst, mask: ins.mask}),
        .q(side19)
    );
    always_ff @(posedge clk) begin
        automatic logic [31:0] r;
        for (int l = 0; l < 4; l++) begin
            r = op19 == 4'd1 || op19 == 4'd2 ? dot : other19[l];
            wb_data[l] <= !side19.sat ? r : r[31] ? 32'h0 : r[30:23] >= 8'd127 ? ONE : r;
        end
        wb_valid <= v[19] && !reset;
        {wb_thread, wb_reg, wb_mask} <= {side19.thread, side19.dst, side19.mask};
        out_valid <= v[19] && side19.out && !reset;
        {out_slot, out_reg, out_mask} <= {side19.slot, side19.dst, side19.mask};
        // The vertex is complete a clock after its last write.
        retire <= wb_valid && last20;
        retire_thread <= wb_thread;
        done_slot <= out_slot;
        last20 <= side19.last;
    end
    assign out_data = wb_data;
    assign done = retire;
endmodule
