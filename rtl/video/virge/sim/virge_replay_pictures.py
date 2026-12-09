#!/usr/bin/env python3
"""Side-by-side pictures from a replay (virge_tb replay test).

Usage: virge_replay_pictures.py <capture dir> [<replay dir>]

For each core_<frame>.ppm the replay wrote, writes <replay dir>/<frame>.png:
86Box's picture (scaled to the core's view as the replay compares it), the
core's, and the differing pixels in red over a dimmed copy of 86Box's.
Also writes sheet.png, a contact sheet of every pair. Needs Pillow and
NumPy.
"""

import struct
import sys
from pathlib import Path

import numpy as np
from PIL import Image


def ref_pictures(path):
    with open(path, "rb") as f:
        while hdr := f.read(16):
            magic, frame, w, h = struct.unpack("<4I", hdr)
            assert magic == 0x31464356, "frames.bin damaged"
            data = f.read(w * h * 4)
            yield frame, Image.frombuffer("RGBX", (w, h), data, "raw", "BGRX").convert("RGB")


def main():
    cap = Path(sys.argv[1])
    rep = Path(sys.argv[2]) if len(sys.argv) > 2 else cap / "replay"
    pairs = []
    for frame, ref in ref_pictures(cap / "frames.bin"):
        core_path = rep / f"core_{frame:06d}.ppm"
        if not core_path.exists():
            continue
        core = Image.open(core_path).convert("RGB")
        # The replay's mapping: view pixel x shows source floor(x * w / view),
        # line y source floor(y * h / 720).
        w, h = core.size
        src = np.asarray(ref)
        ys = np.arange(h) * ref.height // h
        xs = np.arange(w) * ref.width // w
        scaled = Image.fromarray(src[ys][:, xs])
        differs = (np.asarray(scaled) != np.asarray(core)).any(axis=2)
        diff = Image.fromarray((differs * 255).astype(np.uint8))
        marked = Image.composite(Image.new("RGB", core.size, (255, 0, 0)),
                                 Image.blend(scaled, Image.new("RGB", core.size), 0.6), diff)
        out = Image.new("RGB", (w * 3, h))
        out.paste(scaled, (0, 0))
        out.paste(core, (w, 0))
        out.paste(marked, (2 * w, 0))
        out.save(rep / f"{frame:06d}.png")
        pairs.append((frame, scaled, core))
        print(f"{frame}: {int(differs.sum())} pixels differ")
    if pairs:
        tw, th = 320, 240
        sheet = Image.new("RGB", (tw * 2 * 2, th * ((len(pairs) + 1) // 2)))
        for i, (_, scaled, core) in enumerate(pairs):
            x, y = (i % 2) * tw * 2, (i // 2) * th
            sheet.paste(scaled.resize((tw, th)), (x, y))
            sheet.paste(core.resize((tw, th)), (x + tw, y))
        sheet.save(rep / "sheet.png")


if __name__ == "__main__":
    main()
