// Replay wrapper: la32_sound with its memories plus read-only views of internal state that the
// reference trace also records.
module la32_tb (
    input  wire        clk, reset, pcm_1mib, gen1,
    input  wire        step_valid,
    output wire        step_ready,
    output wire [4:0]  partial,
    input  wire        bus_valid, bus_write,
    input  wire [15:0] bus_address,
    input  wire [7:0]  bus_wdata,
    output wire        bus_ready,
    output wire [7:0]  bus_rdata,
    output wire        irq, sh3,
    input  wire [7:0]  pwm,
    output wire        pcm_valid,
    output wire [19:0] pcm_address,
    input  wire        pcm_ready,
    input  wire [15:0] pcm_data,
    input  wire        rom_load,
    input  wire [14:0] rom_load_address,
    input  wire [7:0]  rom_load_data,
    output wire        sample_valid,
    output wire [15:0] sample_left, sample_right,
    output wire [7:0]  dbg_irq_status,
    output wire [15:0] dbg_dry0, dbg_dry1, dbg_dry2, dbg_dry3,
    output wire [15:0] dbg_rv_input, dbg_rv_out0, dbg_rv_out1,
    output wire [25:0] dbg_env0, dbg_env1, dbg_phase,
    output wire [17:0] dbg_oo, dbg_prev,
    output wire [7:0]  dbg_w46,
    output wire [14:0] dbg_w186, dbg_w187, dbg_w188,
    output wire        dbg_wave
);
    wire [14:2] image_address;
    wire [31:0] image_rdata;
    wire [13:0] delay_address_a, delay_address_b;
    wire delay_write_a, delay_write_b;
    wire [15:0] delay_wdata_a, delay_wdata_b, delay_rdata_a, delay_rdata_b;
    synth_image_ram image_ram (
        .clk, .load(rom_load), .load_address(rom_load_address), .load_data(rom_load_data),
        .address(image_address), .rdata(image_rdata)
    );
    synth_delay_ram delay_ram (
        .clk, .address_a(reset ? rom_load_address[13:0] : delay_address_a), .address_b(delay_address_b),
        .write_a(reset || delay_write_a),
        .write_b(delay_write_b), .wdata_a(reset ? 16'h0000 : delay_wdata_a), .wdata_b(delay_wdata_b),
        .rdata_a(delay_rdata_a), .rdata_b(delay_rdata_b)
    );
    la32_sound dut (
        .clk, .reset, .pcm_1mib, .gen1, .step_valid, .step_ready, .partial,
        .bus_valid, .bus_write, .bus_address, .bus_wdata, .bus_ready, .bus_rdata,
        .irq, .sh3, .pwm, .pcm_valid, .pcm_address, .pcm_ready, .pcm_data,
        .image_address, .image_rdata, .delay_address_a, .delay_address_b,
        .delay_write_a, .delay_write_b, .delay_wdata_a, .delay_wdata_b, .delay_rdata_a, .delay_rdata_b,
        .sample_valid, .sample_left, .sample_right
    );
    assign dbg_irq_status = dut.core.irq_status;
    assign dbg_dry0 = dut.core.dry[0];
    assign dbg_dry1 = dut.core.dry[1];
    assign dbg_dry2 = dut.core.dry[2];
    assign dbg_dry3 = dut.core.dry[3];
    assign dbg_rv_input = dut.reverb.in_sample;
    assign dbg_rv_out0 = dut.reverb.out0;
    assign dbg_rv_out1 = dut.reverb.out1;
    // The state memories after the last committed partial.
    wire [4:0] last = dut.core.partial - 5'd1;
    assign dbg_env0 = dut.core.env0[last];
    assign dbg_env1 = dut.core.env1[last];
    assign dbg_phase = dut.core.phase_ram[last];
    assign dbg_oo = dut.core.oo;
    assign dbg_prev = dut.core.prev;
    assign dbg_w46 = dut.core.w46;
    assign dbg_w186 = dut.core.w186;
    assign dbg_w187 = dut.core.w187;
    assign dbg_w188 = dut.core.w188;
    // PCM partial (valid until the next partial's operands load).
    assign dbg_wave = dut.core.ctrl[7];
endmodule
