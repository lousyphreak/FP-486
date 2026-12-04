#!/usr/bin/env python3
"""Break the ViRGE RTL on purpose and check that virge_tb notices.

Each mutation edits a copy of one RTL file, builds the testbench against the
patched 86Box reference that make test built, and runs the tests until one
fails. A mutation that passes them all is reported as missed.

    make -C rtl/video/virge mutate
"""

import argparse
from concurrent.futures import ThreadPoolExecutor
import os
from pathlib import Path
import shutil
import subprocess
import sys

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent
RTL = ["virge_pkg.sv", "virge_cdc.sv", "virge_fifo.sv", "virge_miu.sv", "virge_cpu_port.sv", "virge_regs.sv",
       "virge_status.sv", "virge_s3d_regs.sv", "virge_s2d.sv", "virge_vga_regs.sv", "virge_vga_mem.sv", "virge_display.sv", "virge.sv"]
# The display test takes minutes, so it runs last and once.
RUNS = [["blit", "1", "typical"], ["perf", "1", "typical"], ["blit", "3", "fast"]] + \
       [[t, "1", "typical"] for t in ("regs", "mapping", "status", "s3d", "memory", "rom", "vga")] + \
       [[t, "2", "slow"] for t in ("blit", "regs", "mapping", "memory", "vga")] + [["display", "1", "fast"]]

# (name, file, original text, mutated text)
MUTATIONS = [
    # S3d 2D unit (databook 19.3, Appendix A).
    ("2D: ROP operands P and S swapped", "virge_s2d.sv", "o[b] = r[{p[b], s[b], d[b]}];", "o[b] = r[{s[b], p[b], d[b]}];"),
    ("2D: destination use misread", "virge_s2d.sv", "((rop ^ (rop >> 1)) & 8'h55)", "((rop ^ (rop >> 1)) & 8'h05)"),
    ("2D: source use misread", "virge_s2d.sv", "((rop ^ (rop >> 2)) & 8'h33)", "((rop ^ (rop >> 2)) & 8'h03)"),
    ("2D: clip right exclusive", "virge_s2d.sv", "b_x >= clip_lx && b_x <= clip_rx", "b_x >= clip_lx && b_x < clip_rx"),
    ("2D: clip ignores Y", "virge_s2d.sv", "!(b_yin && b_x >= clip_lx", "!(1'b1 && b_x >= clip_lx"),
    ("2D: HC ignored", "virge_s2d.sv", "wire clip_masked = hc &&", "wire clip_masked = 1'b0 &&"),
    ("2D: DE ignored", "virge_s2d.sv", "c_mask <= !de ||", "c_mask <= 1'b0 ||"),
    ("2D: 16 bpp colour key off", "virge_s2d.sv", "bpp == 2'd2 && b_img[15:0] == regs.src_fg[15:0]", "1'b0"),
    ("2D: 16 bpp colour key on 8 bits", "virge_s2d.sv", "bpp == 2'd2 && b_img[15:0] == regs.src_fg[15:0]",
     "bpp == 2'd2 && b_img[7:0] == regs.src_fg[7:0]"),
    ("2D: 24 bpp colour key on", "virge_s2d.sv", "bpp == 2'd2 && b_img[15:0] == regs.src_fg[15:0]",
     "bpp != 2'd1 && b_img[15:0] == regs.src_fg[15:0]"),
    ("2D: mono transparency inverted", "virge_s2d.sv", "(ms ? !b_mono :", "(ms ? b_mono :"),
    ("2D: mono pattern bit order", "virge_s2d.sv", "mono_row[3'd7 - pat_col]", "mono_row[pat_col]"),
    ("2D: mono pattern halves swapped", "virge_s2d.sv", "nx_mono_row <= h.y[2] ? regs.mono1", "nx_mono_row <= !h.y[2] ? regs.mono1"),
    ("2D: 16 bpp pattern rows 8 bytes", "virge_s2d.sv", "bpp == 2'd2 ? {3'b000, h.y[2:0]} << 2 :",
     "bpp == 2'd2 ? {3'b000, h.y[2:0]} << 1 :"),
    ("2D: rectangle uses the pattern", "virge_s2d.sv", "!is_blit ? regs.pat_fg[23:0] :\n        mp ?",
     "1'b0 ? regs.pat_fg[23:0] :\n        mp ?"),
    ("2D: ITA word as doubleword", "virge_s2d.sv", "ita == 2'd1 ? {left[5:4], 4'b0000}", "ita == 2'd1 ? {left[5], 5'b00000}"),
    ("2D: FDO ignored", "virge_s2d.sv", "img_first ? {1'b0, fdo, 3'b000} : 6'd0", "6'd0"),
    ("2D: mono bytes in register order", "virge_s2d.sv", "{data[7:0], data[15:8], data[23:16], data[31:24]}", "data"),
    ("2D: no colour carry", "virge_s2d.sv", "img_carried <= img_carried + 5'(img_bits);", "img_carried <= img_carried;"),
    ("2D: mono row end keeps the rest", "virge_s2d.sv", "if (ms) img_word <= (img_word << 1) << (left - kept);",
     "if (ms) img_word <= img_word << 1;"),
    ("2D: line start not clamped", "virge_s2d.sv", "? end0 : acc_x;", "? acc_x : acc_x;"),
    ("2D: line ends on LXEND1", "virge_s2d.sv", "end1_past = line_dir ? end1 + 13'sd1 : end1 - 13'sd1;", "end1_past = end1;"),
    ("2D: line first pixel masked like the rest", "virge_s2d.sv",
     "(b_first ? (b_first_line && before0) || (b_last_line && after1)", "(1'b0 ? (b_first_line && before0) || (b_last_line && after1)"),
    ("2D: backward scan lines drawn", "virge_s2d.sv", "lskip <= line_dir ? nx_acc_x > nx_new_x : nx_acc_x < nx_new_x;", "lskip <= 1'b0;"),
    ("2D: negative X wraps in 13 bits", "virge_s2d.sv", "walk_span.d_lo = row_d + x_bytes(line_low, bpp);",
     "walk_span.d_lo = row_d + 22'(times_bpp(line_low, bpp));"),
    ("2D: long scan lines in one span", "virge_s2d.sv", "wire line_chunk = line_n > 13'd2048;", "wire line_chunk = 1'b0;"),
    ("2D: polygon left edge always reloaded", "virge_s2d.sv", "if (regs.pycnt[29]) edge_l <= regs.plxstart;",
     "edge_l <= regs.plxstart;"),
    ("2D: polygon Y does not wrap", "virge_s2d.sv", "poly_y == 11'd0 ? row_d - 22'(dest_stride) + 22'({dest_stride, 11'h000})",
     "1'b0 ? row_d - 22'(dest_stride) + 22'({dest_stride, 11'h000})"),
    ("2D: PYSTART not written back", "virge_s2d.sv", "assign regs_update = finish && command == C_POLY;",
     "assign regs_update = 1'b0;"),
    ("2D: X does not wrap", "virge_s2d.sv", "wire [11:0] dist_d = xp ? 12'd2048 - {1'b0, xd} : {1'b0, xd} + 12'd1;",
     "wire [11:0] dist_d = 12'd2048;"),
    ("2D: YP ignored", "virge_s2d.sv", "yd <= yp ? yd + 13'sd1 : yd - 13'sd1;", "yd <= yd - 13'sd1;"),
    ("2D: source rows at the destination stride", "virge_s2d.sv",
     "row_s <= yp ? row_s + 22'(src_stride) : row_s - 22'(src_stride);",
     "row_s <= yp ? row_s + 22'(dest_stride) : row_s - 22'(dest_stride);"),
    ("2D: line pair halves swapped", "virge_s2d.sv", "pair = off[4] ? {even_q, odd_q} : {odd_q, even_q};",
     "pair = off[4] ? {odd_q, even_q} : {even_q, odd_q};"),
    ("2D: no read-after-write check", "virge_s2d.sv", "!flight_full && ring_room && !hazard &&", "!flight_full && ring_room &&"),
    ("2D: write queue never stops the pixels", "virge_s2d.sv", "wire adv = wq_count <= 5'd11 && !conflict;", "wire adv = !conflict;"),
    ("2D: accumulator merges into another line", "virge_s2d.sv", "keep = acc_used[k] && acc_line[k] == l;",
     "keep = acc_used[k];"),
    ("2D: two finished lines leave at once", "virge_s2d.sv", "assign conflict = d_valid &&", "assign conflict = 1'b0 &&"),
    ("2D: pixel crossing a line stays in one", "virge_s2d.sv", "wire line_t d_l1 = d_end[4] ? d_dline + 1'b1 : d_dline;",
     "wire line_t d_l1 = d_dline;"),
    ("2D: ring overcommitted", "virge_s2d.sv", "11'(need_s) <= 11'd1024 - (s_wp - s_rp)", "11'(need_s) <= 11'd1536 - (s_wp - s_rp)"),
    ("2D: span ready a line early", "virge_s2d.sv", "flight_in.ready_at = req_total + 16'(need_s) + 16'(need_d);",
     "flight_in.ready_at = req_total + 16'(need_s) + 16'(need_d) - 16'd1;"),
    ("2D: pending range keeps only the last span", "virge_s2d.sv",
     "pend_lo <= !pend_valid || head_d_line < pend_lo ? head_d_line : pend_lo;", "pend_lo <= head_d_line;"),
    ("2D: line X never steps after the first", "virge_s2d.sv", "line_nx <= line_nx2;", "line_nx <= line_nx;"),
    ("2D: backward span starts one pixel late", "virge_s2d.sv",
     "start = h.dir ? 13'd0 : h.bytes - 13'(bpp);", "start = h.dir ? 13'd0 : h.bytes;"),
    ("2D: done never reported", "virge_s2d.sv", "                    done_event <= 1'b1;\n", "                    done_event <= 1'b0;\n"),
    ("2D: idle before the launch is taken", "virge_s2d.sv", "assign busy = launch || running ||", "assign busy = running ||"),
    ("2D: responses taken after a reset", "virge_s2d.sv", "wire rsp_take = rsp_valid && !route_empty;",
     "wire rsp_take = rsp_valid;"),
    ("2D: idle with reads still due", "virge_s2d.sv", "assign busy = launch || running || reads_out != '0 ||",
     "assign busy = launch || running ||"),

    # Extended registers and locks (databook 17, 18).
    ("chip ID", "virge_regs.sv", "CHIP_ID = 8'hE1;", "CHIP_ID = 8'hE0;"),
    ("CR38 key", "virge_regs.sv", "(cr[8'h38] & 8'hCC) == 8'h48", "(cr[8'h38] & 8'h0C) == 8'h08"),
    ("CR39 key", "virge_regs.sv", "(cr[8'h39] & 8'hE0) == 8'hA0", "(cr[8'h39] & 8'hC0) == 8'h80"),
    ("strap key takes any CR39 unlock", "virge_regs.sv", "cr[8'h39] == 8'hA5;", "(cr[8'h39] & 8'hE0) == 8'hA0;"),
    ("CR36 bits 1-0 writable", "virge_regs.sv", "{io_wdata[7:2], cr[8'h36][1:0]}", "io_wdata"),
    ("SR09 bit 7 blocks MMIO too", "virge_regs.sv", "io_pio && sr[5'h09][7]", "sr[5'h09][7]"),
    ("SR09 bit 7 ignored", "virge_regs.sv", "io_pio && sr[5'h09][7]", "1'b0 && sr[5'h09][7]"),
    ("SR08 key on 3 bits", "virge_regs.sv", "sr08[3:0] == 4'b0110", "sr08[2:0] == 3'b110"),
    ("no mono port swap", "virge_regs.sv", "&& !misc[0] ?\n", "&& 1'b0 ?\n"),
    ("CRA0-CRBF stored", "virge_regs.sv", "index <= 8'h9F &&", "index <= 8'hBF &&"),
    ("CR51 bank bits", "virge_regs.sv", "{cr[8'h51][3:2], cr[8'h35][3:0]}", "{cr[8'h51][1:0], cr[8'h35][3:0]}"),
    ("CR6A never overrides", "virge_regs.sv", "cr[8'h6A][5:0] != 6'h00 ? cr[8'h6A][5:0]",
     "1'b0 ? cr[8'h6A][5:0]"),
    ("CPU bank ignores CR31 bit 0", "virge_regs.sv", "config_out.cpu_bank = !cr[8'h31][0] ? 6'h00 :",
     "config_out.cpu_bank = 1'b0 ? 6'h00 :"),
    ("CR6A bit 5", "virge_regs.sv", "cr[8'h6A][5:0] != 6'h00 ? cr[8'h6A][5:0]",
     "cr[8'h6A][5:0] != 6'h00 ? {1'b0, cr[8'h6A][4:0]}"),
    ("CR69 never overrides", "virge_regs.sv", "cr[8'h69][3:0] != 4'h0 ? cr[8'h69][3:0] :",
     "1'b0 ? cr[8'h69][3:0] :"),
    ("display start bits 17-16 from CR51", "virge_regs.sv", "{cr[8'h51][1:0], cr[8'h31][5:4]}",
     "{cr[8'h31][5:4], cr[8'h51][1:0]}"),
    ("CR30 lock ignores CR39", "virge_regs.sv", "ext_unlocked || sys_unlocked ? CHIP_ID", "ext_unlocked ? CHIP_ID"),
    ("SR20 and up read FFh", "virge_regs.sv", "else if (sr_index >= 8'h20) io_rdata = 8'h00;", ""),
    ("PCI command keeps all bits", "virge_regs.sv", "cfg_wdata[5:0] & 6'h27", "cfg_wdata[5:0] & 6'h3F"),
    ("latency timer bits 2-0", "virge_regs.sv", "cfg_wdata[15:8] & 8'hF8", "cfg_wdata[15:8]"),
    ("BAR0 write sets CR59 bits 1-0", "virge_regs.sv", "cr[8'h59] <= {cfg_wdata[31:26], cr[8'h59][1:0]};",
     "cr[8'h59] <= cfg_wdata[31:24];"),
    ("ROM BAR byte 2 lane", "virge_regs.sv", "if (cfg_sel[2]) rom_base[7:0]", "if (cfg_sel[3]) rom_base[7:0]"),
    ("streams stride mask", "virge_regs.sv", "5'h12, 5'h16: return 32'h0000_0FFF;", "5'h12, 5'h16: return 32'h0000_1FFF;"),
    ("MPC not reset with the engine", "virge_regs.sv", "if (reset || engine_reset) begin", "if (reset) begin"),
    ("unmatched MMIO register reads 0", "virge_regs.sv", "else mmio_rdata = 32'hFFFF_FFFF;", "else mmio_rdata = 32'h0;"),

    # Status, interrupts, MM850C (databook 15.3, 22).
    ("command FIFO empty never set", "virge_status.sv", "1'b0, 1'b0, command_empty_event,",
     "1'b0, 1'b0, 1'b0,"),
    ("CD and 3DF enables swapped", "virge_status.sv", "{enable[6], enable[5]} <= wdata[13:12];",
     "{enable[5], enable[6]} <= wdata[13:12];"),
    ("IRQ ignores CR32 bit 4", "virge_status.sv", "irq <= !reset && int_enable &&", "irq <= !reset &&"),
    ("MM850C keeps bits 3-2", "virge_status.sv", "advanced <= {wdata[4], 2'b00, wdata[1:0]};",
     "advanced <= wdata[4:0];"),
    ("engine reset never held", "virge_status.sv", "if (wdata[15:14] == 2'b10) engine_hold <= 1'b1;",
     "if (1'b0) engine_hold <= 1'b1;"),
    ("DMA registers ignore byte enables", "virge_status.sv",
     "virge_pkg::merge32(dma[addr[4:2]], wdata, sel)", "wdata"),
    ("status clear ignores the write", "virge_status.sv", "status <= (status & ~clear) | events;",
     "status <= status | events;"),

    # Address decode and the BIU (databook 15).
    ("new MMIO at BAR0", "virge.sv", "page[9:0] == 10'h100", "page[9:0] == 10'h000"),
    ("2 MiB window decodes 4 MiB", "virge.sv", "cfg.cr58[1:0] == 2'd2 ? 6'h1F", "cfg.cr58[1:0] == 2'd2 ? 6'h3F"),
    ("64 KiB window without the bank", "virge.sv", "                            vram_bank = cfg.cpu_bank;\n",
     ""),
    ("bank moves the B8000h window", "virge.sv", "cfg.cr31[3] || !aperture.window_select[1] ? cfg.cpu_bank",
     "1'b1 ? cfg.cpu_bank"),
    ("CR31 bit 3 ignored by the VGA window", "virge.sv", "        if (cfg.cr31[3])\n            vga_hit",
     "        if (1'b0)\n            vga_hit"),
    ("GR6 map 3 at B0000h", "virge.sv", "default: begin vga_hit = page == 16'h000B && host_addr[15];",
     "default: begin vga_hit = page == 16'h000B && !host_addr[15];"),
    ("old MMIO at B0000h", "virge.sv", "(cfg.cr53[5] ? page == 16'h000B && host_addr[15] :",
     "(cfg.cr53[5] ? page == 16'h000B :"),
    ("ROM decodes while disabled", "virge.sv", "cfg.rom_enable && page == cfg.rom_base", "page == cfg.rom_base"),
    ("3Bxh decoded in colour mode", "virge.sv", "(host_addr[15:4] == 12'h03B && !cfg.misc[0])",
     "host_addr[15:4] == 12'h03B"),
    ("no decode guard", "virge.sv", "wire decode_ready = reg_pending == 0;", "wire decode_ready = 1'b1;"),
    ("linear write dropped when the FIFO is full", "virge.sv",
     "                T_LINEAR, T_VGA: begin\n                    host_ready = !cmd_full;",
     "                T_LINEAR, T_VGA: begin\n                    host_ready = 1'b1;"),
    ("I/O lanes high first", "virge.sv",
     "for (int i = 3; i >= 0; i--) if (lanes_left[i]) lane = 2'(i);",
     "for (int i = 0; i < 4; i++) if (lanes_left[i]) lane = 2'(i);"),
    ("S3d free slots off by one", "virge.sv", ".s3d_free(5'd16 - s3d_count)", ".s3d_free(5'd15 - s3d_count)"),
    ("S3d FIFO not reset with the engine", "virge.sv", ".reset(reset || engine_reset)", ".reset(reset)"),

    # S3d register file (databook 19).
    ("AE launch on RDEST ignored", "virge_s3d_regs.sv",
     "r.rdest <= merge(r.rdest, XY_MASK);\n                    launch <= r.cmd[0];",
     "r.rdest <= merge(r.rdest, XY_MASK);\n                    launch <= 1'b0;"),
    ("CMD_SET launches with AE set", "virge_s3d_regs.sv", "launch <= !cmd_next[0];", "launch <= 1'b1;"),
    ("line Y start 12 bits", "virge_s3d_regs.sv", "r.lystart <= merge(r.lystart, 32'h0000_07FF);",
     "r.lystart <= merge(r.lystart, 32'h0000_0FFF);"),
    ("polygon Y count bits 31-28", "virge_s3d_regs.sv", "32'h3000_07FF", "32'hF000_07FF"),
    ("triangle gradient mask", "virge_s3d_regs.sv", "10'h104, 10'h108: return 32'h000F_FFFF;",
     "10'h104, 10'h108: return 32'h00FF_FFFF;"),
    ("3D line endpoints unmasked", "virge_s3d_regs.sv", "10'h16C: return 32'h07FF_07FF;", "10'h16C: return '1;"),
    ("source colour stores 32 bits", "virge_s3d_regs.sv", "r.src_fg <= merge(r.src_fg, COLOR_MASK);",
     "r.src_fg <= merge(r.src_fg, '1);"),
    ("pattern RAM ignores byte enables", "virge_s3d_regs.sv",
     "pattern[woff[7:2]] <= merge(pattern[woff[7:2]], '1);", "pattern[woff[7:2]] <= fifo_head.data;"),
    ("S3d holes read 0", "virge_s3d_regs.sv", "default: rd_data = 32'hFFFF_FFFF;", "default: rd_data = 32'h0;"),

    # CPU path to video memory and the MIU.
    ("read buffer misses CPU writes", "virge_cpu_port.sv",
     "            if (write_accept && rb_valid && rb_line == wr_line)\n"
     "                rb_data <= merge_line(rb_data, wr_line_data, wr_line_sel);\n", ""),
    ("read passes buffered writes", "virge_cpu_port.sv", "READ_FLUSH: if (!wc_valid && !out_valid) begin",
     "READ_FLUSH: if (1'b1) begin"),
    ("no idle flush", "virge_cpu_port.sv", "wc_age == ($bits(wc_age))'(IDLE_FLUSH) ||\n", "1'b0 ||\n"),
    ("issue ignores the stall", "virge_miu.sv", "wire accepted = mem_stb && !mem_stall;", "wire accepted = mem_stb;"),
    ("writes ignore byte enables", "virge_miu.sv", "assign mem_sel = issue_we ? issue_sel : 16'hffff;",
     "assign mem_sel = 16'hffff;"),
    ("response routed to the wrong tag", "virge_miu.sv", "wire tag_we = tag_head[2];", "wire tag_we = 1'b0;"),
    ("FIFO read pointer wraps early", "virge_fifo.sv", "read_ptr == AW'(DEPTH - 1) ? '0",
     "read_ptr == AW'(DEPTH - 2) ? '0"),

    # VGA graphics controller and sequencer on CPU accesses.
    ("chain 4 writes every plane", "virge_vga_mem.sv", "planes &= 4'b0001 << lane;", "planes &= 4'b1111;"),
    ("odd/even planes swapped", "virge_vga_mem.sv", "lane[0] ? 4'b1010 : 4'b0101", "lane[0] ? 4'b0101 : 4'b1010"),
    ("rotate left", "virge_vga_mem.sv", "{host_byte, host_byte} >> config_i.rotate", "{host_byte, host_byte} << config_i.rotate"),
    ("write mode 3 ignores the bit mask", "virge_vga_mem.sv", "config_i.write_mode == 3 ? rotated & config_i.bit_mask",
     "config_i.write_mode == 3 ? rotated"),
    ("write mode 2 from bit 0", "virge_vga_mem.sv", "2: data_byte = {8{host_byte[plane]}};",
     "2: data_byte = {8{host_byte[0]}};"),
    ("ALU OR as AND", "virge_vga_mem.sv", "2: data_byte |= old_byte;", "2: data_byte &= old_byte;"),
    ("ALU XOR as OR", "virge_vga_mem.sv", "3: data_byte ^= old_byte;", "3: data_byte |= old_byte;"),
    ("write mode 1 writes the data", "virge_vga_mem.sv", "config_i.write_mode == 1 ? old_byte :", "1'b0 ? old_byte :"),
    ("set/reset enable ignored", "virge_vga_mem.sv", "0: data_byte = config_i.enable_set_reset[plane] ?",
     "0: data_byte = 1'b0 ?"),
    ("colour don't care ignored", "virge_vga_mem.sv", "if (config_i.color_care[plane])", "if (1'b1)"),
    ("odd/even read ignores the read map", "virge_vga_mem.sv", "{config_i.read_plane[1], 1'(lane)}", "{1'b0, 1'(lane)}"),
    ("reads leave the latches", "virge_vga_mem.sv", "latches <= next_latches;", "latches <= latches;"),
    ("bank in 32 KiB steps", "virge_vga_mem.sv", "m.group = base + {bank, 14'h0};", "m.group = base + {bank, 13'h0};"),
    ("odd/even CPU address not halved", "virge_vga_mem.sv", "odd_even_word ? addr[20:1]", "odd_even_word ? addr[19:0]"),

    # VGA registers.
    ("monitor sense threshold", "virge_vga_regs.sv", "dac_sum < 8'h4E", "dac_sum < 8'h40"),
    ("CR11 protect ignored", "virge_vga_regs.sv", "wire prot = crtc[5'h11][7];", "wire prot = 1'b0;"),
    ("CR35 vertical lock ignored", "virge_vga_regs.sv", "wire lock_v = cfg.cr35[4]", "wire lock_v = 1'b0"),
    ("CR33 DAC lock ignored", "virge_vga_regs.sv", "wire dac_locked = cfg.cr33[4];", "wire dac_locked = 1'b0;"),
    ("CR33 palette lock ignored", "virge_vga_regs.sv", "wire palette_locked = cfg.cr33[6] &&",
     "wire palette_locked = 1'b0 &&"),
    ("DAC read address not ahead", "virge_vga_regs.sv", "dac_entry <= dac[dac_addr - 1'b1];",
     "dac_entry <= dac[dac_addr];"),
    ("3DAh read keeps the flip-flop", "virge_vga_regs.sv", "if (port == 10'h3DA)\n                    attr_data <= 1'b0;",
     "if (1'b0)\n                    attr_data <= 1'b0;"),
    ("retrace interrupt ignores CR11 bit 5", "virge_vga_regs.sv", "irq_pending && !crtc[5'h11][5];", "irq_pending;"),
    ("3C3h ignored", "virge_vga_regs.sv", "assign aperture.ram_enable = misc[1] && subsystem_enable;",
     "assign aperture.ram_enable = misc[1];"),
    ("odd/even read from GR5 bit 3", "virge_vga_regs.sv", "aperture.odd_even_read = graphics[5][4];",
     "aperture.odd_even_read = graphics[5][3];"),
    ("chain 4 from SR04 bit 2", "virge_vga_regs.sv", "aperture.chain4 = sequencer[4][3];",
     "aperture.chain4 = sequencer[4][2];"),

    # Display (scanout).
    ("CR67 Dh as 8 bpp", "virge_display.sv", "4'hD: d.format = FMT_P32;", "4'hD: d.format = FMT_P8;"),
    ("no 256 KiB row wrap", "virge_display.sv", "d.wrap256k = !cfg.cr31[3] && cfg.cr32[6];", "d.wrap256k = 1'b0;"),
    ("fetch ignores the 256 KiB wrap", "virge_display.sv",
     "issue_line = fetch_wrap ? {first_line[17:14], line_sum[13:0]} : line_sum;", "issue_line = line_sum;"),
    ("byte pan ignored", "virge_display.sv", "{18'h0, vga.crtc[8][6:5], 2'b00}", "22'h0"),
    ("pixel pan ignored", "virge_display.sv", "d.pan = vga.attr[19][3:0];", "d.pan = '0;"),
    ("CR51 offset bits ignored", "virge_display.sv", "cfg.cr51[5:4] != 2'b00 ? cfg.cr51[5:4]", "1'b0 ? cfg.cr51[5:4]"),
    ("stream buffer select ignored", "virge_display.sv",
     "d.origin = buffer_control[0] ? primary_fb1[21:0] : primary_fb0[21:0];", "d.origin = primary_fb0[21:0];"),
    ("stream stride doubled", "virge_display.sv", "d.stride = {2'b00, primary_stride[11:0]};",
     "d.stride = {1'b0, primary_stride[11:0], 1'b0};"),
    ("line compare ignored", "virge_display.sv", "if (r.y == d.line_compare) begin", "if (1'b0) begin"),
    ("double scan ignored", "virge_display.sv", "end else if (!d.double_scan || r.y[0]) begin", "end else if (1'b1) begin"),
    ("DAC mask ignored", "virge_display.sv", "d.dac_mask = vga.dac_mask;", "d.dac_mask = 8'hFF;"),
    ("CGA bank 8 KiB groups", "virge_display.sv", "d.cga_1bpp ? 22'h8000 : 22'h4000", "d.cga_1bpp ? 22'h8000 : 22'h2000"),
    ("blink ignored", "virge_display.sv", "d.blink = ar10[3];", "d.blink = 1'b0;"),
    ("line graphics ignored", "virge_display.sv", "d.line_graphics = ar10[2];", "d.line_graphics = 1'b0;"),
    ("row fetch one line short", "virge_display.sv", "11'((fetch_end + 15'd15) >> 4)", "11'(fetch_end >> 4)"),
]


def run(args, index, mutation):
    name, file, before, after = mutation
    work = args.build / "mutate" / f"m{index:02d}"
    shutil.rmtree(work, ignore_errors=True)
    work.mkdir(parents=True)
    for f in RTL:
        text = (ROOT / f).read_text()
        if f == file:
            if text.count(before) != 1:
                return f"{name}: mutation does not apply", False
            text = text.replace(before, after)
        (work / f).write_text(text)
    lib = (args.build / "ref" / "libvirgeref.a").resolve()
    build = subprocess.run(
        [args.verilator, "--cc", "--exe", "--build", "-j", "4", "--top-module", "virge", "--public-flat-rw",
         "--Mdir", str(work / "obj"), "-CFLAGS", f"-O2 -std=c++20 -I{HERE}", "-LDFLAGS", str(lib),
         "-o", "Vvirge_tb", *[str(work / f) for f in RTL], str(HERE / "virge_tb.cpp")],
        capture_output=True, text=True)
    if build.returncode != 0:
        return f"{name}: build failed\n{build.stderr[-2000:]}", False
    env = dict(os.environ, VIRGE_BIOS_DIR=str(ROOT / "bios"))
    for case in RUNS:
        try:
            result = subprocess.run([str(work / "obj" / "Vvirge_tb"), *case], capture_output=True, text=True,
                                    timeout=600, env=env)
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
