#!/usr/bin/env python3
"""flash_image.py OUT ADDRESS:FILE... : the pieces the board loads into RAM at
every full reset (rtl/memory/flash_loader.sv), for the configuration flash's
firmware area. Each piece is the magic "FPRM", its RAM byte address and its
length as little-endian words, then the file padded with FFh to a multiple of
four bytes. The address "bios" places the system ROM just below 1 MiB.
The erased flash after the last piece ends the list."""
import struct
import sys
from pathlib import Path

MAGIC = b"FPRM"


def main():
    if len(sys.argv) < 3:
        sys.exit(__doc__)
    image = bytearray()
    for spec in sys.argv[2:]:
        address, _, name = spec.partition(":")
        data = Path(name).read_bytes()
        data += b"\xff" * (-len(data) % 4)
        ram = 0x100000 - len(data) if address == "bios" else int(address, 0)
        if ram % 4 or ram + len(data) > 1 << 28:
            sys.exit(f"{spec}: the address must be a multiple of 4 and the piece within 256 MiB")
        image += MAGIC + struct.pack("<II", ram, len(data)) + data
    Path(sys.argv[1]).write_bytes(image)


if __name__ == "__main__":
    main()
