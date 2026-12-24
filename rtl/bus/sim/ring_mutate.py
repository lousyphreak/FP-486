#!/usr/bin/env python3
"""Break what keeps the ViRGE's command ring coherent and check that ring_tb notices.

Each mutation edits a copy of one source file, builds the testbench with it
and runs a few seeds, until one fails. A mutation that passes them all is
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
ROOT = HERE.parent.parent.parent
GUARD = "rtl/bus/ring_guard.sv"
BRIDGE = "rtl/cpu/cpu486_wishbone.sv"
BUFFER = "rtl/memory/ddr_write_buffer.sv"
SOURCES = ["rtl/board/memory_map_pkg.sv", GUARD, "rtl/bus/dma_line_mux.sv", "rtl/bus/wb_mem_decode.sv",
           "rtl/bus/wb_ram_arbiter.sv", BRIDGE, BUFFER, "rtl/memory/ram_cache.sv", "rtl/memory/ddr_arbiter.sv",
           "rtl/memory/sim/xpm_memory_sdpram.sv", "rtl/bus/sim/ring_tb.sv"]
RUNS = [[str(seed), "40"] for seed in range(1, 7)]

# (name, file, original text, mutated text)
MUTATIONS = [
    ("no snoops", GUARD, "state <= SNOOP;", "state <= DRAIN; drain_req <= 1'b1;"),
    ("last line not snooped", GUARD, "wire last_line = &line[11:4] &&", "wire last_line = line[11:4] == 8'hfe &&"),
    ("only 4 KiB of 64 snooped", GUARD, "(&line[15:12] || !wt_64k)", "1'b1"),
    ("snoops in the wrong 4 KiB", GUARD, "wt_base[15:12] | line[15:12]", "line[15:12]"),
    ("no write-through", GUARD, "wt_valid <= 1'b1;", "wt_valid <= 1'b0;"),
    ("a new size goes unnoticed", GUARD, "wt_base == base && wt_64k == size_64k", "wt_base == base"),
    ("a new base goes unnoticed", GUARD, "wt_base == base && wt_64k == size_64k", "wt_64k == size_64k"),
    ("a ring outside of memory is taken", GUARD, "if (!in_memory)", "if (1'b0)"),
    ("the BIOS alias is taken", GUARD, " && !memory_map_pkg::boot_alias({base, 10'h0})", ""),
    ("the drain is not waited for", GUARD, "default: if (drain_done) begin", "default: begin"),
    ("ring lines filled write-back", BRIDGE, "cpu_wb_wt <= wb_writeback && !write_through;", "cpu_wb_wt <= wb_writeback;"),
    ("64 KiB ring guarded as 4", BRIDGE, "(wt_64k || wb_addr[15:12]", "(1'b0 || wb_addr[15:12]"),
    ("4 KiB ring guarded as 64", BRIDGE, "(wt_64k || wb_addr[15:12]", "(1'b1 || wb_addr[15:12]"),
    ("drained with stores left", BUFFER, "drained <= drain && draining && drain_left == 0 && !reset;",
     "drained <= drain && draining && !reset;"),
    ("the younger store not waited for", BUFFER, "2'(head_valid) + 2'(tail_valid) - 2'(drain_done)",
     "2'(head_valid) - 2'(drain_done && !tail_valid)"),
    ("a store that just finished is waited for", BUFFER, "2'(tail_valid) - 2'(drain_done);", "2'(tail_valid);"),
    ("the drain waits for the age", BUFFER, " || drain_left != 0);", ");"),
]


def run(args, index, mutation):
    name, path, before, after = mutation
    work = args.build / "mutate" / f"m{index:02d}"
    shutil.rmtree(work, ignore_errors=True)
    work.mkdir(parents=True)
    text = (ROOT / path).read_text()
    if text.count(before) != 1:
        return f"{name}: mutation does not apply", False
    mutated = work / Path(path).name
    mutated.write_text(text.replace(before, after))
    sources = [str(mutated) if source == path else str(ROOT / source) for source in SOURCES]
    build = subprocess.run(
        [args.verilator, "--cc", "--exe", "--build", "-j", "4", "--top-module", "ring_tb", "-Wno-fatal", "--Mdir", str(work / "obj"),
         "-CFLAGS", "-O2 -std=c++20", *sources, str(HERE / "ring_tb.cpp")],
        capture_output=True, text=True)
    if build.returncode != 0:
        return f"{name}: build failed\n{build.stderr[-2000:]}", False
    for case in RUNS:
        try:
            result = subprocess.run([str(work / "obj" / "Vring_tb"), *case], capture_output=True, text=True,
                                    timeout=600)
        except subprocess.TimeoutExpired:
            shutil.rmtree(work, ignore_errors=True)
            return f"{name}: caught by seed {case[0]}: timed out", True
        if result.returncode != 0:
            fails = [line for line in result.stdout.splitlines() if line.startswith("FAIL")]
            shutil.rmtree(work, ignore_errors=True)
            return f"{name}: caught by seed {case[0]}: {fails[0] if fails else 'failed'}", True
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
