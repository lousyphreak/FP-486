#!/usr/bin/env python3
"""Add the bus capture (sim/virge_capture.c) to a full 86Box source tree.

Usage: virge_capture_patch.py <86Box source dir>

The tree is a checkout of the pinned reference commit. The ViRGE's bus
handlers are routed through the capture's wrappers, which log each access
and call the original; video_blit_memtoscreen_monitor() reports each
finished picture. Nothing else changes, so the emulation runs as before.
Each edit must apply exactly once (the regular expressions at least once);
a tree already patched is left alone.
"""

import re
import shutil
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
MARK = "/* virge capture */"

VIRGE_EDITS = [
    # Forward declarations for the port handlers, which pci_write installs
    # before the capture code is included.
    ("static void s3_virge_out(uint16_t addr, uint8_t val, void *priv);\n"
     "static uint8_t s3_virge_in(uint16_t addr, void *priv);\n",
     "static void s3_virge_out(uint16_t addr, uint8_t val, void *priv);\n"
     "static uint8_t s3_virge_in(uint16_t addr, void *priv);\n" +
     MARK + "\nstatic void vcap_io_out(uint16_t addr, uint8_t val, void *priv);\n"
     "static uint8_t vcap_io_in(uint16_t addr, void *priv);\n"),
    # The capture code, once every handler it wraps is defined.
    ("static void *\ns3_virge_init(const device_t *info)\n{\n",
     "#include \"virge_capture.c\"\n\nstatic void *\ns3_virge_init(const device_t *info)\n{\n"),
    # The VGA window: svga's own handlers, also where the card switches the
    # window back from MMIO.
    ("    virge->svga.hwcursor.cur_ysize = 64;\n",
     "    virge->svga.hwcursor.cur_ysize = 64;\n"
     "    vcap_virge         = virge;\n"
     "    virge->svga.read   = vcap_vga_read;\n"
     "    virge->svga.readw  = vcap_vga_readw;\n"
     "    virge->svga.readl  = vcap_vga_readl;\n"
     "    virge->svga.write  = vcap_vga_write;\n"
     "    virge->svga.writew = vcap_vga_writew;\n"
     "    virge->svga.writel = vcap_vga_writel;\n"
     "    mem_mapping_set_handler(&virge->svga.mapping, vcap_vga_read, vcap_vga_readw, vcap_vga_readl,\n"
     "                            vcap_vga_write, vcap_vga_writew, vcap_vga_writel);\n"),
    ("    mem_mapping_add(&virge->linear_mapping, 0, 0,\n"
     "                    svga_read_linear,\n"
     "                    svga_readw_linear,\n"
     "                    svga_readl_linear,\n"
     "                    svga_write_linear,\n"
     "                    svga_writew_linear,\n"
     "                    svga_writel_linear,\n",
     "    mem_mapping_add(&virge->linear_mapping, 0, 0,\n"
     "                    vcap_lin_read,\n"
     "                    vcap_lin_readw,\n"
     "                    vcap_lin_readl,\n"
     "                    vcap_lin_write,\n"
     "                    vcap_lin_writew,\n"
     "                    vcap_lin_writel,\n"),
    ("    mem_mapping_set_write_l_run(&virge->mmio_mapping, s3_virge_mmio_write_l_run);\n"
     "    mem_mapping_set_write_l_run(&virge->new_mmio_mapping, s3_virge_mmio_write_l_run);\n",
     "    mem_mapping_set_write_l_run(&virge->mmio_mapping, vcap_mmio_write_l_run);\n"
     "    mem_mapping_set_write_l_run(&virge->new_mmio_mapping, vcap_mmio_write_l_run);\n"),
]

VIRGE_PATTERNS = [
    # Both MMIO windows.
    (r"(mem_mapping_add\(&virge->(?:new_)?mmio_mapping, 0, 0,\s*)"
     r"s3_virge_mmio_read,(\s*)s3_virge_mmio_read_w,(\s*)s3_virge_mmio_read_l,(\s*)"
     r"s3_virge_mmio_write,(\s*)s3_virge_mmio_write_w,(\s*)s3_virge_mmio_write_l,",
     r"\1vcap_mmio_read,\2vcap_mmio_readw,\3vcap_mmio_readl,\4"
     r"vcap_mmio_write,\5vcap_mmio_writew,\6vcap_mmio_writel,", 2),
    # Every port handler installed or removed (they must match to remove).
    (r"s3_virge_in, NULL, NULL,(\s*)s3_virge_out, NULL, NULL",
     r"vcap_io_in, NULL, NULL,\1vcap_io_out, NULL, NULL", 7),
    (r"s3_virge_pci_read, s3_virge_pci_write", "vcap_pci_read, vcap_pci_write", 2),
]

VIDEO_EDITS = [
    ("void\nvideo_blit_memtoscreen_monitor(int x, int y, int w, int h, int monitor_index)\n{\n",
     MARK + "\nextern void virge_capture_frame(int x, int y, int w, int h, int monitor_index);\n\n"
     "void\nvideo_blit_memtoscreen_monitor(int x, int y, int w, int h, int monitor_index)\n{\n"
     "    virge_capture_frame(x, y, w, h, monitor_index);\n"),
]

# The automation's screen reads (wait text) are not the guest's: the
# capture leaves them out.
AUTOMATION_EDITS = [
    ("static uint8_t\npeek_phys(uint32_t addr)\n{\n    int     saved = cycles;\n"
     "    uint8_t val   = mem_readb_phys(addr);\n",
     MARK + "\nextern int virge_capture_paused;\n\n"
     "static uint8_t\npeek_phys(uint32_t addr)\n{\n    int     saved = cycles;\n"
     "    virge_capture_paused++;\n"
     "    uint8_t val   = mem_readb_phys(addr);\n"
     "    virge_capture_paused--;\n"),
]


def apply(path, edits, patterns=()):
    text = path.read_text()
    if MARK in text:
        return False
    for before, after in edits:
        n = text.count(before)
        if n != 1:
            sys.exit(f"{path.name}: edit matches {n} times:\n{before[:200]}")
        text = text.replace(before, after)
    for pattern, repl, at_least in patterns:
        text, n = re.subn(pattern, repl, text)
        if n < at_least:
            sys.exit(f"{path.name}: pattern matched {n} times, expected {at_least}:\n{pattern}")
    path.write_text(text)
    return True


def main():
    video = Path(sys.argv[1]) / "src" / "video"
    shutil.copy(HERE / "virge_capture.c", video / "virge_capture.c")
    a = apply(video / "vid_s3_virge.c", VIRGE_EDITS, VIRGE_PATTERNS)
    b = apply(video / "video.c", VIDEO_EDITS)
    c = apply(video.parent / "automation.c", AUTOMATION_EDITS)
    print("patched" if a or b or c else "already patched")


if __name__ == "__main__":
    main()
