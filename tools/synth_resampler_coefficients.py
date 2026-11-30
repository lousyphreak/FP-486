#!/usr/bin/env python3
"""Write the synth resampler's polyphase coefficient tables.

Two Kaiser-windowed sincs with 64 taps, each sampled at 128 fractional
positions: table 0 for the SC-55 with a cutoff of 21 kHz at a 64 kHz input
rate, and table 1 for the LA32 with a cutoff of 15 kHz at its 32 kHz rate.
Entry 8192 * t + 64 * p + k holds the weight of input sample n - 31 + k for an
output at position n + p / 128. Values are 18-bit two's complement with unit
gain at 2^17, one hex value per line.
"""

import math
import sys

TAPS = 64
PHASES = 128
CUTOFFS = (21000 / 64000, 15000 / 32000)
BETA = 9.0
SCALE = 1 << 17


def bessel_i0(x):
    total = term = 1.0
    for k in range(1, 60):
        term *= (x / (2 * k)) ** 2
        total += term
    return total


def weight(tau, cutoff):
    """Prototype response at tau input samples from the output position."""
    x = 2 * tau / TAPS
    if abs(x) >= 1:
        return 0.0
    sinc = 1.0 if tau == 0 else math.sin(2 * math.pi * cutoff * tau) / (2 * math.pi * cutoff * tau)
    return 2 * cutoff * sinc * bessel_i0(BETA * math.sqrt(1 - x * x)) / bessel_i0(BETA)


def main():
    lines = []
    for cutoff in CUTOFFS:
        for phase in range(PHASES):
            for tap in range(TAPS):
                value = round(weight(tap - TAPS / 2 + 1 - phase / PHASES, cutoff) * SCALE)
                assert -(1 << 17) <= value < (1 << 17)
                lines.append(f"{value & 0x3ffff:05x}")
    with open(sys.argv[1], "w") as out:
        out.write("\n".join(lines) + "\n")


if __name__ == "__main__":
    main()
