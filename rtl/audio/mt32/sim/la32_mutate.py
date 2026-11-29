#!/usr/bin/env python3
"""Break the sound chip RTL on purpose and check that the replays notice.

Each mutation edits one copy of the RTL, builds the la32_sound replay (and
for the reverb chip the reverb replay) and runs it on recorded traces (from
make la32-record) until one fails. A mutation that passes every trace is
reported as missed.
"""

import argparse
from concurrent.futures import ThreadPoolExecutor
import os
from pathlib import Path
import shutil
import subprocess
import sys

HERE = Path(__file__).resolve().parent
RTL_DIR = HERE.parent
RTL = ["la32_tables.sv", "la32.sv", "mt32_reverb.sv", "mt32_mix.sv", "la32_sound.sv"]

# (name, file, original text, mutated text)
MUTATIONS = [
    ("pan table bit 0", "la32.sv",
     "ctrl[2], ctrl[1], ctrl[0], ctrl[2]};", "ctrl[2], ctrl[1], ctrl[0], ctrl[1]};"),
    ("TVF interrupt status", "la32.sv",
     "{int_state, irq_status} <= {1'b1, 3'b101, i};", "{int_state, irq_status} <= {1'b1, 3'b100, i};"),
    ("envelope target compare", "la32.sv",
     "cmp = sum[25:18] >= r[15:8];", "cmp = sum[25:18] > r[15:8];"),
    ("log-sine mirror of l3", "la32.sv",
     "ls_addr = l3[10] ? ~l3[9:1] : l3[9:1];", "ls_addr = l3[10] ? l3[9:1] : ~l3[9:1];"),
    ("ring modulation shift", "la32.sv",
     "18'(mr6 >>> 13)", "18'(mr6 >>> 12)"),
    ("slope sign extension", "la32.sv",
     "slope_sum[14] ? 8'h00 : 8'hff", "slope_sum[14] ? 8'hff : 8'h00"),
    ("PCM sample bit order", "la32.sv",
     "reg_1c1[6] ? {s1x[14], s1x[6:0], s1x[13:8]}", "reg_1c1[6] ? {s1x[13], s1x[6:0], s1x[13:8]}"),
    ("w46 tap", "la32.sv",
     "2'd2: bit_in = w[3];", "2'd2: bit_in = w[2];"),
    ("exponent read one clock early", "la32.sv",
     "Y20: state <= Y21;", "Y20: state <= MIX;"),
    ("PCM range ignored", "la32.sv",
     "pcm_valid <= pcm_1mib || !wa2[19];", "pcm_valid <= 1'b1;"),
    ("CPU writes while busy", "la32_sound.sv",
     "assign bus_ready = idle;", "assign bus_ready = 1'b1;"),
    ("reverb saturation", "mt32_reverb.sv",
     "if (sum > 18'sd32767) acc_n = 16'sd32767;", "if (sum > 18'sd32766) acc_n = 16'sd32766;"),
    ("reverb output step", "mt32_reverb.sv",
     "if (step == 6'd57) out1 <= accum;", "if (step == 6'd56) out1 <= accum;"),
    ("reverb ROM bank", "mt32_reverb.sv",
     "2'd0: bank <= ctrl_data[2:1];", "2'd0: bank <= ctrl_data[1:0];"),
    ("mix reverb gain", "mt32_mix.sv",
     "rv17 <= 21'(rv) * 21'sd17;", "rv17 <= 21'(rv) * 21'sd16;"),
    ("mix volume divisor", "mt32_mix.sv",
     "divisor <= 8'd255;", "divisor <= 8'd254;"),
]


def run(args, index, mutation):
    name, file, before, after = mutation
    work = args.build / "mutate" / f"m{index:02d}"
    shutil.rmtree(work, ignore_errors=True)
    work.mkdir(parents=True)
    for f in RTL:
        shutil.copy(RTL_DIR / f, work / f)
    text = (work / file).read_text()
    if text.count(before) != 1:
        return f"{name}: mutation does not apply", False
    (work / file).write_text(text.replace(before, after))
    build = subprocess.run(
        [args.verilator, "--cc", "--exe", "--build", "-j", "4", "-O3", "--top-module", "la32_tb", "--Mdir",
         str(work / "obj"), "-CFLAGS", "-O2 -std=c++17", *[str(work / f) for f in RTL], str(HERE / "la32_tb.sv"),
         str(HERE / "la32_replay.cpp")], capture_output=True, text=True)
    if build.returncode != 0:
        return f"{name}: build failed\n{build.stderr[-2000:]}", False
    runs = [(model, case, [str(work / "obj" / "Vla32_tb"), pcm, reverb]) for model, pcm, reverb, case in args.traces]
    if file == "mt32_reverb.sv":
        build = subprocess.run(
            [args.verilator, "--cc", "--exe", "--build", "-j", "4", "-O3", "--top-module", "mt32_reverb", "--Mdir",
             str(work / "rv"), "-CFLAGS", "-O2 -std=c++17", str(work / file), str(HERE / "reverb_replay.cpp")],
            capture_output=True, text=True)
        if build.returncode != 0:
            return f"{name}: build failed\n{build.stderr[-2000:]}", False
        runs += [(model, "fuzz-reverb", [str(work / "rv" / "Vmt32_reverb"), reverb])
                 for model, pcm, reverb, case in args.traces if case == "polyphony"]
    for model, case, (binary, *roms) in runs:
        trace = args.build / "traces" / f"{model}-{case}.trace"
        result = subprocess.run([binary, str(trace), *roms], capture_output=True, text=True)
        if result.returncode != 0:
            detail = (result.stdout + result.stderr).strip().splitlines()
            shutil.rmtree(work, ignore_errors=True)
            return f"{name}: caught by {model} {case}: {detail[-1] if detail else 'failed'}", True
    return f"{name}: MISSED", False


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--build", type=Path, required=True)
    parser.add_argument("--verilator", default="verilator")
    parser.add_argument("--rom", nargs=4, action="append", metavar=("MODEL", "CONTROL", "PCM", "REVERB"),
                        required=True)
    args = parser.parse_args()
    roms = {model: (pcm, reverb) for model, _, pcm, reverb in args.rom}
    order = [("mt32", "polyphony"), ("cm32l", "polyphony"), ("cm32l", "reverb"), ("mt32", "fuzz-polyphony"),
             ("cm32l", "fuzz-drums"), ("cm32l", "effects")]
    args.traces = [(m, *roms[m], c) for m, c in order if m in roms]
    with ThreadPoolExecutor(max_workers=max(1, (os.cpu_count() or 4) // 4)) as pool:
        results = list(pool.map(lambda im: run(args, *im), enumerate(MUTATIONS)))
    missed = 0
    for line, ok in results:
        print(line)
        missed += not ok
    print(f"{'FAILED' if missed else 'PASSED'}: {len(results) - missed} of {len(results)} mutations caught")
    return 1 if missed else 0


if __name__ == "__main__":
    sys.exit(main())
