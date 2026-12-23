// SPDX-License-Identifier: GPL-2.0-or-later
// Derived from Nuked-MT32, Copyright (C) 2024-2026 nukeykt.
//
// Second-generation MT-32 reverb chip, after Nuked-MT32's model of
// InfoSecDJ's die decap. It runs a 64-step program per 32 kHz sample from a
// 32 KiB ROM over a 16K x 16 delay RAM. The LA32 drives two steps per
// partial.
//
// While it waits for the start pulse, the chip computes the partial's two
// steps ahead (seven clocks): both program words, one after the other from
// one ROM port, both delay-memory reads, with the first step's write
// forwarded to the second step's read, and all four accumulator operations
// on one adder. A control write restarts that computation. The start pulse
// commits the two steps, both delay-memory writes included, on the start
// clock, or once the computation completes. busy covers the clocks from an
// accepted start to the commit, and control writes are only accepted while
// not busy, between two partials.
//
// The program ROM (synth_image_ram, 8192 32-bit words) and the delay memory
// (synth_delay_ram) are outside. Both return read data two clocks after the
// address. The delay memory reads on every clock, and the chip uses no read
// that coincides with a write. The synth host clears the delay memory while
// it holds reset.
module mt32_reverb (
    input  wire        clk, reset,
    output wire [14:2] image_address,
    input  wire [31:0] image_rdata,
    output wire [13:0] delay_address_a, delay_address_b,
    output wire        delay_write_a, delay_write_b,
    output wire [15:0] delay_wdata_a, delay_wdata_b,
    input  wire [15:0] delay_rdata_a, delay_rdata_b,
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
    typedef enum logic [2:0] {V0, V1, V2, V3, V4, V5, V6, READY} state_t;
    state_t state;
    logic accepted;
    assign busy = accepted;
    wire go = accepted || start;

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
    /* verilator lint_off UNUSEDSIGNAL */
    logic [31:0] word_a, word_b;  // the address bits go to addr_a, addr_b
    /* verilator lint_on UNUSEDSIGNAL */
    logic [13:0] addr_a, addr_b;
    logic [32:0] op;              // accumulator, shifter and shifter carry
    logic signed [15:0] accum_a, data_a, ramin_a, read_b;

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
    wire signed [15:0] data_b = word_b[8] ? in_now : op[32:17];
    wire signed [15:0] ramin_b = write_b ? data_b : read_b;
    wire commit = state == READY && go;

    // Step A's program word, then step B's.
    assign image_address = {bank, high, step[5:1], state == V1};

    // Both delay-memory ports read ahead and write on the commit.
    assign delay_address_a = addr_a;
    assign delay_write_a = commit && write_a && !(write_b && addr_a == addr_b);
    assign delay_wdata_a = data_a;
    assign delay_address_b = addr_b;
    assign delay_write_b = commit && write_b;
    assign delay_wdata_b = data_b;

    // The accumulator operation of each clock: the two that the previous
    // step's word left over, then the two of step A's word. The last one
    // needs step A's delay-memory value.
    wire signed [15:0] ramin_a_now = write_a ? data_a : delay_rdata_a;
    logic [7:0] op_ctrl;
    logic op_ext;
    logic [32:0] op_state;
    logic signed [15:0] op_ramin;
    always_comb begin
        case (state)
            V0: {op_ctrl, op_ext, op_state, op_ramin} = {ctrl0, ctrlext[1], accum, shifter, shifter_add, ramin};
            V1: {op_ctrl, op_ext, op_state, op_ramin} = {ctrl1, ctrlext[0], op, ramin};
            V5: {op_ctrl, op_ext, op_state, op_ramin} = {word_a[15:8], word_a[23], op, ramin_a_now};
            default: {op_ctrl, op_ext, op_state, op_ramin} = {word_a[31:24], word_a[22], op, ramin_a};
        endcase
    end
    wire [32:0] op_next = accum_op(op_ctrl, op_ext, shift_sel, op_state, op_ramin);

    always_ff @(posedge clk) begin
        if (reset) begin
            state <= V0;
            accepted <= 1'b0;
            {step, samples, bank, saw0, saw1, high, shift_sel} <= '0;
            {in_sample, accum, shifter, ramin, out0, out1} <= '0;
            shifter_add <= 1'b0;
            {ctrl0, ctrl1, ctrlext} <= '0;
        end else begin
            if (start) accepted <= 1'b1;
            case (state)
                V0: begin
                    op <= op_next;
                    state <= V1;
                end
                V1: begin
                    op <= op_next;
                    state <= V2;
                end
                V2: begin
                    word_a <= image_rdata;
                    addr_a <= samples[13:0] + {image_rdata[21:16], image_rdata[7:0]};
                    accum_a <= op[32:17];
                    data_a <= image_rdata[8] ? in_now : op[32:17];
                    state <= V3;
                end
                V3: begin
                    word_b <= image_rdata;
                    addr_b <= samples[13:0] + {image_rdata[21:16], image_rdata[7:0]};
                    state <= V4;
                end
                V4: state <= V5;
                // Step B, with step A's delay-memory value.
                V5: begin
                    op <= op_next;
                    ramin_a <= ramin_a_now;
                    state <= V6;
                end
                V6: begin
                    op <= op_next;
                    read_b <= write_a && addr_a == addr_b ? data_a : delay_rdata_b;
                    state <= READY;
                end
                READY: if (go) begin
                    accepted <= 1'b0;
                    if (step == 6'd48) out0 <= accum;
                    if ((step | 6'd1) == 6'd57) out1 <= accum_a;
                    {accum, shifter, shifter_add} <= op;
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
                state <= V0;
            end
        end
    end
endmodule
