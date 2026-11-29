// Second-generation MT-32 reverb chip, after Nuked-MT32's model of
// InfoSecDJ's die decap. It runs a 64-step program per 32 kHz sample from a
// 32 KiB ROM over a 16K x 16 delay RAM. The LA32 drives two steps per
// partial: each start pulse runs the next two steps in eight fabric clocks.
// Control writes are applied only while idle, between two partials.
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
    // Replaces the input sample before the two steps of this start. The
    // value is the LA32 output word, which the chip halves.
    input  wire        input_load,
    input  wire signed [15:0] input_value,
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
    typedef enum logic [2:0] {CLEAR, IDLE, R0, R1, R2, R3} state_t;
    state_t state;
    assign busy = state != IDLE;

    logic [31:0] rom [8192];
    logic [15:0] ram [16384];
    initial if (ROM_INIT != "") $readmemh(ROM_INIT, rom);

    logic [13:0] clear_address;
    logic second;
    logic [5:0] step;
    logic [15:0] samples;
    logic [1:0] bank;
    /* verilator lint_off UNUSEDSIGNAL */
    logic [4:0] saw0, saw1;            // bit 0 is always 0, as in the reference
    /* verilator lint_on UNUSEDSIGNAL */
    logic [4:0] high;          // hiaddrsaw bits 12:8
    logic [1:0] shift_sel;
    logic signed [15:0] in_sample, accum, shifter, ramin;
    logic shifter_add;
    logic [7:0] ctrl0, ctrl1;
    logic [1:0] ctrlext;
    logic [31:0] rom_q;
    logic [15:0] ram_q;
    logic [13:0] ram_address;
    logic ram_write, ram_input;

    // One accumulator operation (accum_op in the reference).
    /* verilator lint_off UNUSEDSIGNAL */
    function automatic logic [32:0] accum_op(input logic [7:0] ctrl, input logic ext,
                                             input logic [1:0] sel, input logic signed [15:0] acc,
                                             input logic signed [15:0] sh, input logic sh_add,
                                             input logic signed [15:0] rin);
        logic signed [17:0] sum;
        logic signed [15:0] acc_n, sh_n;
        logic add_n;
        logic [3:0] mask;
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

    wire [32:0] op0 = accum_op(ctrl0, ctrlext[1], shift_sel, accum, shifter, shifter_add, ramin);
    wire [32:0] op1 = accum_op(ctrl1, ctrlext[0], shift_sel, accum, shifter, shifter_add, ramin);
    wire [3:0] saw1v = saw0[4] ? 4'hf : saw1[4:1];
    wire [7:0] b0 = rom_q[7:0], b1 = rom_q[15:8], b2 = rom_q[23:16], b3 = rom_q[31:24];

    always_ff @(posedge clk) begin
        for (int lane = 0; lane < 4; lane++)
            if (rom_load && rom_load_address[1:0] == 2'(lane))
                rom[rom_load_address[14:2]][8 * lane +: 8] <= rom_load_data;
        rom_q <= rom[{bank, high, step}];
    end

    wire ram_we = state == CLEAR || (state == R2 && ram_write);
    wire [13:0] ram_addr = state == CLEAR ? clear_address : ram_address;
    wire signed [15:0] ram_data = state == CLEAR ? 16'sd0 : ram_input ? in_sample : accum;
    always_ff @(posedge clk) begin
        if (ram_we) ram[ram_addr] <= ram_data;
        ram_q <= ram[ram_addr];
    end

    always_ff @(posedge clk) begin
        if (reset) begin
            state <= CLEAR;
            clear_address <= '0;
            {step, samples, bank, saw0, saw1, high, shift_sel} <= '0;
            {in_sample, accum, shifter, ramin, out0, out1} <= '0;
            shifter_add <= 1'b0;
            {ctrl0, ctrl1, ctrlext} <= '0;
        end else begin
            case (state)
                CLEAR: begin
                    clear_address <= clear_address + 1'b1;
                    if (&clear_address) state <= IDLE;
                end
                IDLE: begin
                    if (ctrl_write) begin
                        case (ctrl_select)
                            2'd0: bank <= ctrl_data[2:1];
                            2'd1: saw1 <= {ctrl_data[3:0], 1'b0};
                            2'd2: saw0 <= {ctrl_data[3:0], 1'b0};
                            default: ;
                        endcase
                    end else if (start) begin
                        if (input_load) in_sample <= input_value >>> 1;
                        second <= 1'b0;
                        state <= R0;
                    end
                end
                // Output latches and the first accumulator operation; the ROM
                // reads this step's word.
                R0: begin
                    if (step == 6'd48) out0 <= accum;
                    if (step == 6'd57) out1 <= accum;
                    {accum, shifter, shifter_add} <= op0;
                    state <= R1;
                end
                R1: begin
                    {accum, shifter, shifter_add} <= op1;
                    ram_address <= samples[13:0] + {b2[5:0], b0};
                    ram_write <= !b1[1];
                    ram_input <= b1[0];
                    state <= R2;
                end
                R2: begin
                    if (ram_write) ramin <= ram_data;
                    state <= R3;
                end
                R3: begin
                    if (!ram_write) ramin <= ram_q;
                    ctrl0 <= b1;
                    ctrl1 <= b3;
                    ctrlext <= b2[7:6];
                    step <= step + 1'b1;
                    if (&step) begin
                        samples <= samples + 1'b1;
                        high <= {saw0[3:1], saw1v[3:2]};
                        shift_sel <= saw1v[1:0];
                    end
                    second <= 1'b1;
                    state <= second ? IDLE : R0;
                end
                default: state <= IDLE;
            endcase
        end
    end
endmodule
