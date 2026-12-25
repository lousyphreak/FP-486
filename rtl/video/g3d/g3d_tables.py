#!/usr/bin/env python3
"""Writes g3d_sfu.mem, g3d_rcp.mem and g3d_trc.mem.

g3d_sfu.mem has the tables of the vertex engine's scalar functions, four of
512 entries, each {value[23:0], slope[15:0]}; see g3d_sfu.
The result's mantissa is value +- (slope * f >> 14), with f the 14 mantissa
bits below the index. Entry 512 * n + i:
  n = 0  1 / m           for m = 1 + i / 512                 (falling)
  n = 1  1 / sqrt(m)     for m = 1 + i / 256 (i < 256), then m = 2 + (i - 256) / 128  (falling)
  n = 2  log2(m)         for m = 1 + i / 512                 (rising)
  n = 3  2 ^ x - 1       for x = i / 512                     (rising)
Values have 23 bits after the point, slopes are the difference to the next.
g3d_rcp.mem is function 0 alone. g3d_trc.mem is the texture units'
reciprocal, 2^30 / (1024 + i) as {value[20:0], difference to the next[10:0]}.
"""
import math, sys

def f(n, i):
    if n == 0: return 1 / (1 + i / 512)
    if n == 1: return 1 / math.sqrt(1 + i / 256 if i <= 256 else 2 + (i - 256) / 128)
    if n == 2: return math.log2(1 + i / 512)
    return 2 ** (i / 512) - 1

for name, functions in (sys.argv[1], 4), (sys.argv[2], 1):
    with open(name, "w") as out:
        for n in range(functions):
            for i in range(512):
                a = round(f(n, i) * 2 ** 23)
                b = round(f(n, i + 1) * 2 ** 23)
                if n == 1 and i == 255: b = round(2 ** 23 / math.sqrt(2))
                out.write(f"{a:06x}{min(abs(a - b), 65535):04x}\n")

with open(sys.argv[3], "w") as out:
    for i in range(1024):
        a, b = (1 << 30) // (1024 + i), (1 << 30) // (1025 + i)
        out.write(f"{a << 11 | a - b:08x}\n")
