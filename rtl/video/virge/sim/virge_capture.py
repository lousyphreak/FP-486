#!/usr/bin/env python3
"""Capture a real S3D program on 86Box's ViRGE/DX, for the replay test.

Runs the Terminal Velocity 3D shareware from S3's Game Pak (DOS, S3D) on a
patched 86Box (sim/virge_capture_patch.py) from power-on, through its
attract mode, and writes:

  <out>/trace.bin    every bus access the card answered (sim/virge_capture.c)
  <out>/frames.bin   86Box's pictures of the frames chosen (--every)
  <out>/shots/       automation screenshots along the way, for a quick look

86Box's own option to dither 15 and 16 bpp 3D output is off: the databook
has no dithering, and neither has the core.

The machine: an ASUS P/I-P55T2P4 with a Pentium 133, 16 MiB, the ViRGE/DX
with S3's generic BIOS (bios/86c375_1.bin), FreeDOS 1.3 from its boot
floppy, the game on a FAT16 disk. S3DRUN lets the game, written for the
ViRGE 325, find the DX. Emulated time runs held, under the automation
socket, so a capture is the same each time.

With --scenario bios the trace instead starts at the card's first bus
access after power-on, with nothing restored: the video BIOS's POST, DOS
booting, and MODES.COM (sim/virge_modes.asm) setting the text, planar,
256-colour and VESA modes and drawing in each. --bios picks the video
BIOS: S3's generic one or the Diamond Stealth 3D 2000 Pro's
(bios/virgedxdiamond.vbi).

Usage: virge_capture.py --build <build dir> [--scenario game|bios]
                        [--bios s3|diamond] [--inputs <dir>] [--out <dir>]
                        [--seconds 20] [--every 6]

FreeDOS 1.3 is fetched into <build>/capture/dl. Proprietary inputs must be
supplied locally in --inputs (default <build>/capture/dl, or the
VIRGE_CAPTURE_INPUTS environment variable):
  - 0207_j2.bin      ASUS P/I-P55T2P4 motherboard BIOS
  - GAME_PAK_C.ISO   S3 Game Pak CD (--scenario game only)
  - s3drundos.zip    S3DRUN DOS wrapper (--scenario game only)

The output goes to <build>/capture (game) or <build>/capture-bios-<bios>.
"""

import argparse
import os
import shutil
import socket
import subprocess
import sys
import time
import urllib.request
import zipfile
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent
REF_COMMIT = "ac8929f0f8e26900dc648be4c6ad8660130931d2"
DOWNLOADS = {
    "FD13-FloppyEdition.zip":
        "https://www.ibiblio.org/pub/micro/pc-stuff/freedos/files/distributions/1.3/official/FD13-FloppyEdition.zip",
}
LOCAL_INPUTS = {
    "0207_j2.bin": "ASUS P/I-P55T2P4 motherboard BIOS",
    "GAME_PAK_C.ISO": "S3 Game Pak CD",
    "s3drundos.zip": "S3DRUN DOS wrapper",
}
CYL, HEADS, SPT = 1000, 16, 63

SC = {**dict(zip("1234567890-=", range(0x02, 0x0e))), **dict(zip("qwertyuiop[]", range(0x10, 0x1c))),
      **dict(zip("asdfghjkl;'`", range(0x1e, 0x2a))), "\\": 0x2b,
      **dict(zip("zxcvbnm,./", range(0x2c, 0x36))), " ": 0x39, "\n": 0x1c}
SHIFTED = {":": ";", "_": "-", "+": "=", "!": "1", "?": "/", "*": "8"}
KEY_DOWN, KEY_ENTER, KEY_SPACE, KEY_F1 = 0x150, 0x1c, 0x39, 0x3b


def run(*args, **kw):
    subprocess.run(args, check=True, **kw)


def fetch(dl, name):
    path = dl / name
    if not path.exists():
        print(f"fetching {DOWNLOADS[name]}")
        tmp = path.with_suffix(".part")
        with urllib.request.urlopen(DOWNLOADS[name]) as r, open(tmp, "wb") as f:
            shutil.copyfileobj(r, f)
        tmp.rename(path)
    return path


def require_input(inputs, name):
    path = inputs / name
    if not path.exists():
        sys.exit(f"{path}: missing {LOCAL_INPUTS[name]} (supply it in --inputs / VIRGE_CAPTURE_INPUTS)")
    return path


def build_86box(cap):
    src, bld = cap / "86box-src", cap / "86box-build"
    if not src.exists():
        run("git", "clone", "-q", "--filter=blob:none", "https://github.com/86Box/86Box.git", str(src))
        run("git", "-C", str(src), "checkout", "-q", REF_COMMIT)
    run("git", "-C", str(src), "checkout", "-q", "--", "src/video/vid_s3_virge.c", "src/video/video.c",
        "src/automation.c")
    run(sys.executable, str(HERE / "virge_capture_patch.py"), str(src))
    shutil.copy(HERE / "virge_capture.c", src / "src" / "video" / "virge_capture.c")
    if not (bld / "build.ninja").exists():
        run("cmake", "-S", str(src), "-B", str(bld), "-G", "Ninja", "-DQT=OFF", "-DCMAKE_BUILD_TYPE=Release",
            "-DRTMIDI=OFF", "-DFLUIDSYNTH=OFF", "-DMUNT=OFF", "-DSOUNDCANVAS=OFF", "-DDISCORD=OFF",
            "-DAUTOMATION=ON", stdout=subprocess.DEVNULL)
    run("ninja", "-C", str(bld), "-j", str(os.cpu_count() or 8), stdout=subprocess.DEVNULL)
    return bld / "src" / "86Box"


def make_disks(cap, dl, inputs, scenario):
    disk = cap / "disk"
    disk.mkdir(exist_ok=True)
    # The boot floppy, starting C:\RUN.BAT instead of the installer.
    with zipfile.ZipFile(fetch(dl, "FD13-FloppyEdition.zip")) as z:
        name = next(n for n in z.namelist() if n.lower().endswith("x86boot.img"))
        (disk / "boot.img").write_bytes(z.read(name))
    (disk / "FDCONFIG.SYS").write_bytes(
        b"LASTDRIVE=Z\r\nBUFFERS=20\r\nFILES=40\r\n"
        b"SHELL=\\FREEDOS\\BIN\\COMMAND.COM \\FREEDOS\\BIN /E:2048 /P=\\FDAUTO.BAT\r\n")
    (disk / "FDAUTO.BAT").write_bytes(
        b"@echo off\r\nSET DOSDIR=A:\\FREEDOS\r\nSET PATH=A:\\FREEDOS\\BIN;C:\\S3DRUN\r\n"
        b"SET COMSPEC=A:\\FREEDOS\\BIN\\COMMAND.COM\r\nC:\r\n")
    img = str(disk / "boot.img")
    run("mcopy", "-o", "-i", img, str(disk / "FDCONFIG.SYS"), "::FDCONFIG.SYS")
    run("mcopy", "-o", "-i", img, str(disk / "FDAUTO.BAT"), "::FDAUTO.BAT")
    run("mdel", "-i", img, "::SETUP.BAT")

    # The hard disk: one FAT16 partition, and an MBR that boots the floppy
    # whatever the BIOS's boot order.
    hdd = disk / "hdd.img"
    sectors = CYL * HEADS * SPT
    with open(hdd, "wb") as f:
        f.truncate(sectors * 512)
    run("sfdisk", "-q", str(hdd), input=f"{SPT},{sectors - SPT},6,*\n".encode())
    mbr = disk / "mbr.bin"
    run("nasm", "-f", "bin", "-o", str(mbr), str(HERE / "virge_capture_mbr.asm"))
    with open(hdd, "r+b") as f:
        f.write(mbr.read_bytes())
    part = f"{hdd}@@{SPT * 512}"
    run("mformat", "-i", part, "-T", str(sectors - SPT), "-h", str(HEADS), "-s", str(SPT), "-H", str(SPT),
        "-c", "32", "-v", "GAMES", "::")
    if scenario == "game":
        iso = require_input(inputs, "GAME_PAK_C.ISO")
        files = cap / "dl" / "iso"
        if not (files / "TVDOS").exists():
            run("7z", "x", "-y", "-bd", f"-o{files}", str(iso), "TVDOS", stdout=subprocess.DEVNULL)
        s3drun = cap / "dl" / "s3drun"
        with zipfile.ZipFile(require_input(inputs, "s3drundos.zip")) as z:
            z.extractall(s3drun)
        run("mmd", "-i", part, "::TV", "::S3DRUN")
        run("mcopy", "-i", part, "-s", *map(str, sorted((files / "TVDOS" / "TVINST").iterdir())), "::TV/")
        run("mcopy", "-i", part, *map(str, sorted(p for p in s3drun.iterdir() if p.is_file())), "::S3DRUN/")
    modes = disk / "modes.com"
    run("nasm", "-f", "bin", "-o", str(modes), str(HERE / "virge_modes.asm"))
    run("mcopy", "-i", part, str(modes), "::MODES.COM")
    return disk


class Machine:
    def __init__(self, sock):
        for _ in range(100):
            try:
                self.s = socket.socket(socket.AF_UNIX)
                self.s.connect(str(sock))
                break
            except OSError:
                time.sleep(0.1)
        self.f = self.s.makefile("rwb")

    def cmd(self, line):
        self.f.write((line + "\n").encode())
        self.f.flush()
        import json
        reply = json.loads(self.f.readline())
        if not reply.get("ok"):
            raise RuntimeError(f"{line}: {reply}")
        return reply

    def keys(self, *codes):
        for k in codes:
            self.cmd(f"key down {k:#x}")
            self.cmd(f"key up {k:#x}")

    def type(self, text):
        for ch in text:
            lo = SHIFTED.get(ch, ch.lower())
            shift = ch != lo or ch.isupper()
            if shift:
                self.cmd("key down 0x2a")
            self.keys(SC[lo])
            if shift:
                self.cmd("key up 0x2a")

    def wait_text(self, text, ms=60000):
        if not self.cmd(f"wait text {ms} {text}").get("matched"):
            raise RuntimeError(f"no '{text}' on the screen")


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--build", type=Path, required=True)
    ap.add_argument("--seconds", type=float, default=20, help="attract mode captured, in emulated seconds")
    ap.add_argument("--every", type=int, default=None, help="save every n-th picture (game 6, bios 10)")
    ap.add_argument("--scenario", choices=["game", "bios"], default="game")
    ap.add_argument("--bios", choices=["s3", "diamond"], default="s3")
    ap.add_argument("--inputs", type=Path, default=None,
                    help="directory with local 0207_j2.bin (and GAME_PAK_C.ISO, s3drundos.zip for game)")
    ap.add_argument("--out", type=Path, help="output directory")
    args = ap.parse_args()
    if args.every is None:
        args.every = 6 if args.scenario == "game" else 10
    cap = args.build.resolve() / "capture"
    dl = cap / "dl"
    dl.mkdir(parents=True, exist_ok=True)
    env_inputs = os.environ.get("VIRGE_CAPTURE_INPUTS")
    inputs = (args.inputs or (Path(env_inputs) if env_inputs else dl)).resolve()
    # Check local proprietary inputs before spending time building 86Box.
    mobo_bios = require_input(inputs, "0207_j2.bin")
    if args.scenario == "game":
        require_input(inputs, "GAME_PAK_C.ISO")
        require_input(inputs, "s3drundos.zip")
    emu = build_86box(cap)
    roms = cap / "roms"
    (roms / "machines" / "p55t2p4").mkdir(parents=True, exist_ok=True)
    (roms / "video" / "s3virge").mkdir(parents=True, exist_ok=True)
    shutil.copy(mobo_bios, roms / "machines" / "p55t2p4" / "0207_j2.bin")
    shutil.copy(ROOT / "bios" / "86c375_1.bin", roms / "video" / "s3virge" / "86c375_1.bin")
    shutil.copy(ROOT / "bios" / "virgedxdiamond.vbi", roms / "video" / "s3virge" / "virgedxdiamond.vbi")
    variant = "stealth3d_2000pro_pci" if args.bios == "diamond" else "virge375_pci"
    disk = make_disks(cap, dl, inputs, args.scenario)

    vm = cap / "vm"
    shutil.rmtree(vm, ignore_errors=True)
    vm.mkdir()
    (vm / "86box.cfg").write_text(f"""[General]
vid_renderer = software
time_sync = disabled
confirm_exit = 0

[Machine]
machine = p55t2p4
cpu_family = pentium_p54c
cpu_speed = 133333333
cpu_multi = 2
cpu_use_dynarec = 1
fpu_type = internal
mem_size = 16384

[Video]
gfxcard = virge_dx_pci

[S3 ViRGE/DX PCI]
dithering = 0
bios = {variant}

[Sound]
sndcard = none

[Input devices]
mouse_type = none

[Storage controllers]
hdc_1 = internal

[Hard disks]
hdd_01_parameters = {SPT}, {HEADS}, {CYL}, 0, ide
hdd_01_fn = {disk / 'hdd.img'}
hdd_01_ide_channel = 0:0

[Floppy and CD-ROM drives]
fdd_01_type = 35_2hd
fdd_01_fn = {disk / 'boot.img'}
fdd_02_type = none
""")
    if args.out:
        out = args.out.resolve()
    elif args.scenario == "game":
        out = cap
    else:
        out = args.build.resolve() / f"capture-bios-{args.bios}"
    out.mkdir(parents=True, exist_ok=True)
    shots = out / "shots"
    shutil.rmtree(shots, ignore_errors=True)
    shots.mkdir()
    ctl = out / "capture.ctl"
    bios = args.scenario == "bios"
    # From power-on, the trace runs until MODES.COM is done.
    ctl.write_text(f"0 {args.every} {1 << 40}\n" if bios else "0 0 0\n")
    env = dict(os.environ, SDL_VIDEODRIVER="dummy", SDL_AUDIODRIVER="dummy",
               VIRGE_CAPTURE=str(out / "trace.bin"), VIRGE_CAPTURE_FRAMES=str(out / "frames.bin"),
               VIRGE_CAPTURE_VRAM=str(out / "vram.bin"),
               VIRGE_CAPTURE_CTL=str(ctl))
    if bios:
        env["VIRGE_CAPTURE_POWER_ON"] = "1"
    sock = vm / "auto.sock"
    proc = subprocess.Popen([str(emu), "-P", str(vm), "-R", str(roms), "--automation", f"unix:{sock}",
                             "--automation-hold", "--automation-seed", "1", "-N", "-L", str(vm / "86box.log")],
                            env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    try:
        m = Machine(sock)
        shot = lambda name: m.cmd(f"screenshot {shots / name}.png")
        # A fresh CMOS stops at the BIOS's F1 prompt.
        m.wait_text("Press F1")
        m.keys(KEY_F1)
        m.wait_text("C:\\>")
        shot("dos")
        if bios:
            m.type("modes\n")
            m.wait_text("MODES DONE", 600000)
            shot("modes")
            to = m.cmd("status")["frames"] + 2
            ctl.write_text(f"0 {args.every} {to}\n")
            m.cmd("step 1000")
            m.cmd("quit")
            return
        # The game's setup: no sound card, then save.
        m.type("cd \\tv\nsetup\n")
        m.wait_text("Main Menu", 20000)
        m.keys(KEY_ENTER)                      # Sound Setup
        m.cmd("step 1500")
        m.keys(KEY_SPACE)                      # the Gravis notice
        m.cmd("step 1500")
        m.type("n")                            # no auto-detect
        m.cmd("step 1500")
        m.keys(KEY_DOWN, KEY_DOWN, KEY_ENTER)  # No digital sound card
        m.wait_text("Main Menu", 20000)
        # Save and launch: the game, run without S3DRUN, misses the DX.
        m.keys(*[KEY_DOWN] * 5, KEY_ENTER)
        m.wait_text("Virge not on board", 30000)
        m.keys(KEY_SPACE)
        m.wait_text("C:\\TV>", 20000)
        shot("setup")
        m.type("cls\ns3drun tv.exe\n")
        # The title, the menu, then the attract mode at 640x480.
        start = m.cmd("status")["ms"]
        while True:
            st = m.cmd("step 500")
            st = m.cmd("status")
            if st["w"] == 640 and st["h"] == 480:
                break
            if st["ms"] - start > 180000:
                raise RuntimeError("no attract mode")
        m.cmd("step 2000")
        shot("attract")
        frames = m.cmd("status")["frames"]
        to = frames + int(args.seconds * 60)
        ctl.write_text(f"{frames} {args.every} {to}\n")
        while m.cmd("status")["frames"] < to + 2:
            m.cmd("step 1000")
        shot("end")
        print(f"captured frames {frames}..{to}, every {args.every}")
        m.cmd("quit")
    finally:
        try:
            proc.wait(timeout=30)
        except subprocess.TimeoutExpired:
            proc.kill()
    print(f"trace {(out / 'trace.bin').stat().st_size >> 20} MiB, pictures "
          f"{(out / 'frames.bin').stat().st_size >> 20} MiB")


if __name__ == "__main__":
    main()
