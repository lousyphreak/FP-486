// Second-generation MT-32 reverb chip, after Nuked-MT32's model of
// InfoSecDJ's die decap. It runs a 64-step program per 32 kHz sample from a
// 32 KiB ROM over a 16K x 16 delay RAM. The LA32 drives two steps per
// partial.
//
// While it waits for the start pulse, the chip computes the partial's two
// steps ahead (six clocks): both program words, both delay-memory reads,
// with the first step's write forwarded to the second step's read, and all
// four accumulator operations. A control write restarts that computation.
// The start pulse commits the two steps, both delay-memory writes included,
// on the start clock, or once the computation completes. busy covers the
// clocks from an accepted start to the commit, and control writes are only
// accepted while not busy, between two partials.
//
// The ROM loads through rom_load (or from ROM_INIT, 8192 32-bit words with
// the byte at the lowest address in bits 7:0). Reset clears the delay RAM in
// 16,384 clocks.
module mt32_reverb #(
    parameter string ROM_INIT = ""
) (
    input  wire        clk, reset,
    input  wire        rom_load,
    input  wire [14:0] rom_load_address,
    input  wire [7:0]  rom_load_data,
    input  wire        start,
    // The input samples that replace the chip's input before the steps of
    // partials 4 and 20, LA32 output words, which the chip halves. Each must
    // hold from the end of the previous partial until its partial's steps
    // complete.
    input  wire signed [15:0] input4, input20,
    output wire        busy,
    // Control writes with the CPU data byte: 0 ROM bank (0x0200), 1 the
    // 0x0400 register, 2 the 0x0800 register.
    input  wire        ctrl_write,
    input  wire [1:0]  ctrl_select,
    /* verilator lint_off UNUSEDSIGNAL */
    input  wire [7:0]  ctrl_data,       // bits 3:0 (bank: 2:1) are used
    /* verilator lint_on UNUSEDSIGNAL */
    output logic signed [15:0] out0, out1
);
    typedef enum logic [2:0] {CLEAR, V0, V1, V2, V3, V4, READY} state_t;
    state_t state;
    logic accepted;
    assign busy = accepted || state == CLEAR;
    wire go = accepted || start;

    logic [31:0] rom [8192];
    logic [15:0] ram [16384];
    initial if (ROM_INIT != "") $readmemh(ROM_INIT, rom);

    logic [13:0] clear_address;
    logic [5:0] step;             // first step of the partial (even)
    logic [15:0] samples;
    logic [1:0] bank;
    /* verilator lint_off UNUSEDSIGNAL */
    logic [4:0] saw0, saw1;       // bit 0 is always 0, as in the reference
    /* verilator lint_on UNUSEDSIGNAL */
    logic [4:0] high;             // hiaddrsaw bits 12:8
    logic [1:0] shift_sel;
    logic signed [15:0] in_sample, accum, shifter, ramin;
    logic shifter_add;
    logic [7:0] ctrl0, ctrl1;
    logic [1:0] ctrlext;

    // The two steps (A, B) computed ahead.
    logic [31:0] word_a, word_b;
    logic [15:0] ram_qa, ram_qb;
    logic [13:0] addr_a, addr_b;
    logic [32:0] op_a0, op_a, op_b0, op_b;
    logic signed [15:0] data_a, ramin_a, read_b;

    // One accumulator operation (accum_op in the reference).
    /* verilator lint_off UNUSEDSIGNAL */
    function automatic logic [32:0] accum_op(input logic [7:0] ctrl, input logic ext,
                                             input logic [1:0] sel, input logic [32:0] st,
                                             input logic signed [15:0] rin);
        logic signed [15:0] acc, sh;
        logic sh_add;
        logic signed [17:0] sum;
        logic signed [15:0] acc_n, sh_n;
        logic add_n;
        logic [3:0] mask;
        {acc, sh, sh_add} = st;
        mask = {ctrl[7:5], ext};
        acc_n = acc;
        if (!ctrl[4]) acc_n = '0;
        else if (mask[sel]) begin
            sum = 18'(acc) + 18'(sh) + 18'(sh_add);
            if (sum > 18'sd32767) acc_n = 16'sd32767;
            else if (sum < -18'sd32768) acc_n = -16'sd32768;
            else acc_n = sum[15:0];
            if (ctrl[3]) acc_n = ~acc_n;
        end
        add_n = sh[0];
        sh_n = sh >>> 1;
        if (!ctrl[2]) sh_n = rin;
        if (!sh_n[15]) add_n = 1'b0;
        return {acc_n, sh_n, add_n};
    endfunction
    /* verilator lint_on UNUSEDSIGNAL */

    wire [3:0] saw1v = saw0[4] ? 4'hf : saw1[4:1];
    wire signed [15:0] in_now = step == 6'd8 ? input4 >>> 1 : step == 6'd40 ? input20 >>> 1 : in_sample;
    wire write_a = !word_a[9], write_b = !word_b[9];
    wire signed [15:0] data_b = word_b[8] ? in_now : op_b[32:17];
    wire signed [15:0] ramin_b = write_b ? data_b : read_b;
    wire commit = state == READY && go;

    // Program ROM: port A loads and reads step A's word, port B reads step B's.
    wire [12:0] rom_addr_a = rom_load ? rom_load_address[14:2] : {bank, high, step};
    always_ff @(posedge clk) begin
        for (int lane = 0; lane < 4; lane++)
            if (rom_load && rom_load_address[1:0] == 2'(lane))
                rom[rom_addr_a][8 * lane +: 8] <= rom_load_data;
        if (state == V0) word_a <= rom[rom_addr_a];
    end
    always_ff @(posedge clk) if (state == V0) word_b <= rom[{bank, high, step | 6'd1}];

    // Delay RAM: both ports read ahead (V2) and write on the commit.
    wire clearing = state == CLEAR;
    wire [13:0] ram_addr_a = clearing ? clear_address : addr_a;
    wire ram_we_a = clearing || (commit && write_a && !(write_b && addr_a == addr_b));
    always_ff @(posedge clk) begin
        if (ram_we_a) ram[ram_addr_a] <= clearing ? 16'd0 : data_a;
        if (state == V2) ram_qa <= ram[ram_addr_a];
    end
    always_ff @(posedge clk) begin
        if (commit && write_b) ram[addr_b] <= data_b;
        if (state == V2) ram_qb <= ram[addr_b];
    end

    always_ff @(posedge clk) begin
        if (reset) begin
            state <= CLEAR;
            accepted <= 1'b0;
            clear_address <= '0;
            {step, samples, bank, saw0, saw1, high, shift_sel} <= '0;
            {in_sample, accum, shifter, ramin, out0, out1} <= '0;
            shifter_add <= 1'b0;
            {ctrl0, ctrl1, ctrlext} <= '0;
        end else begin
            if (start) accepted <= 1'b1;
            case (state)
                CLEAR: begin
                    clear_address <= clear_address + 1'b1;
                    if (&clear_address) state <= V0;
                end
                // Step A's first operation; both words are read.
                V0: begin
                    op_a0 <= accum_op(ctrl0, ctrlext[1], shift_sel, {accum, shifter, shifter_add}, ramin);
                    state <= V1;
                end
                V1: begin
                    op_a <= accum_op(ctrl1, ctrlext[0], shift_sel, op_a0, ramin);
                    addr_a <= samples[13:0] + {word_a[21:16], word_a[7:0]};
                    addr_b <= samples[13:0] + {word_b[21:16], word_b[7:0]};
                    state <= V2;
                end
                V2: begin
                    data_a <= word_a[8] ? in_now : op_a[32:17];
                    state <= V3;
                end
                // Step B, with step A's delay-memory value.
                V3: begin
                    ramin_a <= write_a ? data_a : ram_qa;
                    op_b0 <= accum_op(word_a[15:8], word_a[23], shift_sel, op_a, write_a ? data_a : ram_qa);
                    read_b <= write_a && addr_a == addr_b ? data_a : ram_qb;
                    state <= V4;
                end
                V4: begin
                    op_b <= accum_op(word_a[31:24], word_a[22], shift_sel, op_b0, ramin_a);
                    state <= READY;
                end
                READY: if (go) begin
                    accepted <= 1'b0;
                    if (step == 6'd48) out0 <= accum;
                    if ((step | 6'd1) == 6'd57) out1 <= op_a[32:17];
                    {accum, shifter, shifter_add} <= op_b;
                    ramin <= ramin_b;
                    ctrl0 <= word_b[15:8];
                    ctrl1 <= word_b[31:24];
                    ctrlext <= word_b[23:22];
                    in_sample <= in_now;
                    step <= step + 6'd2;
                    if ((step | 6'd1) == 6'd63) begin
                        samples <= samples + 1'b1;
                        high <= {saw0[3:1], saw1v[3:2]};
                        shift_sel <= saw1v[1:0];
                    end
                    state <= V0;
                end
                default: state <= V0;
            endcase
            if (ctrl_write && !busy) begin
                case (ctrl_select)
                    2'd0: bank <= ctrl_data[2:1];
                    2'd1: saw1 <= {ctrl_data[3:0], 1'b0};
                    2'd2: saw0 <= {ctrl_data[3:0], 1'b0};
                    default: ;
                endcase
                if (state != CLEAR) state <= V0;
            end
        end
    end
endmodule
