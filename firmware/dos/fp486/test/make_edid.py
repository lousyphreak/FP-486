#!/usr/bin/env python3
"""Writes the EDID of an invented HDMI monitor, for the tests of FP486 VIDEO."""

import sys


def detailed(khz, horizontal, vertical, flags):
    (width, h_front, h_sync, h_total), (height, v_front, v_sync, v_total) = horizontal, vertical
    h_blank, v_blank = h_total - width, v_total - height
    return bytes((khz // 10 & 255, khz // 10 >> 8, width & 255, h_blank & 255, width >> 8 << 4 | h_blank >> 8,
                  height & 255, v_blank & 255, height >> 8 << 4 | v_blank >> 8, h_front & 255, h_sync & 255,
                  (v_front & 15) << 4 | v_sync & 15, h_front >> 8 << 6 | h_sync >> 8 << 4 | v_front >> 4 << 2 | v_sync >> 4,
                  0, 0, 0, 0, 0, flags))


def checked(block):
    block = block.ljust(127, b"\0")
    return block + bytes((-sum(block) & 255,))


base = bytes.fromhex("00ffffffffffff00") + bytes(27)
base += bytes((0x21, 0x08, 0))                              # 640x480, 800x600 and 1024x768 at 60 Hz
base += bytes.fromhex("8180") + bytes.fromhex("0101") * 7   # 1280x1024 at 60 Hz
base += detailed(154000, (1920, 48, 32, 2080), (1200, 3, 6, 1235), 0x1a)
base += bytes((0, 0, 0, 0xfc, 0)) + b"TEST\n".ljust(13)
base += detailed(533250, (3840, 48, 32, 4000), (2160, 3, 5, 2222), 0x1a)    # Too fast
base += bytes((0, 0, 0, 0x10, 0)) + bytes(13)
cta = bytes((0x43, 0x90, 0x04, 0x1f)) + bytes((0x67, 0x03, 0x0c, 0x00, 0x10, 0x00, 0x00, 0x21))
cta += bytes((0xe2, 0x00, 0x40))                            # RGB range selectable
with open(sys.argv[1], "wb") as file:
    file.write(checked(base + bytes((1,))) + checked(bytes((2, 3, 4 + len(cta), 0)) + cta))
