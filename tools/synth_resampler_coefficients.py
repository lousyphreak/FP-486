#!/usr/bin/env python3
"""Write the audio resamplers' coefficient tables.

Both resamplers interpolate with Kaiser-windowed sincs in input-sample units.

Synth table (default): two 64-tap sincs, each sampled at 128 fractional
positions: table 0 for the SC-55 with a cutoff of 21 kHz at a 64 kHz input
rate, and table 1 for the LA32 with a cutoff of 15 kHz at its 32 kHz rate.
Entry 8192 * t + 64 * p + k holds the weight of input sample n - 31 + k for an
output at position n + p / 128. Values are 18-bit two's complement with unit
gain at 2^17, one hex value per line.

Sound Blaster table (--sb): one 128-tap sinc with a cutoff of 0.475 times the
input rate, which serves every DSP rate because all of them are below 48 kHz.
The kernel is symmetric, so the table holds only its right half, sampled every
1/256 input sample: entry j is the weight at a distance of j / 256 input
samples, for j from 0 to 16383. Values are 22-bit two's complement with unit
gain at 2^21.
"""

import math
import sys

SYNTH_TAPS = 64
SYNTH_PHASES = 128
SYNTH_CUTOFFS = (21000 / 64000, 15000 / 32000)
SYNTH_BETA = 9.0

SB_TAPS = 128
SB_PHASES = 256
SB_CUTOFF = 0.475
SB_BETA = 10.0


def bessel_i0(x):
    total = term = 1.0
    for k in range(1, 60):
        term *= (x / (2 * k)) ** 2
        total += term
    return total


def weight(tau, cutoff, taps, beta):
    """Prototype response at tau input samples from the output position."""
    x = 2 * tau / taps
    if abs(x) >= 1:
        return 0.0
    sinc = 1.0 if tau == 0 else math.sin(2 * math.pi * cutoff * tau) / (2 * math.pi * cutoff * tau)
    return 2 * cutoff * sinc * bessel_i0(beta * math.sqrt(1 - x * x)) / bessel_i0(beta)


def synth_table():
    for cutoff in SYNTH_CUTOFFS:
        for phase in range(SYNTH_PHASES):
            for tap in range(SYNTH_TAPS):
                tau = tap - SYNTH_TAPS / 2 + 1 - phase / SYNTH_PHASES
                value = round(weight(tau, cutoff, SYNTH_TAPS, SYNTH_BETA) * (1 << 17))
                assert -(1 << 17) <= value < (1 << 17)
                yield f"{value & 0x3ffff:05x}"


def sb_table():
    for j in range(SB_TAPS // 2 * SB_PHASES):
        value = round(weight(j / SB_PHASES, SB_CUTOFF, SB_TAPS, SB_BETA) * (1 << 21))
        assert -(1 << 21) <= value < (1 << 21)
        yield f"{value & 0x3fffff:06x}"


def main():
    args = sys.argv[1:]
    table = synth_table
    if args and args[0] == "--sb":
        table = sb_table
        args = args[1:]
    with open(args[0], "w") as out:
        out.write("\n".join(table()) + "\n")


if __name__ == "__main__":
    main()
