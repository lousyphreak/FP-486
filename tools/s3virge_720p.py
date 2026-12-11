#!/usr/bin/env python3
"""Make S3's Windows 3.1 ViRGE driver (S3VIRGE.DRV 1.05.09) show 1280x720.

    tools/s3virge_720p.py S3VIRGE.DRV S3V720.DRV

The board's HDMI picture is 1280x720, and the ViRGE core shows a mode of that
size pixel for pixel. Neither the driver nor the video BIOS has one, so the
patched driver's 1280x1024 becomes 1280x720: it sets the BIOS's 1280x1024
mode as before, then has the CRTC show 720 lines of it, not interlaced. The
timing is HDMI's whatever the mode, so nothing else in it matters.

In SYSTEM.INI: display.drv=s3v720.drv under [boot], screen-size=1280 under
[display]. Every other size works as it did.
"""
import hashlib
import sys

ORIGINAL = "507f8dd3029387443d5dfc6f7b6eb57366ba942042f387d0c24608a15ac1969e"
SEG1, SEG5 = 0xFC0, 0xB4E0  # the NE segments' file offsets


def patch(d, at, new):
    new = bytes.fromhex(new)
    d[at:at + len(new)] = new


def main():
    if len(sys.argv) != 3:
        sys.exit(__doc__)
    d = bytearray(open(sys.argv[1], "rb").read())
    if hashlib.sha256(d).hexdigest() != ORIGINAL:
        sys.exit(f"{sys.argv[1]}: not the S3VIRGE.DRV 1.05.09 this patch is for")

    # 1280's GDIINFO: height in pixels and in millimetres (the mapping mode
    # extents are ratios, the same for both), and the driver's own height.
    patch(d, SEG5 + 0x117F, "c7450ad002")
    patch(d, SEG5 + 0x11AD, "c74506bf00")
    patch(d, SEG5 + 0x121C, "c706d60cd002")

    # The primary stream's window for 1280 (MM81F4), at each colour depth.
    old = bytes.fromhex("66b80004ff04")
    at = d.find(old, SEG1, SEG1 + 0x75A6)
    assert at >= 0
    while at >= 0:
        patch(d, at, "66b8d002ff04")
        at = d.find(old, at, SEG1 + 0x75A6)

    # Each mode set (4F02h), at the start and when Windows gets the screen back
    # from a DOS box, ends in a routine that moves the picture on the monitor
    # (MCENTER= in SYSTEM.INI). The board has nothing to move; here the routine
    # sets the 720 lines. It keeps clear of the loader's fixup at seg5:15E9.
    patch(d, SEG5 + 0x15C4, "eb28")   # jmp 15EE
    patch(d, SEG5 + 0x15EE,
          "813ed40c0005"  # cmp word [width], 1280
          "7528"          # jne to the ret
          "bad403"        # mov dx, 3D4h
          "b83848" "ef"   # unlock the S3 registers
          "b839a5" "ef"
          "e82f02"        # call the driver's CR11 unlock (seg5:1833)
          "b812cf" "ef"   # CR12 = CFh: 719 bits 7-0
          "b007" "ee"     # CR7: bit 6 (719 bit 9) set, bit 1 (bit 8) clear
          "42" "ec"
          "24fd" "0c40"
          "ee" "4a"
          "b042" "ee"     # CR42: the BIOS's mode is interlaced, this is not
          "42" "ec"
          "24df"
          "ee"
          "e82502"        # call the driver's CR11 lock (seg5:1843)
          "c3")
    open(sys.argv[2], "wb").write(d)


main()
