# Roland MT-32 family

This directory will hold a low-level implementation of the second-generation
Roland LA synthesizers: the MT-32 with firmware 2.0x, the CM-32L, the LAPC-I
and the CM-32LN. All of them pair an Intel 8098 (MCS-96) running the control
ROM with the LA32 synthesis chip, a PCM sample ROM and a reverb chip that runs
a program from its own ROM. The LAPC-I is a CM-32L with an MPU-401 on an ISA
card, and its control ROM is identical to CM-32L 1.00.

| Model | Control ROM | PCM ROM | Reverb ROM |
|---|---|---|---|
| MT-32 2.03–2.07 | 128 KiB | 512 KiB | 32 KiB (R15179857) |
| CM-32L 1.00, 1.02, LAPC-I | 64 KiB | 1 MiB | 32 KiB (R15179917) |
| CM-32LN 1.00 | 64 KiB | 1 MiB | 32 KiB |

The CM-32L PCM ROM is the MT-32 PCM ROM followed by 512 KiB of sound effects.
The 64 KiB control ROMs leave the top bank address line unconnected, so the
second 64 KiB of the bank space mirrors the first.

## Reference

[Nuked-MT32](https://github.com/nukeykt/Nuked-MT32) by nukeykt is the
reference. It runs the firmware on the MCS-96 core from MAME by Olivier
Galibert, models the LA32 from John McMaster's die decap and the reverb chip
from InfoSecDJ's die decap. It covers the second-generation MT-32 only.
[sim/reference.patch](sim/reference.patch) fixes a Windows include path and
lets the LA32 read the full 1 MiB PCM ROM of the CM-32L, whose sound effects
play from the upper half. Nuked-MT32 and this directory are GPL-2.0-or-later,
see [COPYING](COPYING).

`make render` clones the pinned commit, applies the patch, builds a headless
renderer ([sim/reference.cpp](sim/reference.cpp)) and plays the MIDI scenarios
in [sim/scenarios.py](sim/scenarios.py) on an MT-32 2.04 and a CM-32L 1.00
from your own ROM images. Set `MT32_CONTROL`, `MT32_PCM`, `MT32_REVERB`,
`CM32L_CONTROL`, `CM32L_PCM` and `CM32L_REVERB` to point at them. It checks
that both boot, play middle C at the right pitch, play drums, 32 voices of
chords and a reverb tail, and on the CM-32L the sound effects from the upper
PCM half.
