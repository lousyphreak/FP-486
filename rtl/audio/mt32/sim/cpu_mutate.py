#!/usr/bin/env python3
"""Mutation checks for the 8098 co-simulation.

Each mutation breaks one instruction, timing rule or peripheral in a copy of
the RTL. The co-simulation built from it must fail against the reference.
"""

import argparse
from concurrent.futures import ThreadPoolExecutor
import os
from pathlib import Path
import shutil
import subprocess
import sys

sys.path.insert(0, str(Path(__file__).resolve().parent))
import cpu_test  # noqa: E402

HERE = Path(__file__).resolve().parent
RTL = ["mcs96.sv", "mcs96_cpu.sv", "mcs96_io.sv"]
BOARD = ["mt32.cpp", "la32.cpp", "rv2.cpp", "lcd.cpp"]

# name: (file, original text, replacement)
MUTATIONS = {
    "add-carry": ("mcs96_cpu.sv", "p[F_C] = sub ? !out : out;", "p[F_C] = sub ? !out : top_r;"),
    "sub-overflow": ("mcs96_cpu.sv", "ovf = sub ? (top_v1 ^ top_v2) & (top_v1 ^ top_r)",
                     "ovf = sub ? (top_v1 ^ top_v2) & (top_v2 ^ top_r)"),
    "branch-timing": ("mcs96_cpu.sv", "states <= taken ? 6'd8 : 6'd4;", "states <= taken ? 6'd9 : 6'd4;"),
    "indexed-sign": ("mcs96_cpu.sv", "offset = opi[0] ? {ob[1], ob[0]} : sext8(ob[0]);",
                     "offset = opi[0] ? {ob[1], ob[0]} : {8'h00, ob[0]};"),
    "irq-priority": ("mcs96_cpu.sv", "for (int l = 0; l < 8; ++l) if (irq_pending[l])",
                     "for (int l = 7; l >= 0; --l) if (irq_pending[l])"),
    # The reference discards the part of an instruction that overruns its chunk.
    "chunk-overrun": ("mcs96_io.sv", "total <= chunk_end;\n                            if (chunk_end_bin < target)",
                      "total <= qadd(now, spent);\n                            if (chunk_end_bin < target)"),
    "hso-compare": ("mcs96_io.sv", "(hso_cmd[i][6] ? timer2_at : timer1_at);",
                    "(hso_cmd[i][6] ? timer2_at : timer1_at + 16'd1);"),
    "timer-overflow": ("mcs96_io.sv", "if (timer1 == 0 && !f.ios1[5])", "if (timer1 == 1 && !f.ios1[5])"),
    "ad-result": ("mcs96_io.sv", "{sfr_wdata[2:0] == 3'd7 ? knob_value : 10'd0",
                  "{sfr_wdata[2:0] == 3'd7 ? knob_value - 10'd4 : 10'd0"),
    "extint-level": ("mcs96_io.sv", "if (extint && !extint_q && !ioc1[0])", "if (extint && !ioc1[0])"),
}
CASES = [("mt32", "note"), ("cm32l", "polyphony")]


def build(args, name, file, old, new):
    work = args.build / name
    rtl = work / "rtl"
    rtl.mkdir(parents=True, exist_ok=True)
    for f in RTL:
        shutil.copy(HERE.parent / f, rtl / f)
    text = (rtl / file).read_text()
    if text.count(old) != 1:
        raise RuntimeError(f"{name}: the original text occurs {text.count(old)} times in {file}")
    (rtl / file).write_text(text.replace(old, new))
    src = args.cosim_src.resolve()
    subprocess.run([args.verilator, "--cc", "--exe", "--build", "-j", str(args.jobs), "-O3",
                    "--x-assign", "fast", "--x-initial", "fast", "--top-module", "mt32_mcs96",
                    "--Mdir", str(work / "obj"), *[str(rtl / f) for f in RTL],
                    "-CFLAGS", f"-std=c++17 -O2 -DCPU_COSIM -I{src}",
                    str(HERE / "cpu_run.cpp"), str(HERE / "cpu_shim.cpp"), *[str(src / f) for f in BOARD]],
                   check=True, stdout=subprocess.DEVNULL)
    return work / "obj" / "Vmt32_mcs96"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--verilator", default="verilator")
    parser.add_argument("--cosim-src", type=Path, required=True)
    parser.add_argument("--tracer", type=Path, required=True)
    parser.add_argument("--reference", type=Path, required=True)
    parser.add_argument("--build", type=Path, required=True)
    parser.add_argument("--rom", nargs=4, action="append", metavar=("MODEL", "CONTROL", "PCM", "REVERB"),
                        required=True)
    parser.add_argument("--jobs", type=int, default=os.cpu_count())
    parser.add_argument("--mutation", action="append")
    args = parser.parse_args()
    args.build.mkdir(parents=True, exist_ok=True)
    roms = {model: rest for model, *rest in args.rom}

    survived = 0
    for name in args.mutation or MUTATIONS:
        binary = build(args, name, *MUTATIONS[name])
        case_args = argparse.Namespace(**vars(args), cosim=binary)
        case_args.build = args.build / name
        with ThreadPoolExecutor(max_workers=len(CASES)) as pool:
            results = list(pool.map(lambda c: cpu_test.run_case(case_args, c[0], roms[c[0]], c[1], False),
                                    CASES))
        caught = []
        for (model, case), (tag, ok, log) in zip(CASES, results):
            same_pcm = ok and (case_args.build / f"{tag}.pcm").read_bytes() == \
                (case_args.build / f"{model}-{case}.golden.pcm").read_bytes()
            if not ok:
                first = next((l.strip() for l in log.splitlines() if l.strip().startswith("rtl")), "failed")
                caught.append(f"{tag}: {first}")
            elif not same_pcm:
                caught.append(f"{tag}: PCM differs")
        if caught:
            print(f"{name:22s} caught: {caught[0]}")
        else:
            survived += 1
            print(f"{name:22s} SURVIVED")
    tried = len(args.mutation or MUTATIONS)
    print(f"{'FAILED' if survived else 'PASSED'}: {tried - survived} of {tried} mutations caught")
    return 1 if survived else 0


if __name__ == "__main__":
    sys.exit(main())
