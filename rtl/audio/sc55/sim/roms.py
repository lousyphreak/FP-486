#!/usr/bin/env python3
"""Prepare user-supplied SC-55 Mk I ROMs for the simulator."""

import argparse
from pathlib import Path

IMAGES = (
    ("sc55_rom1.bin", 0x300000, 0x8000),
    ("sc55_rom2.bin", 0x340000, 0x40000),
    ("sc55_waverom1.bin", 0x000000, 0x100000),
    ("sc55_waverom2.bin", 0x100000, 0x100000),
    ("sc55_waverom3.bin", 0x200000, 0x100000),
)
# Address and data line wiring as documented by Nuked-SC55 mcu.cpp.
ADDRESS_BITS = (2, 0, 3, 4, 1, 9, 13, 10, 18, 17, 6, 15, 11, 16, 8, 5, 12, 7, 14, 19)
DATA_BITS = (2, 0, 4, 5, 7, 6, 3, 1)


def permute(value, bits):
    return sum(((value >> index) & 1) << bit for index, bit in enumerate(bits))


def pack(directory, output):
    image = bytearray(0x380000)
    octets = bytes(sum(((value >> bit) & 1) << index for index, bit in enumerate(DATA_BITS))
                   for value in range(256))
    pins_low = [permute(value, ADDRESS_BITS[:10]) for value in range(1024)]
    pins_high = [permute(value, ADDRESS_BITS[10:]) for value in range(1024)]
    for name, offset, size in IMAGES:
        source = directory / name
        raw = source.read_bytes()
        if len(raw) != size:
            raise ValueError(f"{source} must be {size} bytes for the SC-55 Mk I")
        if offset < 0x300000:
            raw = bytes(octets[raw[high | low]] for high in pins_high for low in pins_low)
        image[offset:offset + size] = raw
    output.write_bytes(image)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("directory", type=Path)
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    pack(args.directory, args.output)
