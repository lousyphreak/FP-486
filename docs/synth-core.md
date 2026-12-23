# Synth core

[`rtl/audio/synth_core.sv`](../rtl/audio/synth_core.sv) is the Roland SC-55 and MT-32 family as one device that does not depend on the FP-486 board: MIDI bytes in, 16-bit stereo samples out, and a read port for the ROM image. FP-486 wraps it in [`synth_host.sv`](../rtl/audio/synth_host.sv), which adds the board's I/O registers, the ROM upload and the DDR3 address.

It needs no vendor primitives, IP or timing exceptions. It has only been built with Vivado for a Kintex-7 (XC7K325T-1) and simulated with Verilator. Memory controllers, clock crossings, sample rate conversion and I2S are up to the design around it.

## Files

`synth_core.sv`, `synth_rom_cache.sv`, `synth_rate.sv`, `synth_work_ram.sv`, `synth_image_ram.sv` and `synth_delay_ram.sv` in `rtl/audio/`, and the modules in [`sc55/`](../rtl/audio/sc55/README.md) and [`mt32/`](../rtl/audio/mt32/README.md) without their `sim/`. The Makefile lists them as `SYNTH_CORE_RTL`. Read the packages (`gp_math.sv`, `gp_microcode.sv`, `la32_tables.sv`) before the modules that use them. A synth that its parameter omits needs no files.

## Parameters

| Parameter | Default | Meaning |
|---|---|---|
| `CLOCK_HZ` | 100,000,000 | Frequency of `clk`. All rates derive from it. |
| `SC55`, `MT32` | 1 | Include the synth. |
| `HEADER_MAGIC` | `FP486ROM` | First eight bytes of the image header, the first one in bits 7:0. |

## Ports

Everything is synchronous to `clk`, and `reset` is active high.

| Port | Use |
|---|---|
| `run`, `model` | Raise `run` to start the synth that `model` selects. Change `model` only while `idle` is high and `run` is low. |
| `idle`, `running`, `image_bad` | A start takes about 2 ms, then `running` is high. If the header names another model or the synth is omitted, `image_bad` is high until `run` falls. After `run` falls, the last ROM read completes and `idle` rises. The image may change only while `idle` is high. |
| `midi_valid`, `midi_data`, `midi_ready` | A byte is taken on a clock with both high. The core queues 16 bytes and paces them like a MIDI cable. |
| `rom_read`, `rom_line`, `rom_stall` | A read of the 16 bytes at `rom_line` × 16 in the image. `rom_read` stays high until a clock without `rom_stall` accepts it. One read is outstanding at a time. |
| `rom_ack`, `rom_data` | The line, any number of clocks later, for one clock. The lowest address is in bits 7:0. |
| `pcm_valid`, `pcm_left`, `pcm_right` | One signed stereo sample per clock with `pcm_valid`. There is no back pressure. |
| `voice_slots` | Sets the sample rate on the SC-55 Mk II and ST, see below. |
| Others | Diagnostics, see the comments in the source. |

## Models, sample rates and clock

| `model` | Synth | Sample rate |
|---|---|---|
| 0 | SC-55 Mk I | 64 kHz |
| 1, 2 | SC-55 Mk II, ST | 48 MHz / (25 × (`voice_slots` + 2)), 66,207 Hz with the stock firmware |
| 4 | MT-32, firmware 2.0x | 32 kHz |
| 5 | CM-32L, LAPC-I | 32 kHz |
| 6 | CM-32LN | 32 kHz |
| 7 | MT-32, firmware 1.0x | 32 kHz |

The samples are evenly spaced only on average: on the MT-32 family one can arrive late by the time of a few memory reads, and later ones catch up.

- **With the SC-55, at least 72 MHz.** Its CPU works through each step of its 12 MHz clock in six clocks of `clk`.
- **MT-32 family alone, at least 50 MHz.** It must finish each sample in time. With all 32 voices and memory reads of 25 to 200 clocks it kept up at 40 MHz and failed at 33 MHz.

Elaboration fails below these limits. There is no upper limit other than timing closure. A slower system can give the core a faster clock of its own and cross clock domains at the MIDI, ROM and PCM ports.

## ROM image

A 4 MiB image in external memory holds the ROMs, which you must supply from your own unit. [`tools/synth_pack.py`](../tools/synth_pack.py) builds it from ROM dumps, including the SC-55's wave ROM descrambling.

| Offset | SC-55 | MT-32 family |
|---|---|---|
| `000000h` | Wave ROMs, 3 MiB | PCM ROM, 512 KiB or 1 MiB |
| `300000h` | H8 on-chip ROM, 32 KiB | Control ROM, 64 or 128 KiB |
| `308000h` | Sub-CPU ROM, 4 KiB (Mk II, ST) | |
| `320000h` | | Reverb ROM, 32 KiB |
| `340000h` | Program ROM, 256 or 512 KiB | |
| `3FFFF0h` | `FP486ROM`, then the model number | Same |

Two 16 KiB caches serve most reads. In the tests' all-voices tune the MT-32 family averaged about 13,000 line reads per second, some 200 KB/s.

## On other FPGAs

The memories are plain SystemVerilog arrays with Vivado `ram_style` hints. Another tool must infer:

| Memory | Size | Needs |
|---|---|---|
| `synth_work_ram` | 32K × 8 | One port |
| `synth_image_ram` | 8K × 32 | One port, byte writes |
| `synth_delay_ram` | 16K × 16 | Two ports that both read and write |
| `synth_rom_cache` | 2 × 1K × 144 | One write and one read port |
| `sc55_byte_ram` | 2K × 8 | Two ports that both read and write |
| `gp.sv`, `m37409.sv`, `la32.sv` | Small | Block RAMs and ROMs, the LA32's filled by an `initial` block |
| Register files and queues | 8 to 128 words, the cache's 1K × 1 | Asynchronous read (LUT RAM), otherwise flip-flops |

The first three return data two clocks after the address and do not write and read in the same clock on one port. The code also relies on initial values of registers at configuration.

On the Kintex-7 the SC-55 takes 4,428 LUTs and the MT-32 family 3,783.

## Tests

`make synth-lint` checks the core by itself with either synth left out. `make synth-test` needs ROM dumps and tests it through `synth_host.sv` ([verification.md](verification.md)).

## License

GPL-2.0-or-later, like the projects it derives from: [Nuked-SC55](https://github.com/nukeykt/Nuked-SC55) and [Nuked-MT32](https://github.com/nukeykt/Nuked-MT32) by nukeykt. The MT-32's CPU derives from MAME's MCS-96 core by Olivier Galibert, whose [BSD-3-Clause notice](../rtl/audio/mt32/COPYING.BSD-3-Clause) must be kept too. The text of the GPL is in [`COPYING`](../rtl/audio/sc55/COPYING). `synth_host.sv` and the rest of FP-486 are GPL-3.0.
