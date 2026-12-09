#!/usr/bin/env python3
"""Break the IDE hard disk RTL on purpose and check that the benches notice.

Each mutation edits a copy of ide_disk.sv or ide_busmaster.sv (checked by
ide_tb against 86Box), of sd_disk.sv (checked by sd_ide_tb, the card shared
with the BIOS engine) or of sd_link.sv or sd_host.sv (checked by sd_host_tb
against a model of the card's lines), builds the testbench with it and runs a
few image sizes and seeds, until one fails. A mutation that passes them all
is reported as missed.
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
BM = "rtl/storage/ide_busmaster.sv"
LINK = "rtl/storage/sd_link.sv"
HOST = "rtl/storage/sd_host.sv"
# Per edited file: the testbench's top, sources, C++ bench, whether it links
# the 86Box reference, and its runs.
BENCHES = {
    IDE: ("ide_tb", [IDE, BM, "rtl/storage/sim/ide_tb.sv"], "ide_tb.cpp", True,
          [["errors", "1", "0"]] + [[scenario, str(seed), "10000"] for seed, scenario in
                                    enumerate(["hdd", "small", "huge", "big", "hdd", "small", "huge", "big"], 1)]),
    SD: ("sd_ide_tb", ["rtl/storage/sim/sd_host_model.sv", SD, IDE, "rtl/io/fdc.sv", "rtl/storage/sim/sd_ide_tb.sv"],
         "sd_ide_tb.cpp",
         False, [[str(seed), "4000"] for seed in range(1, 5)]),
}
BENCHES[BM] = BENCHES[IDE]
BENCHES[LINK] = ("sd_host_tb", [LINK, HOST, "rtl/storage/sim/sd_host_tb.sv"], "sd_host_tb.cpp", False,
                 [[str(seed), "150"] for seed in range(1, 4)])
BENCHES[HOST] = BENCHES[LINK]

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
    ("32-bit write to an odd word", "wb_even_index = two_words && pos[0] ? host_index + 1'b1 : host_index;",
     "wb_even_index = host_index;"),
    ("byte write not repeated", "wb_word = data_lanes[1] ? host_wdata[15:0] : {2{host_wdata[7:0]}};",
     "wb_word = data_lanes[1] ? host_wdata[15:0] : {8'h00, host_wdata[7:0]};"),
    ("status read keeps the interrupt", "if (host_addr && lane == 3 && !cur_dev)\n                                irqstat <= 0;",
     "if (1'b0)\n                                irqstat <= 0;"),
    ("READ MULTIPLE interrupts every sector", "if (!is_dma && (command != READ_MULTIPLE || blockcount == 0))", "if (!is_dma)"),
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
    ("diagnostics end without an interrupt", "                        diag <= 0;\n                        raise_irq();\n",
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
    ("SET FEATURES accepts PIO 5", "(secount[7:3] == 1 && secount[2:0] <= 4)", "(secount[7:3] == 1 && secount[2:0] <= 5)"),
    ("write error ignored", "                    sector_written();\n                    if (sd_error != 0)\n                        fail(UNC_ERR);\n",
     "                    sector_written();\n"),
    ("DMA write error ignored", "                        finish();\n                    if (sd_error != 0)\n                        fail(UNC_ERR);\n",
     "                        finish();\n"),
    ("DMA direction always from the drive", "assign dma_to_drive = is_dma_write;", "assign dma_to_drive = 1'b0;"),
    ("DMA read moves one sector too many", "if (dma_left != 1)\n                                        phase <= P_READ_WAIT;",
     "if (dma_left != 0)\n                                        phase <= P_READ_WAIT;"),
    ("DMA read ends before the bus master's writes", "P_DMA_END: if (dma_flushed)", "P_DMA_END: if (1'b1)"),
    ("DMA write keeps asking after the last sector", "if (dma_left == 1)\n                                            dma_phase <= 0;",
     "if (1'b0)\n                                            dma_phase <= 0;"),
    ("commits keep the buffer's LBA", "wb_lba <= lba + 32'(n);", "wb_lba <= lba;"),
    ("commits keep the buffer's first slot", "wb_lo <= wb_lo + n[4:0];", ""),
    ("commits send from slot 0", "fetch_lo <= write_from;", "fetch_lo <= 5'd0;"),
    ("soft reset drops a PIO write's buffered sectors", "if (wb_count != 0 && !is_dma) begin", "if (1'b0) begin"),
    ("buffered sectors joined by one that does not follow",
     "if (wb_count != 0 && (range_bad || cur_lba != wb_lba + 32'(wb_count))) begin",
     "if (wb_count != 0 && range_bad) begin"),
    ("sector after a gap dropped", "                    else\n                        wait_for(1);", "                    else\n                        phase <= P_IDLE;"),
    ("PIO buffer holds 33 sectors", "else if (wb_count == 6'(WRITE_BATCH - 1) || secount == 1)",
     "else if (wb_count == 6'(WRITE_BATCH) || secount == 1)"),
    ("PIO write's last sector stays buffered", "else if (wb_count == 6'(WRITE_BATCH - 1) || secount == 1)",
     "else if (wb_count == 6'(WRITE_BATCH - 1))"),
    ("DMA buffer holds 33 sectors", "if (wb_count == 6'(WRITE_BATCH - 1) || dma_left == 1) begin",
     "if (wb_count == 6'(WRITE_BATCH) || dma_left == 1) begin"),
    ("an abandoned command leaves its sectors buffered", "        wb_count <= 0;\n        active_read <= 0;", "        active_read <= 0;"),
    ("table overrun ignored by the drive", "if (dma_abort && dmarq) begin", "if (1'b0) begin"),
    ("wide DMA strobe moves one word", "dma_wide ? 4'b1111 : 4'b0011", "4'b0011"),
    ("no interrupt update when nIEN clears", "if (nien && !wdata[17])\n                            irq_event <= 1;", ""),
    ("IDENTIFY shows Ultra DMA as multiword", "88: return {xfer_mode == 2'd3 ?", "88: return {xfer_mode == 2'd2 ?"),
    ("SET FEATURES accepts Ultra DMA 6", "(secount[7:3] == 8 && secount[2:0] <= 5)", "(secount[7:3] == 8 && secount[2:0] <= 6)"),
]
BM_MUTATIONS = [
    ("descriptor count keeps bit 0", "line_data[32 * ptr_cur[3:2] +: 16] & 16'hfffe;", "line_data[32 * ptr_cur[3:2] +: 16];"),
    ("descriptor count 0 is not 64 KiB", "count <= {prd_count == 0, prd_count};", "count <= {1'b0, prd_count};"),
    ("end of table from bit 30", "eot <= line_data[32 * ptr_cur[3:2] + 31];", "eot <= line_data[32 * ptr_cur[3:2] + 30];"),
    ("exact end of table stays active", "if (count == 0 && eot)\n                                active[0] <= 1'b0;",
     "if (1'b0)\n                                active[0] <= 1'b0;"),
    ("command end keeps the error bit", "error[0] <= 1'b0;\n                            if (count == 0 && eot)",
     "if (count == 0 && eot)"),
    ("table overrun sets no error", "error[0] <= 1'b1;\n                            dma_abort <= 1'b1;", "dma_abort <= 1'b1;"),
    ("next descriptor never fetched", "end else if (dmarq) begin\n                            prd_half <= 1'b0;",
     "end else if (1'b0) begin\n                            prd_half <= 1'b0;"),
    ("last partial line not written", "if (line_mask != 0)\n                            state <= S_FLUSH;\n                        else begin",
     "if (1'b0)\n                            state <= S_FLUSH;\n                        else begin"),
    ("read line reused for another address", "if (!line_valid || !line_hit) begin", "if (!line_valid) begin"),
    ("line written at the current position", "mem_addr <= line;\n                        mem_sel <= line_mask;",
     "mem_addr <= mem_pos[31:4];\n                        mem_sel <= line_mask;"),
    ("written line mask kept", "if (mem_we)\n                    line_mask <= '0;", "if (mem_we)\n                    ;"),
    ("interrupt bit without an interrupt update", "if (irq && irq_event)", "if (irq)"),
    ("status bit 2 clears the error bit", "if (v[1]) error[c] <= 1'b0;", "if (v[2]) error[c] <= 1'b0;"),
    ("table pointer drops bit 2", "ptr[c][7:2] <= v[7:2];", "ptr[c][7:2] <= {v[7:3], 1'b0};"),
    ("stop leaves the engine active", "active[c] <= 1'b0;\n                                    if (!c && !xfer)",
     "if (!c && !xfer)"),
    ("secondary start loads the primary engine", "if (!c) begin\n                                        ptr_cur <= ptr[c];",
     "if (1'b1) begin\n                                        ptr_cur <= ptr[c];"),
]
MUTATIONS = [(IDE, *m) for m in MUTATIONS] + [(BM, *m) for m in BM_MUTATIONS] + [(SD, *m) for m in [
    ("IDE fetch writes the BIOS buffer", "if (card_buffer_we && !host_drive)", "if (card_buffer_we && !host_fdc)"),
    ("IDE write keeps the BIOS cache", "                    if (ide_write)\n                        cache_count <= 0;\n", ""),
    ("BIOS write does not invalidate the drive",
     "                if (state == PROGRAM && command == WRITE_IMAGE && image_slot == 0)\n                    ide_invalidate <= 1;\n",
     ""),
    ("card reads the BIOS buffer for IDE writes", ".buffer_rdata(host_ide ? ide_buf_rdata :",
     ".buffer_rdata(1'b0 ? ide_buf_rdata :"),
    ("IDE ignores the image base", "ide_physical <= image_base[0] + ide_lba;", "ide_physical <= ide_lba;"),
    ("floppy write keeps the BIOS cache", "                    if (fdc_write)\n                        cache_count <= 0;\n", ""),
    ("floppy fetch writes the BIOS buffer", "if (card_buffer_we && !host_drive)", "if (card_buffer_we && !host_ide)"),
    ("floppy uses the IDE image base", "fdc_physical <= image_base[1] + fdc_lba;", "fdc_physical <= image_base[0] + fdc_lba;"),
    ("card reads the BIOS buffer for floppy writes", "host_fdc ? fdc_buf_rdata : card_buffer_rdata", "card_buffer_rdata"),
    ("card write guard ignores the CD", "for (genvar s = 0; s < 3; s++) begin : guard",
     "for (genvar s = 0; s < 2; s++) begin : guard"),
    ("card write guard refuses the sector after an image",
     "{1'b0, lba} < {1'b0, image_base[s]} + {1'b0, image_count[s]} &&",
     "{1'b0, lba} <= {1'b0, image_base[s]} + {1'b0, image_count[s]} &&"),
    ("card write guard refuses the sector before an image", "{1'b0, image_base[s]} < request_end;",
     "{1'b0, image_base[s]} <= request_end;"),
    ("card write guard off", "else if (command == WRITE_CARD && touches_image)", "else if (1'b0)"),
    ("card write at the image base", "physical_lba <= command == WRITE_CARD ? lba : image_base[image_slot] + lba;",
     "physical_lba <= image_base[image_slot] + lba;"),
    ("write takes one sector", "if (cpu_ptr == {transfer_count[4:0] - 5'd1, 7'h7f})", "if (cpu_ptr == 127)"),
    ("command does not drop a loading write", "wire accepting = state == IDLE || state == LOAD_WRITE;",
     "wire accepting = state == IDLE;"),
    ("read-only image written", "else if (command == WRITE_IMAGE && read_only[image_slot])", "else if (1'b0)"),
    ("floppy never write-protected", "assign fdc_read_only = read_only[1];", "assign fdc_read_only = 1'b0;"),
    ("mount keeps the read-only flag", "                                read_only[image_slot] <= mount_read_only;\n", ""),
    ("read-only status bit clear", "wire slot_read_only = image_slot != 3 && read_only[image_slot];",
     "wire slot_read_only = 1'b0;"),
    ("locked slot mounted", "else if (locked[image_slot])", "else if (1'b0)"),
    ("eject reports an error", "if (count != 0)\n                                    error <= E_INVALID;",
     "error <= E_INVALID;"),
    ("query gives slot 0's size", "count <= image_count[image_slot];", "count <= image_count[0];"),
    ("boot word cleared by a CPU reset", "if (power_reset)\n            boot_word <= 0;",
     "if (power_reset || reset)\n            boot_word <= 0;"),
]] + [(LINK, *m) for m in [
    ("multiple block write sends one block", "if (cmd_index == 25 && blocks_left != 1 && data_error == 0) begin",
     "if (1'b0) begin"),
    ("block sent after a CRC error token", "if (cmd_index == 25 && blocks_left != 1 && data_error == 0) begin",
     "if (cmd_index == 25 && blocks_left != 1) begin"),
    ("each block of a multiple write starts the buffer over",
     "blocks_left <= blocks_left - 1'b1;\n                            crc_bit <= 0;",
     "blocks_left <= blocks_left - 1'b1;\n                            buffer_addr <= 0;\n                            crc_bit <= 0;"),
    ("multiple write counts blocks twice", "blocks_left <= blocks_left - 1'b1;\n                            crc_bit <= 0;",
     "blocks_left <= blocks_left - 6'd2;\n                            crc_bit <= 0;"),
    ("CMD25 not a write", "24, 25: data_state <= WRITE_GAP;", "24: data_state <= WRITE_GAP;"),
]] + [(HOST, *m) for m in [
    ("CMD25 for one sector", "command = transfer_count == 1 ? 6'd24 : 6'd25;", "command = 6'd25;"),
    ("CMD24 for many sectors", "command = transfer_count == 1 ? 6'd24 : 6'd25;", "command = 6'd24;"),
    ("CMD25 told one block", "argument = argument_sector;\n                command_blocks = transfer_count;\n            end\n            STOP_WRITE",
     "argument = argument_sector;\n            end\n            STOP_WRITE"),
    ("no CMD12 after a multiple block write", "transfer_error <= command_error;\n                                state <= STOP_WRITE;",
     "transfer_error <= command_error;\n                                state <= WRITE_STATUS;"),
    ("CMD12 replaces the write's error", "if (transfer_error == 0)\n                                transfer_error <= command_error;",
     "transfer_error <= command_error;"),
    ("write error from before the transfer kept", "error <= 0;\n                        transfer_error <= 0;",
     "error <= 0;"),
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
