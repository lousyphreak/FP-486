# Roland MT-32 family

This directory holds a low-level implementation of the second-generation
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
[sim/reference.patch](sim/reference.patch) fixes a Windows include path, lets
the LA32 read the full 1 MiB PCM ROM of the CM-32L, whose sound effects play
from the upper half, and starts the LA32's state memory at zero instead of
heap contents. Nuked-MT32 and this directory are GPL-2.0-or-later, see
[COPYING](COPYING).

`make render` clones the pinned commit, applies the patch, builds a headless
renderer ([sim/reference.cpp](sim/reference.cpp)) and plays the MIDI scenarios
in [sim/scenarios.py](sim/scenarios.py) on an MT-32 2.04 and a CM-32L 1.00
from your own ROM images. Set `MT32_CONTROL`, `MT32_PCM`, `MT32_REVERB`,
`CM32L_CONTROL`, `CM32L_PCM` and `CM32L_REVERB` to point at them. It checks
that both boot, play middle C at the right pitch, play drums, 32 voices of
chords and a reverb tail, and on the CM-32L the sound effects from the upper
PCM half.

## Implementation

| File | Contents |
|---|---|
| [mt32.sv](mt32.sv) | The board: 32 KiB RAM, gate array (ROM banking, LCD busy flag, buttons), MIDI pacing, partial scheduling and the ROM read port |
| [mcs96.sv](mcs96.sv), [mcs96_cpu.sv](mcs96_cpu.sv), [mcs96_io.sv](mcs96_io.sv) | The 8098, cycle-equivalent to the MAME i8x9x core in the reference, with its timers, HSO CAM, A/D, PWM, serial port and interrupts |
| [la32_sound.sv](la32_sound.sv), [la32.sv](la32.sv), [la32_tables.sv](la32_tables.sv) | The LA32 and the CPU-side decode of the sound chips |
| [mt32_reverb.sv](mt32_reverb.sv) | The reverb chip with its 32 KiB ROM and 16K × 16 delay RAM |
| [mt32_mix.sv](mt32_mix.sv) | The output mix: dry channels, reverb, master volume from the CPU's PWM |

Time advances in LA32 partials, 32 per 32 kHz sample, in the reference's
order: the LA32 partial and two reverb program steps, then the CPU's share of
12 MHz periods, then a waiting MIDI byte if the CPU's serial pacing allows.
CPU accesses to the sound chips take effect between partials, so the output
does not depend on ROM read latency. A credit counter adds one partial per
1/1.024 MHz of real time. Between steps the LA32 and the reverb compute the
next partial ahead and the 8098 prepares its next time chunk, so a step mostly
commits results: about 1 fabric clock for a synthesized partial, about 7 plus
the PCM wait for a PCM partial, and about 10 for the CPU's share. Through the
synth host's caches the board keeps real time at an 80 MHz fabric clock, with
32 voices of polyphony and 200-clock DDR3 reads. The control ROM and PCM are
read through the synth host's ROM caches from the DDR3 window (PCM at 0,
control ROM at 300000h); the host copies the reverb ROM (320000h) into the
reverb chip before it releases reset.

## Tests

- `make cpu-test` runs the 8098 in lockstep with the reference's LA32, reverb
  and board on both ROM sets and every scenario, with and without bus wait
  states. Every bus transfer, instruction and interrupt and the PCM output
  must match. `make cpu-fuzz` compares random programs with MAME's core, and
  `make cpu-mutate` checks that deliberate faults are caught.
- `make la32-test` replays the recorded CPU accesses to the LA32 and reverb
  at the reference's partial positions, with random PCM latency up to 200
  clocks, and requires every output to match, including fuzzed register
  writes and a saturated reverb. `make la32-mutate` checks deliberate faults.
- `make board-test` runs the whole board module with the ROMs behind a model
  with random latency and compares its 32 kHz output with the reference
  renderer, byte for byte, on every scenario of both models.

The synth host and its tests are described in the board
[README](../../../README.md).
