#!/usr/bin/env python3
"""Turns the firmware binary into $readmemh words for cdrom_drive.sv."""
import sys

data = open(sys.argv[1], 'rb').read()
words = int(sys.argv[3]) * 256
if len(data) > words * 4:
    sys.exit(f'firmware is {len(data)} bytes, more than the {words * 4} bytes of RAM')
data += bytes(words * 4 - len(data))
with open(sys.argv[2], 'w') as out:
    for i in range(0, len(data), 4):
        out.write(f'{int.from_bytes(data[i:i + 4], "little"):08x}\n')
