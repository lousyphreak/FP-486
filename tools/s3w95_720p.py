#!/usr/bin/env python3
"""Make a Windows 95 driver floppy that adds 1280x720 to the S3 ViRGE/DX.

    tools/s3w95_720p.py DRIVERS/S3W9X FP486W95.IMG

Takes S3's Windows 95 driver (S3_3.DRV 3.42.02 and the files around it) and
writes a 1.44 MB floppy image with
  - the driver, patched to have a 1280x720 mode at 256 and 65536 colours,
  - FP486MON.INF, a monitor for the board's HDMI output.
In Windows: Display Properties, Settings, Advanced Properties, then Change and
Have Disk (A:\\) on both the Adapter and the Monitor page.

The board's HDMI picture is 1280x720, and the ViRGE core shows a mode of that
size pixel for pixel. The driver has a slot for 1024x600 that its INF never
lists; that becomes 1280x720. It sets the video BIOS's 1280x1024 mode, then
has the CRTC show 720 lines of it, not interlaced. The timing is HDMI's
whatever the mode, so nothing else in it matters. The other sizes, 1280x1024
among them, work as they did. Needs mtools.
"""
import hashlib
import os
import struct
import subprocess
import sys
import tempfile

ORIGINAL = "cf993cb5c4f0560b66e255f51f894e9a559425ae8c8da7be98a2867e55c31887"
SEG3, SEG6 = 0x11F40, 0x1B240  # the NE segments' file offsets

MONITOR_INF = """\
; The FP-486's HDMI output, as a Windows 95 monitor.

[Version]
Signature="$CHICAGO$"
Class=Monitor
Provider=%Mfg%

[Manufacturer]
%Mfg%=Models

[Models]
%Hdmi%=FP486HDMI, Monitor\\FP486HDMI

[FP486HDMI]
DelReg=OldReg
AddReg=HDMI.AddReg

[OldReg]
HKR,MODES
HKR,,MaxResolution
HKR,,DPMS

[HDMI.AddReg]
HKR,,MaxResolution,,"1280,1024"
HKR,"MODES\\640,480",Mode1,,"31.0-38.0,60.0,-,-"
HKR,"MODES\\800,600",Mode1,,"31.0-38.0,60.0,+,+"
HKR,"MODES\\1024,768",Mode1,,"31.0-49.0,60.0,-,-"
HKR,"MODES\\1280,720",Mode1,,"31.0-45.0,60.0,+,+"
HKR,"MODES\\1280,1024",Mode1,,"31.0-64.0,60.0,+,+"

[Strings]
Mfg="FP-486"
Hdmi="FP-486 HDMI (1280x720)"
"""


def patch(d, at, old, new):
    old, new = bytes.fromhex(old), bytes.fromhex(new)
    assert len(old) == len(new) and d[at:at + len(old)] == old, hex(at)
    d[at:at + len(new)] = new


def patch_driver(d):
    # The slot's size: where the driver finds a size's slot, and the slot's
    # own entry in the size table.
    patch(d, SEG3 + 0x0AC4, "6681fe58020004", "6681fed0020005")
    patch(d, SEG6 + 0x00D6, "00045802", "0005d002")
    # What it tells Windows of itself (GDIINFO): 1280x1024's, with 720 for the
    # height, in pixels and in millimetres.
    gdi = struct.unpack("<55h", d[SEG3 + 0x155E:SEG3 + 0x15CC])
    gdi = [{156: 117, 1024: 720, -1024: -720, 1560: 1170, 15600: 11700}.get(v, v) for v in gdi[1:]]
    patch(d, SEG3 + 0x1416, d[SEG3 + 0x1416:SEG3 + 0x1482].hex(), struct.pack("<54h", *gdi).hex())
    # Its video BIOS modes: 8 bpp, 15 and 16 bpp, 24 bpp.
    patch(d, SEG3 + 0x1E5C, "0e089020", "0e089320")
    patch(d, SEG3 + 0x1EDA, "0e10c320", "0e10cf20")
    patch(d, SEG3 + 0x1EE0, "0e10c620", "0e10c920")
    patch(d, SEG3 + 0x1F3A, "0e18e420", "0e18e720")

    # After the mode set (4F02h), instead of code for the ViRGE/GX2 only.
    old = bytes(d[SEG3 + 0x3DBA:SEG3 + 0x3E0E])
    assert old.startswith(bytes.fromhex("f706cc3c20000f841a01"))
    patch(d, SEG3 + 0x3DBA, old.hex(),
          "833e08000e"    # cmp word [slot], 14
          "7503"
          "e80300"        # call set720
          "e91701"        # jmp past the GX2's code
          # set720:
          "bad403"        # mov dx, 3D4h
          "b83848" "ef"   # unlock the S3 registers
          "b839a0" "ef"
          "b011" "ee"     # CR11 bit 7 locks CR7
          "42" "ec" "50"
          "247f" "ee" "4a"
          "b812cf" "ef"   # CR12 = CFh: 719 bits 7-0
          "b007" "ee"     # CR7: bit 6 (719 bit 9) set, bit 1 (bit 8) clear
          "42" "ec"
          "24fd" "0c40"
          "ee" "4a"
          "b042" "ee"     # CR42: the BIOS's mode is interlaced, this is not
          "42" "ec"
          "24df" "ee" "4a"
          "b011" "ee"     # CR11 as it was
          "42" "58" "ee" "4a"
          "c3"
          # restore:
          "813ec001d002"  # cmp word [height], 720
          "7503"
          "e8c0ff"        # call set720
          "bad403" "b83848"
          "c3")
    # After the mode set that gets the screen back from a full-screen DOS box:
    # mov dx, 3D4h; mov ax, 4838h become call restore.
    patch(d, SEG3 + 0x5886, "bad403b83848", "e873e5909090")


def main():
    if len(sys.argv) != 3:
        sys.exit(__doc__)
    src = sys.argv[1]
    files = {n.upper(): open(os.path.join(src, n), "rb").read() for n in os.listdir(src)
             if n.upper() in ("S3_3.DRV", "S3VDD2.VXD", "S3_32V.DLL", "S3DTKW.DLL", "S3HAL95.DLL",
                              "S3KERNEL.VXD", "VERSION.TXT", "S3VIRGE.INF")}
    if hashlib.sha256(files["S3_3.DRV"]).hexdigest() != ORIGINAL:
        sys.exit("S3_3.DRV: not the 3.42.02 this patch is for")
    d = bytearray(files["S3_3.DRV"])
    patch_driver(d)
    files["S3_3.DRV"] = bytes(d)

    # List the mode, for the DX (the GX2's section comes later in the file).
    inf = files["S3VIRGE.INF"].decode("latin1")
    for bpp in (8, 16):
        line = f'HKR,"MODES\\{bpp}\\1280,1024"'
        at = inf.index(line)
        inf = inf[:at] + f'HKR,"MODES\\{bpp}\\1280,720"  ,,,"60"\r\n' + inf[at:]
    name = 'S3VirgeDXGX.DeviceDesc= "S3 Inc. ViRGE/DX/GX"'
    assert name in inf
    inf = inf.replace(name, 'S3VirgeDXGX.DeviceDesc= "S3 ViRGE/DX with 1280x720 (FP-486)"')
    files["S3VIRGE.INF"] = inf.encode("latin1")
    files["FP486MON.INF"] = MONITOR_INF.replace("\n", "\r\n").encode()

    out = sys.argv[2]
    if os.path.exists(out):
        os.remove(out)
    subprocess.run(["mformat", "-C", "-i", out, "-f", "1440", "-v", "FP486W95", "::"], check=True)
    with tempfile.TemporaryDirectory() as t:
        for n, data in files.items():
            p = os.path.join(t, n)
            open(p, "wb").write(data)
            subprocess.run(["mcopy", "-i", out, p, "::" + n], check=True)


main()
