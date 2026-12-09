#!/usr/bin/env python3
"""Break the Sound Blaster DSP and mixer RTL on purpose and check that sb_tb notices.

Each mutation edits a copy of sb_dsp.sv or sb_mixer.sv, builds the testbench
against the DOSBox reference that make sb-test fetched, and runs the
scenarios for each card type, then a few short random runs, until one fails.
A mutation that passes them all is reported as missed.
"""

import argparse
from concurrent.futures import ThreadPoolExecutor
import os
from pathlib import Path
import shutil
import subprocess
import sys

HERE = Path(__file__).resolve().parent
RTL = {"dsp": HERE.parent / "sb_dsp.sv", "mixer": HERE.parent / "sb_mixer.sv"}
CLOCK_HZ = 100_000_000
SCENARIOS = ["detect", "irq", "speaker", "midi", "record", "highspeed", "stereo", "pcm8", "pause", "pcm16", "adpcm"]
RUNS = ([["6", "config"]] + [[card, s] for s in SCENARIOS for card in ("3", "4", "6")] +
        [[card, "fuzz", str(seed), "2000"] for seed in (1, 2, 3) for card in ("3", "4", "6")])

# (name, file, original text, mutated text)
MUTATIONS = [
    ("SB Pro version", "dsp", "4'd4: {version_major, version_minor} = 16'h0302;",
     "4'd4: {version_major, version_minor} = 16'h0301;"),
    ("E0h does not invert", "dsp", "command_reply = ~in0;", "command_reply = in0;"),
    ("copyright without NUL", "dsp", "string_index == 6'd44 ? 8'h00", "string_index == 6'd44 ? 8'h20"),
    ("04h answer of the SB 2.0", "dsp", "card_type == 4'd3 ? 8'h88 : 8'h7b", "card_type == 4'd3 ? 8'h7b : 8'h7b"),
    ("ASP register 83h does not toggle", "dsp", "asp_toggle ? ~asp_value : asp_value", "asp_value"),
    ("F9h answer", "dsp", "8'h0f: command_reply = 8'h07;", "8'h0f: command_reply = 8'h06;"),
    ("reset answer", "dsp", "reset_done ? 8'haa", "reset_done ? 8'hab"),
    ("reset too short", "dsp", "(RESET_CLOCKS - 1);", "(RESET_CLOCKS / 2);"),
    ("empty read does not repeat", "dsp", "                last_read <= fifo[fifo_pos];\n", ""),
    ("E2h key does not rotate", "dsp", "identify_key <= {identify_key[1:0], identify_key[7:2]};",
     "identify_key <= identify_key;"),
    ("time constant off by one", "dsp", "divisor <= 9'd256 - {1'b0, in0};", "divisor <= 9'd255 - {1'b0, in0};"),
    ("41h byte order", "dsp", "rate <= {4'b0, in0, in1};", "rate <= {4'b0, in1, in0};"),
    ("SB Pro stereo at full rate", "dsp", "pro_stereo ? {1'b0, rate[19:1]} : rate", "rate"),
    ("rate limit", "dsp", "MAX_RATE = 20'd45454", "MAX_RATE = 20'd44100"),
    ("SB16 swaps channels", "dsp", "else if (card_type == 4'd4)", "else if (card_type != 4'd3)"),
    ("signed 8-bit as unsigned", "dsp", "{raw[7:0] ^ {!is_signed, 7'b0}, 8'h00}", "{raw[7:0] ^ 8'h80, 8'h00}"),
    ("unsigned 16-bit as signed", "dsp", "raw ^ {!is_signed, 15'b0}", "raw"),
    ("16-bit over 8-bit byte order", "dsp", "aliased ? {unit_byte, low_byte}", "aliased ? {low_byte, unit_byte}"),
    ("2.6-bit ADPCM top scale", "dsp", "row == 4 ? (odd << 2) + odd", "row == 4 ? (odd << 2)"),
    ("ADPCM step never shrinks", "dsp", "wire shrink = magnitude == 0 && row != 0;", "wire shrink = 1'b0;"),
    ("ADPCM reference byte ignored", "dsp", "adpcm_reference <= unit_byte;", "adpcm_reference <= 8'h80;"),
    ("ADPCM clamp", "dsp", "(negative ? 8'h00 : 8'hff)", "(negative ? 8'h01 : 8'hff)"),
    ("single-cycle does not wait for the block", "dsp", "start_queue = running && autoinit && !start_auto;",
     "start_queue = 1'b0;"),
    ("auto-init block one short", "dsp",
     "                        run <= M_NONE;\n                    left <= auto_size;",
     "                        run <= M_NONE;\n                    left <= auto_size - 1'b1;"),
    ("DAh ignored", "dsp", "8'hda: autoinit <= 1'b0;", "8'hda: ;"),
    ("D9h ignored", "dsp", "8'hd9: if (sb16) autoinit <= 1'b0;", "8'hd9: ;"),
    ("45h ignored", "dsp", "if (sb16 && auto_command && format != F_NONE) autoinit <= 1'b1;", ";"),
    ("D0h ignored", "dsp", "8'hd0: run <= M_PAUSE;", "8'hd0: ;"),
    ("D4h ignored", "dsp", "8'hd4: if (run == M_PAUSE)", "8'hd4: if (1'b0)"),
    ("a transfer keeps pending interrupts", "dsp",
     "                irq8_pending <= 1'b0;\n                irq16_pending <= 1'b0;\n                if (start_sets_auto)",
     "                if (start_sets_auto)"),
    ("16-bit blocks raise the 8-bit interrupt", "dsp", "if (format == F_PCM16)\n", "if (1'b0)\n"),
    ("22Fh does not acknowledge", "dsp", "wire ack16 = access && !we && addr == 2'd3 && sel[3];",
     "wire ack16 = access && !we && addr == 2'd3 && sel[1];"),
    ("F2h early", "dsp", "(F2_CLOCKS - 1);", "(F2_CLOCKS / 2);"),
    ("F2h never raises", "dsp", "wire f2_due = f2_count == 1;", "wire f2_due = 1'b0;"),
    ("80h one sample long", "dsp", "silence_left <= old_count;", "silence_left <= old_count + 1'b1;"),
    ("speaker never mutes", "dsp", "assign dac_muted = !speaker_on && !sb16;", "assign dac_muted = 1'b0;"),
    ("D8h always on", "dsp", "command_reply = {8{speaker_on}};", "command_reply = 8'hff;"),
    ("first lone stereo sample kept", "dsp", "                if (first_transfer && held)\n                    held <= 1'b0;\n", ""),
    ("stereo sample not carried over", "dsp", "                    low_held <= 1'b0;\n                    if (first_transfer",
     "                    low_held <= 1'b0;\n                    held <= 1'b0;\n                    if (first_transfer"),
    ("signed input silence", "dsp", "wire [7:0] silence8 = signed_data ? 8'h00 : 8'h80;", "wire [7:0] silence8 = 8'h80;"),
    ("2Ch plays", "dsp", "start_input = op[5];", "start_input = 1'b0;"),
    ("91h block size", "dsp", "start_length = auto_size;", "start_length = auto_size + 1'b1;"),
    ("high-speed reset is a full reset", "dsp", "wire full_reset = reset || (assert_reset && !highspeed);",
     "wire full_reset = reset || assert_reset;"),
    ("37h is not UART mode", "dsp", "8'h34, 8'h35, 8'h36, 8'h37: midi_uart <= 1'b1;", "8'h34, 8'h35, 8'h36: midi_uart <= 1'b1;"),
    ("38h does not send", "dsp", "(exec && op == 8'h38)", "(exec && op == 8'h39)"),
    ("20h answer", "dsp", "command_reply = 8'h7f;", "command_reply = 8'h80;"),
    ("42h takes no arguments", "dsp", "8'h24, 8'h41, 8'h42, 8'h48", "8'h24, 8'h41, 8'h48"),
    ("16-bit over 8-bit counts samples", "dsp", "{new_count, 1'b0} : {1'b0, new_count}", "{1'b0, new_count} : {1'b0, new_count}"),
    ("frame rate off", "dsp", "phase <= phase_next[31:0];", "phase <= phase_next[31:0] + 32'd65536;"),
    ("82h without the SB16 bit", "mixer", "card_type == 4'd6, 2'b00, mpu_irq", "1'b0, 2'b00, mpu_irq"),
    ("82h without the MPU-401", "mixer", "2'b00, mpu_irq, irq16_pending", "2'b00, 1'b0, irq16_pending"),
    ("mixer reset volume", "mixer", "RESET_VOLUME = 5'd24", "RESET_VOLUME = 5'd31"),
    ("line volume not reset", "mixer", "{line_l, line_r, mic} <= '0;", "{mic} <= '0;"),
    ("SB Pro volume nibbles swapped", "mixer", "return {left[4:1], right[4:1]};", "return {right[4:1], left[4:1]};"),
    ("0Eh read without bit 0", "mixer", "{2'b00, filter_off, 1'b1, 2'b00, pcm_stereo, 1'b1}",
     "{2'b00, filter_off, 1'b1, 2'b00, pcm_stereo, 1'b0}"),
    ("81h always selects high DMA", "mixer", "dma16_on_dma8 <= value[7:5] == 0;", "dma16_on_dma8 <= 1'b0;"),
    ("0Ah mic low bits", "mixer", "8'h0a: mic <= {value[2:0], 2'b01};", "8'h0a: mic <= {value[2:0], 2'b00};"),
    ("index not readable", "mixer", "sel[0] ? index : 8'hff", "8'hff"),
    ("filter on every card", "mixer", "assign pcm_filter = card_type == 4'd4 && !filter_off;", "assign pcm_filter = !filter_off;"),
    ("output switches reset", "mixer", "8'h00, 8'h1f, 8'h15", "8'h00, 8'h0f, 8'h15"),
    ("02h reads the left channel", "mixer", "8'h02: read_byte = {4'b0, master_r[4:2], 1'b0};",
     "8'h02: read_byte = {4'b0, master_l[4:2], 1'b0};"),
    ("14h reads 0Ah", "mixer", "8'h00, 8'h14: read_byte = 8'h00;", "8'h00: read_byte = 8'h00;"),
    ("52Ch takes any card type", "mixer", "if (type_valid) card_type <= new_type;", "card_type <= new_type;"),
    ("16-bit channel does not follow", "mixer", "assign dma16_channel = dma16_on_dma8 ? dma8_channel : dma16_high;",
     "assign dma16_channel = dma16_on_dma8 ? 3'd1 : dma16_high;"),
]


def run(args, index, mutation):
    name, which, before, after = mutation
    work = args.build / "mutate" / f"m{index:02d}"
    shutil.rmtree(work, ignore_errors=True)
    work.mkdir(parents=True)
    sources = {}
    for key, path in RTL.items():
        text = path.read_text()
        if key == which:
            if text.count(before) != 1:
                return f"{name}: mutation does not apply", False
            text = text.replace(before, after)
        sources[key] = work / path.name
        sources[key].write_text(text)
    ref = (args.build / "reference").resolve()
    build = subprocess.run(
        [args.verilator, "--cc", "--exe", "--build", "-j", "4", "--top-module", "sb_tb", f"-GCLOCK_HZ={CLOCK_HZ}",
         "--Mdir", str(work / "obj"), "-CFLAGS",
         f"-O2 -std=c++20 -DNDEBUG -DCLOCK_HZ={CLOCK_HZ} -I{HERE} -I{ref} -I{ref / 'stub'}",
         str(HERE.parents[1] / "audio" / "mixer_pkg.sv"), str(sources["mixer"]), str(sources["dsp"]),
         str(HERE / "sb_tb.sv"), str(HERE / "sb_tb.cpp")],
        capture_output=True, text=True)
    if build.returncode != 0:
        return f"{name}: build failed\n{build.stderr[-2000:]}", False
    for case in RUNS:
        try:
            result = subprocess.run([str(work / "obj" / "Vsb_tb"), *case], capture_output=True, text=True,
                                    timeout=900)
        except subprocess.TimeoutExpired:
            shutil.rmtree(work, ignore_errors=True)
            return f"{name}: caught by {' '.join(case)}: timed out", True
        if result.returncode != 0:
            fails = [line for line in result.stdout.splitlines() if line.startswith("FAIL")]
            shutil.rmtree(work, ignore_errors=True)
            return f"{name}: caught by {' '.join(case)}: {fails[0] if fails else 'failed'}", True
    shutil.rmtree(work, ignore_errors=True)
    return f"{name}: MISSED", False


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--build", type=Path, required=True)
    parser.add_argument("--verilator", default="verilator")
    parser.add_argument("--only", help="run the mutations whose name contains this text")
    args = parser.parse_args()
    chosen = [(i, m) for i, m in enumerate(MUTATIONS) if not args.only or args.only in m[0]]
    with ThreadPoolExecutor(max_workers=max(1, (os.cpu_count() or 4) // 4)) as pool:
        results = list(pool.map(lambda im: run(args, *im), chosen))
    missed = 0
    for line, ok in results:
        print(line)
        missed += not ok
    print(f"{'FAILED' if missed else 'PASSED'}: {len(results) - missed} of {len(results)} mutations caught")
    return 1 if missed else 0


if __name__ == "__main__":
    sys.exit(main())
