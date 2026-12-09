#!/usr/bin/env python3
"""Break the ISA DMA RTL on purpose and check that dma_tb notices.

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
SOURCES = ["rtl/board/memory_map_pkg.sv", "rtl/bus/wb_io_decode.sv", "rtl/bus/wb_ram_arbiter.sv", "rtl/io/isa_dma.sv",
           "rtl/memory/ddr_write_buffer.sv", "rtl/memory/ram_cache.sv", "rtl/io/sim/dma_tb.sv"]
RUNS = [["1", "60", "4000"], ["2", "60", "4000"], ["3", "150", "10000"]]
DMA = "rtl/io/isa_dma.sv"
ARBITER = "rtl/bus/wb_ram_arbiter.sv"
DECODE = "rtl/bus/wb_io_decode.sv"

# (name, file, original text, mutated text)
MUTATIONS = [
    ("status read keeps TC", DMA, "            else if (reg_index[2:0] == 3'd0)\n                tc <= '0;\n", ""),
    ("register read keeps the flip-flop", DMA,
     "        if (reg_read) begin\n            if (!reg_index[3])\n                high_byte <= !high_byte;",
     "        if (reg_read) begin\n            if (1'b0)\n                high_byte <= !high_byte;"),
    ("auto-init keeps the address", DMA, "count == 0 && channel_mode[2] ? base_addr[channel]",
     "1'b0 ? base_addr[channel]"),
    ("auto-init keeps the count", DMA, "count == 0 && channel_mode[2] ? base_count[channel]",
     "1'b0 ? base_count[channel]"),
    ("decrement ignored", DMA, "channel_mode[3] ? address - 1'b1", "1'b0 ? address - 1'b1"),
    ("terminal count leaves the mask", DMA,
     "                if (!channel_mode[2])\n                    masked[channel] <= 1'b1;\n", ""),
    ("word channel page bit 0 used", DMA, "{page[channel][7:1], address[15:3]}", "{page[channel][6:0], address[15:3]}"),
    ("byte channel merges the high byte", DMA, "write_data[8 * (WORD ? i % 2 : 0) +: 8]",
     "write_data[8 * (i % 2) +: 8]"),
    ("register write keeps a fetched line", DMA,
     "            if (affected[owner]) begin\n                valid <= 1'b0;", "            if (affected[owner]) begin\n"),
    ("other channel uses a fetched line", DMA, "wire same_line = mem_addr == target && owner == channel;",
     "wire same_line = mem_addr == target;"),
    ("terminal count does not write back", DMA, "                if (done_tc) flush_request <= 1'b1;\n", ""),
    ("idle line never written back", DMA, "        else if (unflushed)\n            flush_request <= 1'b1;\n", ""),
    ("polling does not write back", DMA, "wire publish = reg_read &&", "wire publish = 1'b0 &&"),
    ("no hold-off after DACK", DMA, "if (i >= FIRST) holdoff[i] <= 3'd4;", "if (i >= FIRST) holdoff[i] <= 3'd0;"),
    ("two DACKs in one clock", DMA, ".slot(slot == c)", ".slot(1'b1)"),
    ("software request outside block mode", DMA, "(block && software_request[i])", "(software_request[i])"),
    ("mask ignored", DMA, "((!masked[i] && ((dreq[i]", "((1'b1 && ((dreq[i]"),
    ("master clear leaves the masks", DMA,
     "                    3'd5: begin  // Master clear.\n                        masked <= '1;\n",
     "                    3'd5: begin  // Master clear.\n"),
    ("count write leaves the base", DMA,
     "                    base_count[reg_index[2:1]][8 * high_byte +: 8] <= reg_wdata;\n", ""),
    ("page registers 81h and 83h swapped", DMA, "port[1:0] == 2'd3 ? 2'd1 : port[1:0] == 2'd1 ? 2'd2 : 2'd3",
     "port[1:0] == 2'd3 ? 2'd2 : port[1:0] == 2'd1 ? 2'd1 : 2'd3"),
    ("highest byte lane first", DMA, "wire [1:0] lane = lanes[0] ? 2'd0 : lanes[1] ? 2'd1 : lanes[2] ? 2'd2 : 2'd3;",
     "wire [1:0] lane = lanes[3] ? 2'd3 : lanes[2] ? 2'd2 : lanes[1] ? 2'd1 : 2'd0;"),
    ("status shows no requests", DMA, "reg_rdata = {dreq | software_request, tc};", "reg_rdata = {software_request, tc};"),
    ("cascade channel transfers", DMA, "&& !(WORD && i == 0) &&", "&&"),
    ("disable bit ignored", DMA, "eligible[i] = !disabled &&", "eligible[i] = 1'b1 &&"),
    ("arbiter writes every word", ARBITER,
     "dma_we ? {|dma_sel[15:12], |dma_sel[11:8], |dma_sel[7:4], |dma_sel[3:0]} : 4'hf", "4'hf"),
    ("arbiter places words out of order", ARBITER, "dma_reply <= dma_reply + 1'b1;", "dma_reply <= dma_reply - 1'b1;"),
    ("arbiter answers before the last word", ARBITER,
     "dma_ack <= dma_issue_next == 0 && dma_waiting_next == 0;", "dma_ack <= dma_issue_next == 0;"),
    ("arbiter reads VGA memory", ARBITER, "dma_issue <= dma_in_ram ? dma_words : 4'b0000;", "dma_issue <= dma_words;"),
    ("second page block undecoded", DECODE, "(port_addr == 16'h0080 || port_addr == 16'h0088) && |sel[3:1]",
     "port_addr == 16'h0080 && |sel[3:1]"),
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
        [args.verilator, "--cc", "--exe", "--build", "-j", "4", "--top-module", "dma_tb", "--Mdir", str(work / "obj"),
         "-CFLAGS", "-O2 -std=c++20", *sources, str(HERE / "dma_tb.cpp")],
        capture_output=True, text=True)
    if build.returncode != 0:
        return f"{name}: build failed\n{build.stderr[-2000:]}", False
    for case in RUNS:
        try:
            result = subprocess.run([str(work / "obj" / "Vdma_tb"), *case], capture_output=True, text=True,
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
