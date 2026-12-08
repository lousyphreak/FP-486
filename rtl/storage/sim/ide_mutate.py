#!/usr/bin/env python3
"""Break the IDE hard disk RTL on purpose and check that the benches notice.

Each mutation edits a copy of ide_disk.sv (checked by ide_tb against 86Box) or
of sd_disk.sv (checked by sd_ide_tb, the card shared with the BIOS engine),
builds the testbench with it and runs a few image sizes and seeds, until one
fails. A mutation that passes them all is reported as missed.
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
IDE = "rtl/storage/ide_disk.sv"
SD = "rtl/storage/sd_disk.sv"
# Per edited file: the testbench's top, sources, C++ bench, whether it links
# the 86Box reference, and its runs.
BENCHES = {
    IDE: ("ide_tb", [IDE, "rtl/storage/sim/ide_tb.sv"], "ide_tb.cpp", True,
          [["errors", "1", "0"]] + [[scenario, str(seed), "10000"] for seed, scenario in
                                    enumerate(["hdd", "small", "huge", "big", "hdd", "small", "huge", "big"], 1)]),
    SD: ("sd_ide_tb", ["rtl/storage/sim/sd_host_model.sv", SD, IDE, "rtl/io/fdc.sv", "rtl/storage/sim/sd_ide_tb.sv"],
         "sd_ide_tb.cpp",
         False, [[str(seed), "4000"] for seed in range(1, 5)]),
}

# (name, original text, mutated text)
MUTATIONS = [
    ("CHS head wrap ignores SPECIFY", "if (h == cfg_hpc) begin", "if (h == 5'd16) begin"),
    ("sector 0 not read as sector 1", "sector_offset_q <= sector == 0 ? 8'd0 : sector - 8'd1;",
     "sector_offset_q <= sector - 8'd1;"),
    ("range check one sector short", "wire range_bad = {1'b0, cur_lba} + 33'(count) > {1'b0, capacity};",
     "wire range_bad = {1'b0, cur_lba} + 33'(count) >= {1'b0, capacity};"),
    ("window one sector too long", "wire available = into_window < 32'(win_size);",
     "wire available = into_window <= 32'(win_size);"),
    ("fetch overwrites the window without evicting", "if (win_size + fetch_now > 32) begin",
     "if (win_size + fetch_now > 40) begin"),
    ("completed fetch leaves the window size", "win_size <= win_size + 6'(fetch_k);", ""),
    ("eviction keeps the window size", "win_size <= 6'd32 - fetch_now;", ""),
    ("stale fetch kept", "if (!stale && !drop_pending) begin", "if (!drop_pending) begin"),
    ("invalidate ignored", "            if (invalidate)\n                drop_window(target);\n", ""),
    ("write keeps the read cache", "                            pos <= 0;\n                            drop_window(target);\n",
     "                            pos <= 0;\n"),
    ("drop during a fetch keeps it", "if (inflight && !(sd_done && port_busy && !port_write))\n                    stale <= 1;",
     "if (1'b0)\n                    stale <= 1;"),
    ("fetch fills slot 0", "wire [11:0] ring_fill_addr = {fetch_lo, 7'b0} + sd_buf_addr;",
     "wire [11:0] ring_fill_addr = sd_buf_addr;"),
    ("32-bit read from an odd word", "rdata[31:16] = ring_odd_start ? ring_even_q : ring_odd_q;",
     "rdata[31:16] = ring_odd_q;"),
    ("32-bit write to an odd word", "wbuf_even[host_index + 1'b1] <= wdata[31:16];",
     "wbuf_even[host_index] <= wdata[31:16];"),
    ("byte write not repeated", "word = data_lanes[1] ? wdata[15:0] : {2{wdata[7:0]}};",
     "word = data_lanes[1] ? wdata[15:0] : {8'h00, wdata[7:0]};"),
    ("status read keeps the interrupt", "if (addr && lane == 3 && !cur_dev)\n                                irqstat <= 0;",
     "if (1'b0)\n                                irqstat <= 0;"),
    ("READ MULTIPLE interrupts every sector", "if (command != READ_MULTIPLE || blockcount == 0)", "if (1'b1)"),
    ("WRITE MULTIPLE misses the last interrupt", "blockcount + 1'b1 >= blocksize || secount == 1) begin",
     "blockcount + 1'b1 >= blocksize) begin"),
    ("SET MULTIPLE accepts 1", "if (secount < 2 ||", "if (secount < 1 ||"),
    ("SPECIFY reads 0 sectors as 0", "cfg_spt <= count;", "cfg_spt <= {1'b0, secount};"),
    ("drive/head misses the LBA register", "                                    lba_addr[27:24] <= wdata[19:16];\n", ""),
    ("register writes while DRQ", "wire regs_writable = present && !status[7] && !status[3];",
     "wire regs_writable = present && !status[7];"),
    ("absent slave shows the master's status", "cur_dev ? 8'h00 : status", "status"),
    ("selecting a drive does not end a reset", "if (wdata[20] != cur_dev && reset_pending) begin", "if (1'b0) begin"),
    ("reset release from the slave keeps it selected",
     "                                status <= DRDY | DSC;\n                                cur_dev <= 0;\n",
     "                                status <= DRDY | DSC;\n"),
    ("diagnostics end without an interrupt", "                        diag <= 0;\n                        irqstat <= 1;\n",
     "                        diag <= 0;\n"),
    ("device control keeps the diagnostics interrupt",
     "                        diag <= 0;\n                        if (wdata[18] && !srst) begin",
     "                        if (wdata[18] && !srst) begin"),
    ("LBA transfers keep the address", "lba_addr <= lba_addr + 1'b1;", "lba_addr <= lba_addr;"),
    ("READ NATIVE MAX head 14", "head <= 4'd15;", "head <= 4'd14;"),
    ("IDENTIFY capacity is the image size", "60: return full_size[15:0];", "60: return capacity[15:0];"),
    ("SEEK accepts the cylinder past the end", "if (!lba_mode && cylinder >= tracks)",
     "if (!lba_mode && cylinder > tracks)"),
    ("read-ahead past the image", "target <= {1'b0, cur_lba} + 33'(count) + 33'(READAHEAD) > {1'b0, capacity} ?",
     "target <= 1'b0 ?"),
    ("FORMAT writes past the image", "if (format_lba < capacity) begin", "if (1'b1) begin"),
    ("nIEN ignored", "assign irq = present && !cur_dev && irqstat && !nien;", "assign irq = present && !cur_dev && irqstat;"),
    ("fetch ignores the ring's room", "wire [5:0] fetch_now = room < want16 ? room : want16;",
     "wire [5:0] fetch_now = want16;"),
    ("SPECIFY cylinders not truncated", "spec_cyl <= div_quotient[15:0];", "spec_cyl <= 16'hffff;"),
    ("SET FEATURES accepts PIO 4", "(secount[7:3] == 1 && secount[2:0] <= 3)", "(secount[7:3] == 1 && secount[2:0] <= 4)"),
    ("write error ignored", "                    if (sd_error != 0)\n                        fail(UNC_ERR);\n", ""),
]
MUTATIONS = [(IDE, *m) for m in MUTATIONS] + [(SD, *m) for m in [
    ("IDE fetch writes the BIOS buffer", "if (card_buffer_we && !host_drive)", "if (card_buffer_we && !host_fdc)"),
    ("IDE write keeps the BIOS cache", "                    if (ide_write)\n                        cache_count <= 0;\n", ""),
    ("BIOS write does not invalidate the drive",
     "                if (state == PROGRAM && image_slot == 0)\n                    ide_invalidate <= 1;\n", ""),
    ("card reads the BIOS buffer for IDE writes", ".buffer_rdata(host_ide ? ide_buf_rdata :",
     ".buffer_rdata(1'b0 ? ide_buf_rdata :"),
    ("IDE ignores the image base", "ide_physical <= image_base[0] + ide_lba;", "ide_physical <= ide_lba;"),
    ("floppy write keeps the BIOS cache", "                    if (fdc_write)\n                        cache_count <= 0;\n", ""),
    ("floppy fetch writes the BIOS buffer", "if (card_buffer_we && !host_drive)", "if (card_buffer_we && !host_ide)"),
    ("floppy uses the IDE image base", "fdc_physical <= image_base[1] + fdc_lba;", "fdc_physical <= image_base[0] + fdc_lba;"),
    ("card reads the BIOS buffer for floppy writes", "host_fdc ? fdc_buf_rdata : card_buffer_rdata", "card_buffer_rdata"),
]]


def run(args, index, mutation):
    target, name, before, after = mutation
    top, bench_sources, bench, reference, runs = BENCHES[target]
    work = args.build / "mutate" / f"m{index:02d}"
    shutil.rmtree(work, ignore_errors=True)
    work.mkdir(parents=True)
    text = (ROOT / target).read_text()
    if text.count(before) != 1:
        return f"{name}: mutation does not apply", False
    mutated = work / Path(target).name
    mutated.write_text(text.replace(before, after))
    sources = [str(mutated) if source == target else str(ROOT / source) for source in bench_sources]
    build = subprocess.run(
        [args.verilator, "--cc", "--exe", "--build", "-j", "4", "--top-module", top, "--Mdir", str(work / "obj"),
         "-CFLAGS", f"-O2 -std=c++20 -I{HERE}", *sources, str(HERE / bench),
         *([str(args.reference.resolve())] if reference else [])],
        capture_output=True, text=True)
    if build.returncode != 0:
        return f"{name}: build failed\n{build.stderr[-2000:]}", False
    for case in runs:
        try:
            result = subprocess.run([str(work / "obj" / f"V{top}"), *case], capture_output=True, text=True,
                                    timeout=600)
        except subprocess.TimeoutExpired:
            shutil.rmtree(work, ignore_errors=True)
            return f"{name}: caught by {top} {" ".join(case)}: timed out", True
        if result.returncode != 0:
            fails = [line for line in result.stdout.splitlines() if line.startswith("FAIL")]
            shutil.rmtree(work, ignore_errors=True)
            return f"{name}: caught by {top} {" ".join(case)}: {fails[0] if fails else 'failed'}", True
    shutil.rmtree(work, ignore_errors=True)
    return f"{name}: MISSED", False


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--build", type=Path, required=True)
    parser.add_argument("--reference", type=Path, required=True, help="the compiled 86Box reference object")
    parser.add_argument("--verilator", default="verilator")
    parser.add_argument("--only", help="run the mutations whose name contains this text")
    args = parser.parse_args()
    chosen = [(i, m) for i, m in enumerate(MUTATIONS) if not args.only or args.only in m[1]]
    with ThreadPoolExecutor(max_workers=max(1, (os.cpu_count() or 4) // 4)) as pool:
        results = list(pool.map(lambda im: run(args, *im), chosen))
    missed = 0
    for line, ok in results:
        print(line)
        missed += not ok
    print(f"{len(results) - missed} of {len(results)} mutations caught")
    sys.exit(1 if missed else 0)


if __name__ == "__main__":
    main()
