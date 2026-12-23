// SPDX-License-Identifier: GPL-2.0-or-later AND BSD-3-Clause
// Derived from the MCS-96 core of MAME, Copyright (C) Olivier Galibert,
// BSD-3-Clause (COPYING.BSD-3-Clause).
//
// Intel 8098 (MCS-96) of the second-generation MT-32, CM-32L and LAPC-I,
// following the MAME i8x9x core that Nuked-MT32 runs, so that it is cycle
// equivalent to that reference.
//
// Time is counted in periods of the 12 MHz oscillator. The reference
// advances the CPU after every LA32 partial, eight LA32 clocks, to
// (la32_cycles * 375) >> 8 periods; this module computes the same targets.
// Pulse step for one clock after the LA32 has finished a partial, and do not
// start the next partial before busy has fallen. busy rises in the clock
// after step and falls after the last instruction has ended. Afterwards the
// CPU spends 3 clocks, and 1 for every pending HSO entry, with busy low
// preparing the next step, or a few more when an entry is due. A step that
// arrives in that time or while busy is high is held, with busy high. With a
// zero-wait bus a step takes about 14 fabric clocks on average and at most 72
// in the MT-32 and CM-32L tests, the longest being divisions; a partial lasts
// 97.7 clocks at 100 MHz.
//
// extint and la32_sh3 may change only while busy is low, except that extint
// falls in response to the CPU's write to an LA32 register. A rising extint
// sets the EXTINT request unless IOC1 bit 1 routes it elsewhere. rx_valid
// delivers one received MIDI byte, as the reference's serial_w(), while busy
// is low; the board paces bytes 3840 periods apart by cycles, like
// mt32_t::push_midi(). knob is the A/D channel 7 input, limited to 1020 as
// mt32_t::get_knob() does. pwm is the PWM_CONTROL register, which the board
// reads for the master volume. tx_valid pulses with a byte written to SBUF
// when its 9600-period transmission ends.
//
// cycles is the reference's total_cycles(). During a bus transfer it is the
// time of the instruction that makes the transfer, which the board needs for
// the LCD busy flag; while busy is low it is the value the reference reports
// between clock() calls. The bus carries every access outside the internal
// registers, opcode fetches included, one byte per transfer in the
// reference's order. bus_valid, bus_write, bus_addr and bus_wdata come from
// registers and hold until bus_ready, which may be asserted in the same
// clock; read data is taken with bus_ready. The operand bytes of an
// instruction follow its opcode as one burst: after each bus_ready the next
// address is presented in the following clock with bus_valid still high, so
// a zero-wait bus delivers a byte per clock. Wait states change no result.
module mt32_mcs96 #(
    parameter int TIME_BITS = 48
) (
    input  wire        clk, reset,
    input  wire        step,
    output wire        busy,
    output wire [TIME_BITS-1:0] cycles,
    output wire        bus_valid, bus_write,
    output wire [15:0] bus_addr,
    output wire [7:0]  bus_wdata,
    input  wire        bus_ready,
    input  wire [7:0]  bus_rdata,
    input  wire        extint, la32_sh3,
    input  wire [9:0]  knob,
    input  wire        rx_valid,
    input  wire [7:0]  rx_data,
    output wire        tx_valid,
    output wire [7:0]  tx_data,
    output wire [7:0]  pwm,
    // Trace for co-simulation: one pulse per instruction with its address
    // and the PSW before it, and one per interrupt entry.
    output wire        trace_insn,
    output wire [15:0] trace_pc, trace_psw,
    output wire        trace_irq,
    output wire [2:0]  trace_irq_level,
    // The program ran into an opcode that the reference does not execute.
    output wire        halted
);
    wire core_ready, exec_start, exec_done;
    wire [5:0] exec_states;
    wire sfr_req, sfr_write, sfr_ack, irq_ack;
    wire [4:0] sfr_addr;
    wire [7:0] sfr_wdata, sfr_rdata, pending;
    wire [2:0] irq_level;

    assign trace_irq_level = irq_level;

    mt32_mcs96_cpu cpu (
        .clk, .reset, .ready(core_ready),
        .exec_start, .exec_done, .exec_states,
        .bus_valid, .bus_write, .bus_addr, .bus_wdata, .bus_ready, .bus_rdata,
        .sfr_req, .sfr_write, .sfr_addr, .sfr_wdata, .sfr_ack, .sfr_rdata,
        .pending, .irq_ack, .irq_level,
        .trace_insn, .trace_pc, .trace_psw, .trace_irq, .halted
    );

    mt32_mcs96_io #(.TIME_BITS(TIME_BITS)) io (
        .clk, .reset, .core_ready,
        .step, .busy, .cycles,
        .exec_start, .exec_done, .exec_states,
        .sfr_req, .sfr_write, .sfr_addr, .sfr_wdata, .sfr_ack, .sfr_rdata,
        .pending, .irq_ack, .irq_level,
        .extint, .la32_sh3, .knob, .rx_valid, .rx_data, .tx_valid, .tx_data, .pwm
    );
endmodule
