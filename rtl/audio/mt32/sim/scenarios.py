#!/usr/bin/env python3
"""MIDI scenarios for the MT-32 family and their reference renders.

Frames count 32 kHz output samples after a warm-up for the firmware's start.
Bytes within a message are spaced by one MIDI byte time or more.
"""

import argparse
from pathlib import Path
import struct
import subprocess
import sys

SAMPLE_RATE = 32000
WARMUP = 2 * SAMPLE_RATE
BYTE_SPACING = 11   # 320 us per byte at 31,250 baud is 10.24 frames


def sysex(address, data):
    """A Roland DT1 message to the MT-32 (device 10h, model 16h)."""
    body = list(address) + list(data)
    checksum = (128 - sum(body) % 128) % 128
    return (0xf0, 0x41, 0x10, 0x16, 0x12, *body, checksum, 0xf7)


# name: (frames, models, messages as (frame, bytes))
SCENARIOS = {
    "boot": (SAMPLE_RATE, ("mt32", "cm32l", "mt32old"), []),
    "note": (3 * SAMPLE_RATE, ("mt32", "cm32l", "mt32old"), [
        (0, (0xc1, 0)), (10000, (0x91, 60, 100)), (60000, (0x81, 60, 64)),
    ]),
    "drums": (2 * SAMPLE_RATE, ("mt32", "cm32l", "mt32old"), [
        (1000, (0x99, 36, 110)), (8000, (0x99, 38, 100)), (16000, (0x99, 42, 90)),
        (24000, (0x99, 49, 110)), (40000, (0x89, 36, 0, 38, 0, 42, 0, 49, 0)),
    ]),
    "polyphony": (3 * SAMPLE_RATE, ("mt32", "cm32l", "mt32old"), [
        *[(500 * part, (0x91 + part, 48 + 3 * part, 100, 52 + 3 * part, 100, 55 + 3 * part, 100,
                        60 + 3 * part, 100)) for part in range(8)],
        (64000, tuple(byte for part in range(8)
                      for byte in (0x81 + part, 48 + 3 * part, 0, 52 + 3 * part, 0,
                                   55 + 3 * part, 0, 60 + 3 * part, 0))),
    ]),
    "reverb": (3 * SAMPLE_RATE, ("mt32", "cm32l", "mt32old"), [
        (0, sysex((0x10, 0x00, 0x01), (2, 7, 7))), (6000, (0xc2, 24)),
        (10000, (0x92, 72, 120)), (14000, (0x82, 72, 64)),
    ]),
    # CM-32L sound effects play from the upper half of its 1 MiB PCM ROM.
    "effects": (2 * SAMPLE_RATE, ("cm32l",), [
        (1000, (0x99, 90, 127)), (30000, (0x99, 96, 127)),
    ]),
}


def write_events(path, frames, messages):
    last = -WARMUP
    with path.open("w") as out:
        print(frames, WARMUP, file=out)
        for frame, message in messages:
            for byte in message:
                tick = max(last + BYTE_SPACING, frame)
                print(f"{tick} {byte:02x}", file=out)
                last = tick


def rms(samples, start, end, channel=0):
    part = samples[start:end]
    return (sum(s[channel] ** 2 for s in part) / max(1, len(part))) ** 0.5


def pitch(samples, start, end):
    """Fundamental by autocorrelation between 100 Hz and 1 kHz."""
    x = [s[0] for s in samples[start:end]]
    mean = sum(x) / len(x)
    x = [v - mean for v in x]

    def corr(lag):
        return sum(a * b for a, b in zip(x[lag:], x)) / (len(x) - lag)

    lag = max(range(SAMPLE_RATE // 1000, SAMPLE_RATE // 100), key=corr)
    return SAMPLE_RATE / lag


def check(name, samples):
    if name == "boot":
        return f"peak {max(max(abs(l), abs(r)) for l, r in samples)}"
    if name == "note":
        hz = pitch(samples, 20000, 24000)
        if not 255 < hz < 268 or rms(samples, 20000, 40000) < 100:
            raise RuntimeError(f"note: middle C measured {hz:.1f} Hz, level {rms(samples, 20000, 40000):.0f}")
        return f"middle C {hz:.1f} Hz"
    level = rms(samples, 0, len(samples))
    if level < 50:
        raise RuntimeError(f"{name}: output level {level:.0f}")
    if name == "reverb":
        tail = rms(samples, 20000, 40000)
        if tail < 20:
            raise RuntimeError(f"reverb: tail level {tail:.0f}")
        return f"level {level:.0f}, tail {tail:.0f}"
    return f"level {level:.0f}"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("reference", type=Path)
    parser.add_argument("build", type=Path)
    parser.add_argument("--rom", nargs=4, action="append", metavar=("MODEL", "CONTROL", "PCM", "REVERB"),
                        required=True)
    parser.add_argument("--case", action="append")
    args = parser.parse_args()
    args.build.mkdir(parents=True, exist_ok=True)
    failed = 0
    for model, control, pcm, reverb in args.rom:
        for name in args.case or SCENARIOS:
            frames, models, messages = SCENARIOS[name]
            if model not in models:
                continue
            events = args.build / f"{name}.midi"
            write_events(events, frames, messages)
            output = args.build / f"{model}-{name}.pcm"
            subprocess.run([args.reference, model, control, pcm, reverb, events, output], check=True)
            samples = list(struct.iter_unpack("<hh", output.read_bytes()))
            try:
                print(f"{model} {name}: {check(name, samples)}")
            except RuntimeError as error:
                print(f"{model} FAILED {error}")
                failed += 1
    print(f"{'FAILED' if failed else 'PASSED'}: {failed} failures")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
