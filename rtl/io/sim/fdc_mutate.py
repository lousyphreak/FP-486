#!/usr/bin/env python3
"""Break the floppy controller RTL on purpose and check that fdc_tb notices.

Each mutation edits a copy of fdc.sv, builds the testbench with it and runs
every scenario with a few seeds, until one fails. A mutation that passes them
all is reported as missed.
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
FDC = ROOT / "rtl/io/fdc.sv"
RUNS = [[scenario, str(seed), "3000"] for seed in (1, 2) for scenario in
        ["144", "ro", "720", "ss", "288", "odd", "tiny", "empty"]]

# (name, original text, mutated text)
MUTATIONS = [
    ("READ decoded with the WRITE mask", "if ((c & 8'h1f) == 8'h06) return H_READ;",
     "if ((c & 8'h3f) == 8'h06) return H_READ;"),
    ("FORMAT AND WRITE takes no parameters", "            H_FORMAT_WRITE: return 10;\n", ""),
    ("RESTORE one parameter short", "H_RESTORE: return 17;", "H_RESTORE: return 16;"),
    ("1.44 MB medium has 79 tracks", "2880: return '{18, 80, 1, RATE_500K};", "2880: return '{18, 79, 1, RATE_500K};"),
    ("360 KB 3.5-inch medium double-sided", "720: return '{9, 80, 0, RATE_250K};", "720: return '{9, 80, 1, RATE_250K};"),
    ("unknown size gets 1.44 MB geometry", "default: return '{36, 80, 1, RATE_1M};",
     "default: return '{18, 80, 1, RATE_500K};"),
    ("MSR read leaves reset alone", "                                    rb <= msr;\n                                    dsr[6] <= 0;\n"
     "                                    dor[2] <= 1;\n", "                                    rb <= msr;\n"
     "                                    dsr[6] <= 0;\n"),
    ("DOR read without the selected drive", "rb <= dor | 8'(cur_drv);", "rb <= dor;"),
    ("DIR shows drive 0", "rb <= d_changed[phys] ? 8'h80 : 8'h00;", "rb <= d_changed[0] ? 8'h80 : 8'h00;"),
    ("seek keeps the disk change flag", "                            if (d_inserted[seek_drive])\n"
     "                                d_changed[seek_drive] <= 0;\n", ""),
    ("reset SENSE INTERRUPT counts from C1", "8'hc0 + 8'd4 - 8'(reset_sensei)", "8'hc0 + 8'd3 - 8'(reset_sensei)"),
    ("result status 0 without the head", "{status0[7:3], d_head[phys] != 0, 1'b0, cur_drv}",
     "{status0[7:3], 1'b0, 1'b0, cur_drv}"),
    ("sector size code not capped at 7", "cmd[5] > 7 ? 3'd7 : cmd[5][2:0]", "cmd[5][2:0]"),
    ("multi-track length ignored", "cmd[0][7] ? 10'(count) + 10'(cmd[6]) : 10'(count)", "10'(count)"),
    ("DTL ignored", "cmd[5] == 0 ? 24'(cmd[8]) :", "1'b0 ? 24'(cmd[8]) :"),
    ("EOT below the first sector accepted", "if (cmd[5] != 0 && count < 0)", "if (1'b0)"),
    ("data rate not checked", "if (dsr[1:0] != d_rate[phys])\n                        stop(SR0_ABNTERM, SR1_MA, 8'h00, 1, S_YIELD);",
     "if (1'b0)\n                        stop(SR0_ABNTERM, SR1_MA, 8'h00, 1, S_YIELD);"),
    ("EOT does not end the track", "if (s >= d_last[phys] || s == eot) begin", "if (s >= d_last[phys]) begin"),
    ("multi-track stays on head 0", "if (h == 0 && d_dbl[phys])\n                                h = 1;",
     "if (1'b0)\n                                h = 1;"),
    ("seek to the same sector moves", "if (lin_new != lin_cur) begin", "if (1'b1) begin"),
    ("single-sided medium counted with two sides", "(dbl ? {1'b0, track, 1'b0} : {2'b0, track})",
     "{1'b0, track, 1'b0}"),
    ("card sector one off", "card_lin <= 21'(lin_a_cur) * 21'(d_last[phys]) + 21'(d_sect[phys]) - 21'd1;",
     "card_lin <= 21'(lin_a_cur) * 21'(d_last[phys]) + 21'(d_sect[phys]);"),
    ("short DMA write not merged with the sector", "if (chunk_len < 512)\n                            card(0, chunk_len, S_WRITE_CARD);",
     "if (1'b0)\n                            card(0, chunk_len, S_WRITE_CARD);"),
    ("failed read clears the DMA bytes", "b_we[b] = {clear_word, 2'(b)} >= 9'(keep) && keep < 512;", "b_we[b] = 1'b1;"),
    ("card read overwrites the DMA bytes",
     "a_we[b] = sd_buf_we && card_reading && {sd_buf_addr[6:0], 2'(b)} >= 9'(keep) && keep < 512;",
     "a_we[b] = sd_buf_we && card_reading;"),
    ("scan compares the wrong way", "scan_result <= dma_byte < compare_byte ? 2'd1 : 2'd2;",
     "scan_result <= dma_byte < compare_byte ? 2'd2 : 2'd1;"),
    ("scan result without SEH", "xfer_dir >= DIR_SCANE && xfer_dir <= DIR_SCANH ? SR2_SEH : 8'h00", "8'h00"),
    ("terminal count ignored", "data_pos + 24'(len) == data_len || dma_tc ? S_CHUNK_END",
     "data_pos + 24'(len) == data_len ? S_CHUNK_END"),
    ("terminal count does not end the transfer", "if (dma_tc)\n                        tc_seen <= 1;",
     "if (1'b0)\n                        tc_seen <= 1;"),
    ("read-only failure skips the sector read", "if (data_len - data_pos < 512 || dma_tc)\n                        card(0, 0, S_READ_ONLY);",
     "if (1'b0)\n                        card(0, 0, S_READ_ONLY);"),
    ("write to a read-only medium", "S_DMA_BYTE: if (xfer_dir == DIR_WRITE && d_ro[phys])", "S_DMA_BYTE: if (1'b0)"),
    ("non-DMA read stays on its sector", "else if (data_pos != 0) begin\n                        next_ret <= S_PIO_READ_NEXT;",
     "else if (1'b0) begin\n                        next_ret <= S_PIO_READ_NEXT;"),
    ("non-DMA write commits only at the end", "if (data_pos[8:0] == 511 || pos == data_len) begin",
     "if (pos == data_len) begin"),
    ("last result byte keeps the interrupt", "status0 <= 0;\n                        intpend <= 0;\n", "status0 <= 0;\n"),
    ("DUMPREG without the DMA bit", "res[5] <= {timer1[6:0], dor[3]};", "res[5] <= {timer1[6:0], 1'b0};"),
    ("SPECIFY ignores non-DMA", "dor[3] <= !cmd[2][0];", "dor[3] <= 1'b1;"),
    ("LOCK result in bit 7", "res[0] <= {3'b0, cmd[0][7], 4'b0};", "res[0] <= {cmd[0][7], 7'b0};"),
    ("RELATIVE SEEK IN stops at the last track", "d_max[phys] - 1'b1 : d_track[phys] + cmd[2];",
     "d_max[phys] : d_track[phys] + cmd[2];"),
    ("TDR boot select ignored", "3: if (dor[2]) boot_select <= v[2];", "3: ;"),
    ("CCR ignored", "7: if (dor[2]) dsr[1:0] <= v[1:0];", "7: if (dor[2]) dsr[1:0] <= 2'b00;"),
    ("READ ID does not advance the sector", "d_sect[phys] <= mod_sect + 1'b1;", "d_sect[phys] <= mod_sect;"),
    ("VERIFY length rounded to sectors",
     "chunk_len <= data_len - data_pos > 512 ? 10'd512 : 10'(data_len - data_pos);", "chunk_len <= 10'd512;"),
    ("medium never read-only", "d_ro[0] <= read_only;", "d_ro[0] <= 0;"),
    ("eject keeps the disk", "d_inserted[0] <= 0;\n                            d_ro[0] <= 1;",
     "d_ro[0] <= 1;"),
    ("SENSE DRIVE without write protect", "{1'b0, d_ro[phys], 1'b1, d_track[phys] == 0",
     "{1'b0, 1'b0, 1'b1, d_track[phys] == 0"),
    ("reset leaves drive 1 alone", "seek_drive <= 1;\n                    seek_ret <= S_RESET_DONE;\n"
     "                    state <= S_SEEK;", "state <= S_RESET_DONE;"),
    ("parameters without RQM", "if (p != 0)\n                            m[7] = 1;\n", ""),
    ("failed seek reports the drive's track", "res[3] <= stop_patch ? cmd[2] : d_track[phys];",
     "res[3] <= d_track[phys];"),
    ("seeks do not select their drive", "H_RECAL, H_SEEK, H_REL_IN, H_REL_OUT: cur_drv <= cmd[1][0];",
     "H_RECAL, H_SEEK, H_REL_IN, H_REL_OUT: ;"),
]


def run(args, index, mutation):
    name, before, after = mutation
    work = args.build / "mutate" / f"m{index:02d}"
    shutil.rmtree(work, ignore_errors=True)
    work.mkdir(parents=True)
    text = FDC.read_text()
    if text.count(before) != 1:
        return f"{name}: mutation does not apply", False
    mutated = work / "fdc.sv"
    mutated.write_text(text.replace(before, after))
    build = subprocess.run(
        [args.verilator, "--cc", "--exe", "--build", "-j", "4", "--top-module", "fdc", "-GREADID_CLOCKS=3000",
         "--Mdir", str(work / "obj"), "-CFLAGS", f"-O2 -std=c++20 -I{HERE}", str(mutated), str(HERE / "fdc_tb.cpp"),
         str(args.reference.resolve())],
        capture_output=True, text=True)
    if build.returncode != 0:
        return f"{name}: build failed\n{build.stderr[-2000:]}", False
    for case in RUNS:
        try:
            result = subprocess.run([str(work / "obj" / "Vfdc"), *case], capture_output=True, text=True, timeout=600)
        except subprocess.TimeoutExpired:
            shutil.rmtree(work, ignore_errors=True)
            return f"{name}: caught by fdc_tb {' '.join(case)}: timed out", True
        if result.returncode != 0:
            fails = [line for line in result.stdout.splitlines() if line.startswith("FAIL")]
            shutil.rmtree(work, ignore_errors=True)
            return f"{name}: caught by fdc_tb {' '.join(case)}: {fails[0] if fails else 'failed'}", True
    shutil.rmtree(work, ignore_errors=True)
    return f"{name}: MISSED", False


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--build", type=Path, required=True)
    parser.add_argument("--reference", type=Path, required=True, help="the compiled QEMU reference object")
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
    print(f"{len(results) - missed} of {len(results)} mutations caught")
    sys.exit(1 if missed else 0)


if __name__ == "__main__":
    main()
