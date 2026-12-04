#!/usr/bin/env python3
"""Prepare 86Box's vid_s3_virge.c as the reference for virge_tb.cpp.

The source is fetched at a pinned commit and checked by SHA-256 before this
runs. Each edit must apply exactly once.

Hooks change only how the reference runs: its FIFO thread becomes a direct
call, so every queued S3d write has taken effect when the access returns.

The other edits make the reference follow the ViRGE databook (DB019-B) where
86Box takes a shortcut. Each one names the databook section. They are the
register-level part of the deviation list at the top of virge_tb.cpp.
"""

import sys
from pathlib import Path

EDITS = [
    # Hook: run the FIFO thread's loop body directly instead of waking it.
    ("static __inline void\nwake_fifo_thread(virge_t *virge)\n{\n"
     "    /* Wake up FIFO thread if moving from idle */\n"
     "    thread_set_event(virge->wake_fifo_thread);\n}",
     "static void fifo_thread(void *param);\nstatic int tb_fifo_draining;\n\n"
     "/* Databook 17-1, 15.1: with SR09 bit 7 set and MMIO enabled, port accesses\n"
     "   to the extended registers are ignored. virge_ref_env.c sets\n"
     "   tb_pio_access around port accesses. */\n"
     "extern int tb_pio_access;\n"
     "#define TB_PIO_BLOCKED(svga) (tb_pio_access && ((svga)->seqregs[0x09] & 0x80) && \\\n"
     "                              ((svga)->crtc[0x53] & 0x18))\n\n"
     "static __inline void\nwake_fifo_thread(virge_t *virge)\n{\n"
     "    fifo_thread(virge);\n}"),
    ("    while (virge->fifo_thread_run) {\n"
     "        thread_set_event(virge->fifo_not_full_event);\n"
     "        thread_wait_event(virge->wake_fifo_thread, -1);\n"
     "        thread_reset_event(virge->wake_fifo_thread);\n"
     "        virge->virge_busy = 1;\n",
     "    if (!tb_fifo_draining) {\n"
     "        tb_fifo_draining = 1;\n"
     "        virge->virge_busy = 1;\n"),
    ("        virge->irq_pending++;\n    }\n}\n",
     "        virge->irq_pending++;\n        tb_fifo_draining = 0;\n    }\n}\n"),

    # Databook 17-1: SR08 is an 8-bit register, and SR09-SR1C are written
    # only while SR08 holds xxxx0110b. The chip has no sequencer registers
    # above SR1F; they read as 0.
    ("        case 0x3c5:\n            if (svga->seqaddr >= 0x10) {",
     "        case 0x3c5:\n"
     "            if ((svga->seqaddr >= 0x08) && TB_PIO_BLOCKED(svga))\n"
     "                return;\n"
     "            if (svga->seqaddr == 0x08) {\n"
     "                svga->seqregs[0x08] = val;\n"
     "                return;\n"
     "            }\n"
     "            if ((svga->seqaddr >= 0x09) &&\n"
     "                ((svga->seqaddr >= 0x20) || ((svga->seqregs[0x08] & 0x0f) != 0x06)))\n"
     "                return;\n"
     "            if (svga->seqaddr >= 0x10) {"),
    ("            if (svga->seqaddr >= 8)\n                ret = svga->seqregs[svga->seqaddr];",
     "            if ((svga->seqaddr >= 0x08) && TB_PIO_BLOCKED(svga))\n                ret = 0xff;\n"
     "            else if (svga->seqaddr >= 0x20)\n                ret = 0x00;\n"
     "            else if (svga->seqaddr >= 8)\n                ret = svga->seqregs[svga->seqaddr];"),

    ("        case 0x3d5:\n            if ((svga->crtcreg < 7) && (svga->crtc[0x11] & 0x80))",
     "        case 0x3d5:\n"
     "            if ((svga->crtcreg >= 0x19) && TB_PIO_BLOCKED(svga))\n"
     "                return;\n"
     "            if ((svga->crtcreg < 7) && (svga->crtc[0x11] & 0x80))"),

    # Databook 18-7, 18-8, 18-26, 18-29: CR36 bits 7-2, CR37, CR68 and CR6F
    # are written only after A5h is written to CR39 (CR37 does not use the
    # CR38 key). CR36 bits 1-0 are read-only. CR2D-CR30 are read-only, and
    # there are no registers from CRA0 up.
    ("            if ((svga->crtcreg >= 0x20) && (svga->crtcreg < 0x40) &&\n"
     "                (svga->crtcreg != 0x36) && (svga->crtcreg != 0x38) &&\n"
     "                (svga->crtcreg != 0x39) && ((svga->crtc[0x38] & 0xcc) != 0x48))\n"
     "                return;\n"
     "            if ((svga->crtcreg >= 0x40) && ((svga->crtc[0x39] & 0xe0) != 0xa0))\n"
     "                return;\n"
     "            if ((svga->crtcreg == 0x36) && (svga->crtc[0x39] != 0xa5))\n"
     "                return;\n",
     "            if ((svga->crtcreg >= 0xa0) || ((svga->crtcreg >= 0x2d) && (svga->crtcreg <= 0x30)))\n"
     "                return;\n"
     "            if ((svga->crtcreg == 0x36) || (svga->crtcreg == 0x37) ||\n"
     "                (svga->crtcreg == 0x68) || (svga->crtcreg == 0x6f)) {\n"
     "                if (svga->crtc[0x39] != 0xa5)\n"
     "                    return;\n"
     "                if (svga->crtcreg == 0x36)\n"
     "                    val = (val & 0xfc) | (svga->crtc[0x36] & 0x03);\n"
     "            } else if ((svga->crtcreg >= 0x20) && (svga->crtcreg < 0x40) &&\n"
     "                       (svga->crtcreg != 0x38) && (svga->crtcreg != 0x39) &&\n"
     "                       ((svga->crtc[0x38] & 0xcc) != 0x48))\n"
     "                return;\n"
     "            else if ((svga->crtcreg >= 0x40) && ((svga->crtc[0x39] & 0xe0) != 0xa0))\n"
     "                return;\n"),
    ("        case 0x3d5:\n            switch (svga->crtcreg) {\n                case 0x2d:",
     "        case 0x3d5:\n"
     "            if ((svga->crtcreg >= 0x19) && TB_PIO_BLOCKED(svga)) {\n"
     "                ret = 0xff;\n"
     "                break;\n"
     "            }\n"
     "            if (svga->crtcreg >= 0xa0) {\n"
     "                ret = 0x00;\n"
     "                break;\n"
     "            }\n"
     "            switch (svga->crtcreg) {\n                case 0x2d:"),

    # Databook 18-4: CR33 bit 2 is a reserved read/write bit like the others;
    # 86Box forces it to 1 on reads.
    ("                    ret = (svga->crtc[0x33] | 0x04);",
     "                    ret = svga->crtc[0x33];"),

    # Databook 18-22: CR5C, the general output port, reads back as written.
    # 86Box returns board-specific inputs in the low bits.
    ("                    ret = svga->crtc[svga->crtcreg] & 0xa0;\n",
     "                    ret = svga->crtc[svga->crtcreg];\n                    break;\n"),

    # Databook 18-1, 18-2, 18-6, 18-16, 18-27, 18-28: CR31, CR35, CR51, CR69
    # and CR6A are separate registers. CR6A bits 5-0, when non-zero, replace
    # CR35 bits 3-0 and CR51 bits 3-2 as the CPU base address, which CR31
    # bit 0 enables. CR69 bits 3-0, when non-zero, replace CR31 bits 5-4 and
    # CR51 bits 1-0 as display start bits 19-16. 86Box aliases all of them
    # to two variables that the last write sets, and ignores CR31 bit 0.
    ("static void s3_virge_recalctimings(svga_t *svga);\n",
     "static void s3_virge_recalctimings(svga_t *svga);\n"
     "static void s3_virge_updatemapping(virge_t *virge);\n\n"
     "static void\ntb_virge_extended_bases(virge_t *virge)\n{\n"
     "    svga_t *svga = &virge->svga;\n\n"
     "    if (svga->crtc[0x69] & 0x0f)\n"
     "        virge->ma_ext = svga->crtc[0x69] & 0x0f;\n"
     "    else\n"
     "        virge->ma_ext = ((svga->crtc[0x31] >> 4) & 3) | ((svga->crtc[0x51] & 3) << 2);\n"
     "    if (!(svga->crtc[0x31] & 0x01))\n"
     "        virge->bank = 0;\n"
     "    else if (svga->crtc[0x6a] & 0x3f)\n"
     "        virge->bank = svga->crtc[0x6a] & 0x3f;\n"
     "    else\n"
     "        virge->bank = (svga->crtc[0x35] & 0x0f) | ((svga->crtc[0x51] & 0x0c) << 2);\n"
     "    if (svga->chain4)\n"
     "        svga->write_bank = svga->read_bank = virge->bank << 16;\n"
     "    else\n"
     "        svga->write_bank = svga->read_bank = virge->bank << 14;\n"
     "    s3_virge_updatemapping(virge);\n"
     "}\n"),
    ("                case 0x31:\n"
     "                    virge->ma_ext = (virge->ma_ext & 0x1c) | ((val & 0x30) >> 4);\n"
     "                    break;\n",
     "                case 0x31:\n"
     "                    tb_virge_extended_bases(virge);\n"
     "                    break;\n"),
    ("                case 0x69:\n"
     "                    virge->ma_ext = val & 0x1f;\n"
     "                    break;\n\n"
     "                case 0x35:\n"
     "                    virge->bank = (virge->bank & 0x70) | (val & 0xf);\n"
     "                    if (svga->chain4)\n"
     "                        svga->write_bank = svga->read_bank = virge->bank << 16;\n"
     "                    else\n"
     "                        svga->write_bank = svga->read_bank = virge->bank << 14;\n"
     "                    break;\n"
     "                case 0x51:\n"
     "                    virge->bank = (virge->bank & 0x4f) | ((val & 0xc) << 2);\n"
     "                    if (svga->chain4)\n"
     "                        svga->write_bank = svga->read_bank = virge->bank << 16;\n"
     "                    else\n"
     "                        svga->write_bank = svga->read_bank = virge->bank << 14;\n"
     "                    virge->ma_ext = (virge->ma_ext & ~0xc) | ((val & 3) << 2);\n"
     "                    break;\n"
     "                case 0x6a:\n"
     "                    virge->bank = val;\n"
     "                    if (svga->chain4)\n"
     "                        svga->write_bank = svga->read_bank = virge->bank << 16;\n"
     "                    else\n"
     "                        svga->write_bank = svga->read_bank = virge->bank << 14;\n"
     "                    break;\n",
     "                case 0x69:\n"
     "                case 0x35:\n"
     "                case 0x51:\n"
     "                case 0x6a:\n"
     "                    tb_virge_extended_bases(virge);\n"
     "                    break;\n"),
    ("                    ret = (svga->crtc[0x31] & 0xcf) | ((virge->ma_ext & 3) << 4);",
     "                    ret = svga->crtc[0x31];"),
    ("                    ret = (svga->crtc[0x35] & 0xf0) | (virge->bank & 0xf);",
     "                    ret = svga->crtc[0x35];"),
    ("                    ret = (svga->crtc[0x51] & 0xf0) | ((virge->bank >> 2) & 0xc) | ((virge->ma_ext >> 2) & 3);",
     "                    ret = svga->crtc[0x51];"),
    ("                    ret = virge->ma_ext;\n",
     "                    ret = svga->crtc[0x69] & 0x0f;\n"),
    ("                    ret = virge->bank;\n                    break;\n\n                case 0xaa:",
     "                    ret = svga->crtc[0x6a] & 0x3f;\n                    break;\n\n                case 0xaa:"),

    # Databook 18-2 (CR13), 18-16 (CR51): the offset counts 8-byte units in
    # every colour mode. 86Box scales it by 3/4 at 24 bpp on the ViRGE and
    # DX, marked as a hack; drivers (XFree86 s3virge, Haiku) program
    # bytes per row / 8.
    ("                        svga->rowoffset = (svga->rowoffset * 3) >> 2; /*Hack*/\n",
     ""),

    # Databook 16, 18-4, 18-6: CR11 bit 7 protects CR00-CR07 except CR07
    # bit 4 (and bits 1 and 6 too when CR33 bit 1 is set); CR35 bit 4 locks
    # the vertical timing (CR06, CR07 except bits 1, 4 and 6, CR09 bit 5,
    # CR10, CR11 bits 3-0, CR15, CR16) and bit 5 the horizontal timing
    # (CR00-CR05, CR17 bit 2). 86Box has only the CR11 protection.
    ("            if ((svga->crtcreg < 7) && (svga->crtc[0x11] & 0x80))\n"
     "                return;\n"
     "            if ((svga->crtcreg == 7) && (svga->crtc[0x11] & 0x80))\n"
     "                val = (svga->crtc[7] & ~0x10) | (val & 0x10);\n",
     "            if (svga->crtcreg <= 0x18) {\n"
     "                int     prot   = svga->crtc[0x11] & 0x80;\n"
     "                int     lock_v = svga->crtc[0x35] & 0x10;\n"
     "                int     lock_h = svga->crtc[0x35] & 0x20;\n"
     "                uint8_t mask   = 0xff;\n"
     "                switch (svga->crtcreg) {\n"
     "                    case 0x00: case 0x01: case 0x02: case 0x03: case 0x04: case 0x05:\n"
     "                        if (prot || lock_h) mask = 0x00;\n"
     "                        break;\n"
     "                    case 0x06:\n"
     "                        if (prot || lock_v) mask = 0x00;\n"
     "                        break;\n"
     "                    case 0x07:\n"
     "                        if (prot) mask &= (svga->crtc[0x33] & 0x02) ? 0x52 : 0x10;\n"
     "                        if (lock_v) mask &= 0x52;\n"
     "                        break;\n"
     "                    case 0x09:\n"
     "                        if (lock_v) mask = 0xdf;\n"
     "                        break;\n"
     "                    case 0x10: case 0x15: case 0x16:\n"
     "                        if (lock_v) mask = 0x00;\n"
     "                        break;\n"
     "                    case 0x11:\n"
     "                        if (lock_v) mask = 0xf0;\n"
     "                        break;\n"
     "                    case 0x17:\n"
     "                        if (lock_h) mask = 0xfb;\n"
     "                        break;\n"
     "                    default:\n"
     "                        break;\n"
     "                }\n"
     "                val = (svga->crtc[svga->crtcreg] & ~mask) | (val & mask);\n"
     "            }\n"),
    # Databook 18-4: CR33 bit 4 locks the DAC ports (3C6h-3C9h) and bit 6
    # the palette and overscan registers (AR00-AR0F, AR11). 86Box has
    # neither.
    ("        case 0x3d4:\n            svga->crtcreg = val;\n            return;\n",
     "        case 0x3c0:\n"
     "        case 0x3c1:\n"
     "            if (svga->attrff && (svga->crtc[0x33] & 0x40) &&\n"
     "                (((svga->attraddr & 0x1f) < 0x10) || ((svga->attraddr & 0x1f) == 0x11))) {\n"
     "                svga->attrff ^= 1;\n"
     "                return;\n"
     "            }\n"
     "            break;\n"
     "        case 0x3c6:\n"
     "        case 0x3c7:\n"
     "        case 0x3c8:\n"
     "        case 0x3c9:\n"
     "            if (svga->crtc[0x33] & 0x10)\n"
     "                return;\n"
     "            break;\n"
     "        case 0x3d4:\n            svga->crtcreg = val;\n            return;\n"),

    # Databook 18-2: CR31 bit 3 (enhanced memory mapping) fixes the VGA
    # window at 64 KiB at A0000h whatever GR6 says. 86Box applies it only
    # when a CR53 or CR58-CR5A write remaps, and a GR6 write undoes it.
    ("    svga_out(addr, val, svga);\n}\n",
     "    svga_out(addr, val, svga);\n"
     "    if ((addr == 0x3cf) && (svga->gdcaddr == 6))\n"
     "        s3_virge_updatemapping(virge);\n}\n"),

    # Databook 19.3, CMD_SET bit 9: transparency applies only to image
    # transfers (bit 7), and for colour data only at 8 and 16 bpp, where the
    # pixel is compared. 86Box also compares screen sources and 24 bpp
    # colour, and compares the whole rest of the image doubleword, so a key
    # matches only in a doubleword's last pixel.
    ("                        READ(src_addr, source);\n"
     "                        if ((virge->s3d.cmd_set & CMD_SET_TP) && (source == src_fg_clr))\n"
     "                            update = 0;\n",
     "                        READ(src_addr, source);\n"),
    ("                        if ((virge->s3d.cmd_set & CMD_SET_TP) && (source == src_fg_clr))\n"
     "                            update = 0;\n"
     "                        break;\n"
     "                    case CMD_SET_IDS | CMD_SET_MS:",
     "                        if ((virge->s3d.cmd_set & CMD_SET_TP) && (bpp != 2) &&\n"
     "                            ((source & (bpp ? 0xffff : 0xff)) == src_fg_clr))\n"
     "                            update = 0;\n"
     "                        break;\n"
     "                    case CMD_SET_IDS | CMD_SET_MS:"),

    # Databook 19.3, CMD_SET bits 11-10 (ITA): at the end of a line the
    # rest of the doubleword is aligned and the next line starts with what
    # is left, even when that is less than a pixel. 86Box drops bits a
    # colour pixel left over, and treats fewer bits than a pixel after the
    # alignment as a whole pixel.
    ("                        case CMD_SET_IDS:\n"
     "                            cpu_dat >>= (count - (count & count_mask));\n"
     "                            count &= count_mask;\n"
     "                            virge->s3d.data_left_count = 0;\n"
     "                            break;\n",
     "                        case CMD_SET_IDS:\n"
     "                            if (virge->s3d.data_left_count) {\n"
     "                                cpu_dat                    = virge->s3d.data_left;\n"
     "                                count                      = virge->s3d.data_left_count;\n"
     "                                virge->s3d.data_left_count = 0;\n"
     "                            }\n"
     "                            cpu_dat >>= (count - (count & count_mask));\n"
     "                            count &= count_mask;\n"
     "                            if (count && (count < cpu_dat_shift)) {\n"
     "                                virge->s3d.data_left       = cpu_dat;\n"
     "                                virge->s3d.data_left_count = count;\n"
     "                                count                      = 0;\n"
     "                            }\n"
     "                            break;\n"),

    # Databook 19.3, CMD_SET bits 13-12 (FDO): the first doubleword of an
    # image transfer starts FDO bytes in. 86Box ignores the field.
    ("                virge->s3d.data_left_count = 0;\n\n"
     "                if (virge->s3d.cmd_set & CMD_SET_IDS)\n"
     "                    return;\n",
     "                virge->s3d.data_left_count = 0;\n"
     "                tb_fdo = (virge->s3d.cmd_set >> 12) & 3;\n\n"
     "                if (virge->s3d.cmd_set & CMD_SET_IDS)\n"
     "                    return;\n"),
    ("            if (!virge->s3d.h)\n"
     "                return;\n"
     "            while (count) {\n",
     "            if (!virge->s3d.h)\n"
     "                return;\n"
     "            if (tb_fdo && (count > 0)) {\n"
     "                if (virge->s3d.cmd_set & CMD_SET_MS)\n"
     "                    cpu_dat <<= tb_fdo * 8;\n"
     "                else\n"
     "                    cpu_dat >>= tb_fdo * 8;\n"
     "                count -= tb_fdo * 8;\n"
     "                tb_fdo = 0;\n"
     "                if (!(virge->s3d.cmd_set & CMD_SET_MS) && (count < cpu_dat_shift)) {\n"
     "                    virge->s3d.data_left       = cpu_dat;\n"
     "                    virge->s3d.data_left_count = count;\n"
     "                    count                      = 0;\n"
     "                }\n"
     "            }\n"
     "            while (count) {\n"),
    ("static void\ns3_virge_bitblt(virge_t *virge, int count, uint32_t cpu_dat)\n{",
     "static int tb_fdo;\n\nstatic void\ns3_virge_bitblt(virge_t *virge, int count, uint32_t cpu_dat)\n{"),

    # Databook 19.3, CMD_SET bit 5 (DE): with it clear the command runs but
    # draws nothing. 86Box does not implement the bit.
    ("#define WRITE(addr, val)                                                         \\\n"
     "    do {                                                                         \\\n"
     "        switch (bpp) {",
     "#define WRITE(addr, val)                                                         \\\n"
     "    do {                                                                         \\\n"
     "        if (virge->s3d.cmd_set & (1 << 5)) switch (bpp) {"),
    ("    if ((virge->s3d.cmd_set & (CMD_SET_IDS | CMD_SET_TP)) || (virge->s3d.rop != 0xcc)",
     "    if ((virge->s3d.cmd_set & (CMD_SET_IDS | CMD_SET_TP)) || !(virge->s3d.cmd_set & (1 << 5)) ||\n"
     "        (virge->s3d.rop != 0xcc)"),

    # Databook 19.3, CMD_SET bits 24-17: rectangle fill, line and polygon
    # force the pattern to PAT_FG_CLR. 86Box's polygon uses the pattern.
    ("                        source = pattern = pattern_data[(y & 7) * 8 + (x & 7)];\n",
     "                        source = pattern = virge->s3d.pat_fg_clr;\n"),

    # PCI 2.1: the DX has no capability list (status bit 4 clear, no
    # capabilities pointer), so nothing is decoded above the header. 86Box
    # answers its AGP and power-management capability bytes for every ViRGE.
    ("    uint8_t        ret   = 0;\n\n    switch (addr) {\n        case 0x00:\n            ret = 0x33;",
     "    uint8_t        ret   = 0;\n\n    if (addr >= 0x40)\n        return 0;\n\n"
     "    switch (addr) {\n        case 0x00:\n            ret = 0x33;"),

    # Hook: 3D commands are drawn by the testbench's databook model
    # (virge_s3d_model.c). 86Box's renderer, whose threads do not run here,
    # draws only for the cross-check (virge_s3d_xcheck.c), at once and in
    # one lane.
    ("static void\nqueue_triangle(virge_t *virge)\n{\n",
     "int tb_s3d_86box;\n\nstatic void\nqueue_triangle(virge_t *virge)\n{\n"
     "    if (tb_s3d_86box)\n        s3_virge_triangle(virge, &virge->s3d_tri, 0, 1);\n"
     "    if (virge)\n        return;\n"),

    # Databook 18-14: the cursor position is registered by the write to
    # CR48 (HWGC ORG Y (H)), so a move takes effect whole.
    ("                    svga->hwcursor.x    = ((svga->crtc[0x46] << 8) | svga->crtc[0x47]) & 0x7ff;\n"
     "                    svga->hwcursor.y    = ((svga->crtc[0x48] << 8) | svga->crtc[0x49]) & 0x7ff;\n",
     "                    if (svga->crtcreg == 0x48) {\n"
     "                        svga->hwcursor.x = ((svga->crtc[0x46] << 8) | svga->crtc[0x47]) & 0x7ff;\n"
     "                        svga->hwcursor.y = ((svga->crtc[0x48] << 8) | svga->crtc[0x49]) & 0x7ff;\n"
     "                    }\n"),
    # Databook 15.5 and 18-13: the cursor shows in the enhanced modes only
    # (and over the primary stream), never in a VGA-compatible mode.
    ("    uint32_t vram_mask = virge->vram_mask;\n\n    if (svga->interlace && svga->hwcursor_oddeven)\n"
     "        svga->hwcursor_latch.addr += 16;\n\n    switch (svga->bpp) {",
     "    uint32_t vram_mask = virge->vram_mask;\n\n"
     "    if (((svga->crtc[0x67] & 0x0c) != 0x0c) &&\n"
     "        (!((svga->gdcreg[6] & 1) || (svga->attrregs[0x10] & 1)) || !(svga->gdcreg[5] & 0x40) ||\n"
     "         !(svga->crtc[0x3a] & 0x10)))\n"
     "        return;\n\n"
     "    if (svga->interlace && svga->hwcursor_oddeven)\n"
     "        svga->hwcursor_latch.addr += 16;\n\n    switch (svga->bpp) {"),
]


def main():
    source, target = Path(sys.argv[1]), Path(sys.argv[2])
    text = source.read_text()
    for before, after in EDITS:
        if text.count(before) != 1:
            sys.exit(f"{source}: edit does not apply once: {before[:70]!r}")
        text = text.replace(before, after)
    target.write_text(text)


if __name__ == "__main__":
    main()
