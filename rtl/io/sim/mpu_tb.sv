// The MPU-401 alone, for mpu_tb.cpp, with the internal signals the testbench
// compares against the DOSBox reference.
module mpu_tb #(parameter int CLOCK_HZ = 2_000_000) (
    input  wire        clk, reset, cyc, stb, we, midi_ready,
    input  wire [1:0]  sel,
    input  wire [15:0] wdata,
    output wire        ack, irq, midi_valid,
    output wire [31:0] rdata,
    output wire [7:0]  midi_data,
    // An operation starts: host access, tick, delayed end of input or the end
    // of the reset wait.
    output wire        op_begin,
    output wire [1:0]  op_kind,
    output wire        tick_pending,
    // A MIDI byte enters the buffer or goes straight to the port.
    output wire        emit,
    // A reset drops the bytes still waiting in the buffer.
    output wire        flush,
    output wire [7:0]  emit_byte, status,
    output wire [8:0]  midi_count,
    // State that mirrors DOSBox's.
    output wire [7:0]  tempo, timebase, amask, tmask, cmask, cmd_pending, command_byte, cth_counter,
    output wire [15:0] req_mask,
    output wire [5:0]  queue_used,
    output wire [1:0]  data_onoff,
    output wire [2:0]  channel,
    output wire [11:0] flags
);
    mpu401 #(.CLOCK_HZ(CLOCK_HZ)) dut (
        .clk, .reset, .cyc, .stb, .we, .sel, .wdata, .ack, .rdata, .irq, .midi_valid, .midi_data, .midi_ready
    );
    assign op_begin = dut.op_begin;
    assign op_kind = dut.op_kind;
    assign tick_pending = dut.tick_pending;
    assign emit = dut.midi_push || dut.uart_direct;
    assign flush = dut.midi_flush;
    assign emit_byte = dut.midi_push ? dut.midi_byte : dut.wd_val;
    assign status = dut.status;
    assign midi_count = dut.midi_count;
    assign tempo = dut.tempo;
    assign timebase = dut.timebase;
    assign amask = dut.amask;
    assign tmask = dut.tmask;
    assign cmask = dut.cmask;
    assign cmd_pending = dut.cmd_pending;
    assign command_byte = dut.command_byte;
    assign cth_counter = dut.cth_counter;
    assign req_mask = dut.req_mask;
    assign queue_used = dut.queue_used;
    assign data_onoff = dut.data_onoff;
    assign channel = dut.channel;
    assign flags = {dut.uart_mode, dut.reset_wait, dut.block_ack, dut.playing, dut.conductor, dut.cond_req,
                    dut.cond_set, dut.wsd, dut.wsm, dut.irq_pending, dut.send_now, dut.clock_to_host};
endmodule
