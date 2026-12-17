# Roland MT-32 family

This directory holds a low-level implementation of the Roland MT-32 family:
the MT-32 with firmware 1.0x (first generation) or 2.0x (second generation),
the CM-32L, the LAPC-I and the CM-32LN. All of them pair an Intel MCS-96
microcontroller running the control ROM with the LA32 synthesis chip, a PCM
sample ROM and a reverb chip that runs a program from its own ROM. The LAPC-I
is a CM-32L with an MPU-401 on an ISA card, and its control ROM is identical
to CM-32L 1.00. The CM-64's LA part is a CM-32L; the LAPC-N and the CM-500's
LA part run the CM-32LN control ROM.

| Model | Board | Control ROM | PCM ROM | Reverb ROM | Synth host model |
|---|---|---|---|---|---|
| MT-32 1.04–1.07 | first generation | 64 KiB | 512 KiB | 32 KiB (R15179857) | 7 |
| MT-32 2.03–2.07 | second generation | 128 KiB | 512 KiB | 32 KiB (R15179857) | 4 |
| CM-32L 1.00, 1.02, LAPC-I | second generation | 64 KiB | 1 MiB | 32 KiB (R15179917) | 5 |
| CM-32LN 1.00 | second generation | 64 KiB | 1 MiB | 32 KiB (R15179917) | 6 |

The first-generation control ROM is two 32 KiB chips (IC27 even bytes, IC26
odd bytes); the 64 KiB image interleaves them. Its PCM ROM is two 256 KiB
chips whose concatenation is the second generation's 512 KiB image. The
Blue Ridge firmware also runs on the first-generation board. The Real World
Interfaces M-9 firmware does not: it expects that company's modified hardware
and keeps its master volume at 0 on a stock board.

### First generation

The first-generation board runs a C8095 with a 16-bit bus at 12 MHz and the
same memory map and gate array functions as the second generation's 8098,
which the 1.0x firmware shows by its accesses. Three things differ:

- The LA32 sits on the low byte lane with its A0 on the CPU's A1, so LA32
  register n is at C00h + 2n. The 1.0x firmware writes only even addresses
  and never reads the LA32.
- The LA32 output reaches the reverb chip without the bit shift, and the DAC
  shifts every input left by one bit without the second generation's wrap of
  bit 14 into bit 0, the reverb output included. This follows Munt's
  `DACInputMode_GENERATION1`.
- The firmware sets the master volume digitally and holds the PWM output at
  a constant 224; only second-generation units have the VCA that the PWM
  drives. The mix leaves out the PWM volume.

The 8098 core runs the 1.0x firmware unchanged: the reference's MCS-96 core
does not model bus width either. None of this has been compared with a real
first-generation unit.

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
from the upper half, starts the LA32's state memory at zero instead of heap
contents, and adds the first-generation board described above (`gen1`). Nuked-MT32 and this directory are GPL-2.0-or-later, see
[COPYING](COPYING).

`make render` clones the pinned commit, applies the patch, builds a headless
renderer ([sim/reference.cpp](sim/reference.cpp)) and plays the MIDI scenarios
in [sim/scenarios.py](sim/scenarios.py) on an MT-32 2.04, a CM-32L 1.00 and an
MT-32 1.07 from your own ROM images. Set `MT32_CONTROL`, `MT32_PCM`,
`MT32_REVERB`, `CM32L_CONTROL`, `CM32L_PCM`, `CM32L_REVERB`,
`MT32OLD_CONTROL`, `MT32OLD_PCM` and `MT32OLD_REVERB` to point at them. It
checks that each boots, plays middle C at the right pitch, plays drums, 32
voices of chords and a reverb tail, and on the CM-32L the sound effects from
the upper PCM half. The other firmware versions (MT-32 1.04–1.06, Blue Ridge,
2.03, 2.06, 2.07, CM-32L 1.02, CM-32LN 1.00) pass the same checks.

## Implementation

| File | Contents |
|---|---|
| [mt32.sv](mt32.sv) | The board: 32 KiB RAM, gate array (ROM banking, LCD busy flag, buttons), MIDI pacing, partial scheduling and the ROM read port; `gen1` selects the first generation |
| [mcs96.sv](mcs96.sv), [mcs96_cpu.sv](mcs96_cpu.sv), [mcs96_io.sv](mcs96_io.sv) | The 8098, cycle-equivalent to the MAME i8x9x core in the reference, with its timers, HSO CAM, A/D, PWM, serial port and interrupts |
| [la32_sound.sv](la32_sound.sv), [la32.sv](la32.sv), [la32_tables.sv](la32_tables.sv) | The LA32 and the CPU-side decode of the sound chips |
| [mt32_reverb.sv](mt32_reverb.sv) | The reverb chip with its 32 KiB ROM and 16K × 16 delay RAM |
| [mt32_mix.sv](mt32_mix.sv) | The output mix: DAC bit order, dry channels, reverb, master volume from the CPU's PWM (second generation) |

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
  and board on every ROM set and scenario, with and without bus wait
  states. Every bus transfer, instruction and interrupt and the PCM output
  must match. `make cpu-fuzz` compares random programs with MAME's core, and
  `make cpu-mutate` checks that deliberate faults are caught.
- `make la32-test` replays the recorded CPU accesses to the LA32 and reverb
  at the reference's partial positions, with random PCM latency up to 200
  clocks, and requires every output to match, including fuzzed register
  writes and a saturated reverb. `make la32-mutate` checks deliberate faults.
  Both record their traces (about 5 GB) afresh and delete them after a
  passing run; `LA32_KEEP_TRACES=1` keeps them.
- `make board-test` runs the whole board module with the ROMs behind a model
  with random latency and compares its 32 kHz output with the reference
  renderer, byte for byte, on every scenario of every ROM set.

The synth host and its tests are described in [docs/architecture.md](../../../docs/architecture.md#sound-midi-and-roland-synths) and [docs/verification.md](../../../docs/verification.md).
