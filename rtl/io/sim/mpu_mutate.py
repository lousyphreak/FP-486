#!/usr/bin/env python3
"""Break the MPU-401 RTL on purpose and check that mpu_tb notices.

Each mutation edits a copy of mpu401.sv, builds the testbench at 2 MHz
against the DOSBox reference that make mpu-test fetched, and runs the
scenarios, then a few short fuzz runs, until one fails. A mutation that
passes them all is reported as missed.
"""

import argparse
from concurrent.futures import ThreadPoolExecutor
import os
from pathlib import Path
import shutil
import subprocess
import sys

HERE = Path(__file__).resolve().parent
RTL = HERE.parent / "mpu401.sv"
CLOCK_HZ = 2_000_000
RUNS = [["uart"], ["reset"], ["send"], ["song"], ["stop"], ["conductor"], ["clock"], ["counters"], ["tempo"],
        ["backpressure"]] + [["fuzz", str(seed), "10000"] for seed in (1, 2, 3, 4)]

# (name, original text, mutated text)
MUTATIONS = [
    ("version byte", "v == 8'hac ? 8'h15", "v == 8'hac ? 8'h14"),
    ("tempo clamp", "x < 4 ? 8'd4", "x < 5 ? 8'd5"),
    ("timebase step", "8'd48 + 8'd24 *", "8'd48 + 8'd23 *"),
    ("play counter ignores its mask", "q1 = cmask[v[2:0]];", "q1 = 1'b1;"),
    ("empty read returns FFh", "queue[queue_pos] : ACK;", "queue[queue_pos] : 8'hff;"),
    ("IRQ stays up after the last read", "if (queue_used <= 1) irq <= 1'b0;", "if (queue_used == 1) irq <= 1'b0;"),
    ("no new IRQ edge after play", "irq <= !irq;", "irq <= 1'b1;"),
    ("play keeps the queue", "                                queue_used <= '0;\n                                queue_pos <= '0;\n",
     ""),
    ("clear play map leaves IRQ pending clear", "                                req_mask <= '0;\n"
     "                                irq_pending <= 1'b1;\n", "                                req_mask <= '0;\n"),
    ("tick runs while a request waits", "if (!irq_pending) state <= playing ? S_EV_TRACK : S_EV_CTH;",
     "state <= playing ? S_EV_TRACK : S_EV_CTH;"),
    ("tick one clock late", "tick_left <= MW'(MINUTE) - MW'(tick_rate);", "tick_left <= MW'(MINUTE);"),
    ("end of input too early", "eoi_age >= 24'(EOI_CLOCKS)", "eoi_age >= 24'(EOI_CLOCKS / 2)"),
    ("reset wait too short", "reset_left <= RW'(RESET_CLOCKS - 1);", "reset_left <= RW'(RESET_CLOCKS / 2);"),
    ("held command off by one", "cmd_pending <= v + 1'b1;", "cmd_pending <= v + 8'd2;"),
    ("UART reset acknowledged", "q2 = !uart_mode;", "q2 = 1'b1;"),
    ("no device reset", "done = notes_phase == (notes_reset ? 3'd5 : 3'd2);", "done = notes_phase == 3'd2;"),
    ("all notes off controller", "3'd1: midi_byte = 8'h7b;", "3'd1: midi_byte = 8'h7c;"),
    ("lowest request first", "for (int i = 15; i >= 0; --i)", "for (int i = 0; i < 16; ++i)"),
    ("running status slot", "posd = 4'd2;", "posd = 4'd1;"),
    ("only FCh ends a track", "mark_end[channel] <= v == 8'hfc;", "mark_end[channel] <= v >= 8'hfc;"),
    ("conductor data byte slot", "if (cond_vlength == 1) cond_value1 <= v;", "if (cond_vlength == 2) cond_value1 <= v;"),
    ("conductor command acknowledged", "                        block_ack <= 1'b1;\n", ""),
    ("timing byte zero sent at once", "send_now <= v == 0;\n                                counter[channel] <= v;",
     "send_now <= 1'b0;\n                                counter[channel] <= v;"),
    ("clock to host rate", "if (c >= {2'b00, cth_rate}) begin", "if (c > {2'b00, cth_rate}) begin"),
    ("stop does not save the clock count", "cth_savecount <= cth_counter;", "cth_savecount <= 8'd0;"),
    ("send data keeps the channel on F0h", "                                channel <= old_chan;\n"
     "                                done = 1'b1;\n", "                                done = 1'b1;\n"),
    ("song position length", "v == 8'hf2 ? 2'd3", "v == 8'hf2 ? 2'd2"),
    ("UART byte dropped when the buffer is full", "if (!uart_direct && !midi_push) state <= S_WD;",
     "if (1'b0) state <= S_WD;"),
    ("buffer drains on consecutive clocks", "if (midi_count != 0 && midi_ready && !midi_valid) begin",
     "if (midi_count != 0 && midi_ready) begin"),
    ("busy bit ignores a held command", "wire [7:0] status = {queue_used == 0, cmd_pending != 0 ||",
     "wire [7:0] status = {queue_used == 0, 1'b0 ||"),
    ("UART busy bit paces the host to the port", "(uart_mode ? midi_full : midi_count >= 9'(MIDI_DEPTH / 2))",
     "(midi_count == 0 ? uart_mode && !midi_ready : midi_count >= 9'(MIDI_DEPTH / 2))"),
    ("UART busy bit at half full", "(uart_mode ? midi_full : midi_count >= 9'(MIDI_DEPTH / 2))",
     "(midi_count >= 9'(MIDI_DEPTH / 2))"),
]


def run(args, index, mutation):
    name, before, after = mutation
    work = args.build / "mutate" / f"m{index:02d}"
    shutil.rmtree(work, ignore_errors=True)
    work.mkdir(parents=True)
    text = RTL.read_text()
    if text.count(before) != 1:
        return f"{name}: mutation does not apply", False
    (work / "mpu401.sv").write_text(text.replace(before, after))
    ref = (args.build / "reference").resolve()
    build = subprocess.run(
        [args.verilator, "--cc", "--exe", "--build", "-j", "4", "--top-module", "mpu_tb", f"-GCLOCK_HZ={CLOCK_HZ}",
         "--Mdir", str(work / "obj"), "-CFLAGS", f"-O2 -DCLOCK_HZ={CLOCK_HZ} -I{HERE} -I{ref} -I{ref / 'stub'}",
         str(work / "mpu401.sv"), str(HERE / "mpu_tb.sv"), str(HERE / "mpu_tb.cpp")],
        capture_output=True, text=True)
    if build.returncode != 0:
        return f"{name}: build failed\n{build.stderr[-2000:]}", False
    print(f"built {name}", flush=True)
    for case in RUNS:
        try:
            result = subprocess.run([str(work / "obj" / "Vmpu_tb"), *case], capture_output=True, text=True,
                                    timeout=600)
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
