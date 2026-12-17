# Roland SC-55

This standalone SystemVerilog device runs the original SC-55 Mk I, Mk II and ST firmware. All three models use the H8/532 for the main firmware. Mk I receives MIDI through the H8 SCI. Mk II and ST run a second firmware on a Mitsubishi 740 core, which handles MIDI and exchanges messages with the H8 through shared memory. The Roland GP reads the original wave ROMs and produces digital stereo output.

| Module | Responsibilities |
|---|---|
| [sc55.sv](sc55.sv) | Main-board address decoding, SRAM, loadable H8 on-chip ROM, clocks, front-panel interrupt, and external ROM arbitration |
| [h8_532.sv](h8_532.sv) | H8/500 maximum-mode instruction decoding, ALU, register pages, byte bus, stack and exceptions |
| [h8_peripherals.sv](h8_peripherals.sv) | Free-running timers, 8-bit timer and its board clock input, SCI, ADC, and interrupt priority |
| [melps740.sv](melps740.sv) | Mitsubishi 740 instructions, stack, bus cycles and interrupts |
| [m37409.sv](m37409.sv) | Loadable 4 KiB ROM, UART2 receive, Timer X, STP oscillator restart, host mailbox, shared RAM and interrupt signaling |
| [midi_wire.sv](midi_wire.sv) | Host queue and 31,250-baud MIDI frame scheduling |
| [gp.sv](gp.sv) | TC24SC201AF and TC6116AF register interface, wave playback and looping, voice filters and envelopes, chorus and reverb delay memory, and DAC formatting |
| [gp_math.sv](gp_math.sv) | GP arithmetic, interpolation coefficient ROM, envelope steps and delay-word encoding |
| [sc55_timing.tcl](sc55_timing.tcl) | Vivado multicycle constraints for the H8 and Mitsubishi cores |

The CPU and GP can be instantiated independently. The C++ in `sim/` supplies ROM responses and MIDI bytes to Verilator and captures the HDL outputs. It contains no synth or CPU model.

The hardware references are the Roland [Mk I](https://www.dosdays.co.uk/media/roland/sc-55/ROLAND_SC-55_SERVICE_NOTES.pdf) and [Mk II](https://www.synfo.nl/servicemanuals/Roland/ROLAND_SC-55MKII_SERVICE_NOTES.pdf) service notes, the [Hitachi H8/532 CPU manual](https://www.triangledigital.org.uk/tds2020hm/cpu.pdf), and the [Mitsubishi MELPS 740 instruction manual](https://bitsavers.org/components/mitsubishi/melps/1989_Series_740_Software_Users_Manual.pdf). GP arithmetic and coefficients use the published decap research. See the pinned [Nuked-SC55 source](https://github.com/nukeykt/Nuked-SC55/tree/8b0a13621f9aa3d6bb365f7c7d165bf595d41e10) by nukeykt and [COPYING](COPYING) for GPL-2.0-or-later terms.

## ROMs and device interface

Supply user-owned ROM dumps through `ROM_DIR`, for example `firmware/roland/sc55/mk1-v1.21/`. The packer applies the waveform address and data pin permutations. Use the paired internal and external program images for the selected release.

| Offset in the 4 MiB window | Mk I (`model_select = 0`) | Mk II (`1`) | ST (`2`) |
|---|---|---|---|
| `0x000000` | `sc55_waverom1.bin`, 1 MiB | `waverom1.bin`, 2 MiB | Same as Mk II |
| `0x100000` | `sc55_waverom2.bin`, 1 MiB | Second half of wave ROM 1 | Same as Mk II |
| `0x200000` | `sc55_waverom3.bin`, 1 MiB | `waverom2.bin`, 1 MiB | Same as Mk II |
| `0x300000` | `sc55_rom1.bin`, 32 KiB | `rom1.bin`, 32 KiB | Same as Mk II |
| `0x308000` | Unused | `rom_sm.bin`, 4 KiB | Same as Mk II |
| `0x340000` | `sc55_rom2.bin`, 256 KiB | `rom2.bin`, 512 KiB | `rom2_st.bin`, 256 KiB |
| `0x3ffff0` | `FP486ROM` and the model number, written by `sim/roms.py` for the board's synth host | Same | Same |

To change profiles, stop MIDI input, mute the synth output and drain any accepted ROM request in the host adapter. Assert `reset`, set `model_select` and replace the ROM window. The SC-55 latches the model on each clock edge in reset. While `reset` and `irom_load_valid` are asserted, each rising edge writes one byte at `irom_load_addr`. Set `irom_load_sub = 0` to load 32 KiB at addresses `0x0000–0x7fff` or `irom_load_sub = 1` to load 4 KiB at `0x0000–0x0fff`. Deassert load-valid before releasing reset. The H8 and Mitsubishi core read these images from local synchronous RAM. Resume MIDI after the firmware initializes its receiver.

- `rom_addr[21:0]` is a four-byte-aligned logical offset. The host supplies its physical base. Complete a read by asserting `rom_ready` with the lowest-addressed byte at `rom_data[7:0]`. The arbiter gives a new GP read priority and holds the elected requester until completion. The MCU images at `0x300000` and `0x308000` are staging data for the host's load procedure.
- `midi_valid` and `midi_ready` queue `midi_data[7:0]`. Keep valid and data stable until acceptance. `midi_ready` reports FIFO space. Reset clears the FIFO. The sender delivers one completed 8N1 byte every 320 µs, including the first queued byte. Mk I SCI drops bytes with RE clear, retains RDR on overrun and raises ERI (vector 52) before RXI (vector 53). Mk II and ST receive on the Mitsubishi UART2. [Hitachi SCI manual](https://www.triangledigital.org.uk/tds2020hm/sci.pdf)
- `clk` defaults to 100 MHz and must be at least 48 MHz and at least four times `H8_HZ`. Elaboration fails otherwise. Mk I uses the `H8_HZ` enable (10 MHz by default) and 32 kHz synthesis. Mk II and ST use the board's fixed clocks. The Mk II block diagram shows a 24 MHz crystal (X1) on the H8, giving a 12 MHz φ, with the GP clocked from the H8's EXTAL. A separate 10 MHz crystal (X3) drives the sub-CPU's XIN. [Mk II service notes, pages 10 and 12](https://www.synfo.nl/servicemanuals/Roland/ROLAND_SC-55MKII_SERVICE_NOTES.pdf) The GP4 frame period derives from the 24 MHz clock and register slot count. The stock 28-slot setting gives approximately 33.103 kHz synthesis. Oversampling produces two stereo samples per synthesis period.
- Mk II and ST clock the H8 8-bit timer's external input from IC23A, a 74HC74 wired as a divide-by-two of φ. The firmware selects that input (TCR `0x0d`), so the timer advances every two φ cycles. Mk I advances every four.
- The M37409 executes one bus cycle per f(XIN)/4, which gives the databook's 0.8 µs minimum instruction time at 10 MHz. Timer X counts f(XIN)/16. The sub firmware programs prescaler `0x7c` and timer `0x31`, a 10 ms tick at that rate. STP stops the oscillator and presets the prescaler and timer to `0xff` and `0x01`. An accepted interrupt restarts the oscillator, and the CPU resumes when Timer X underflows, 819.2 µs later. The firmware parks the sub-CPU in STP until the H8's first mailbox write. [Mitsubishi 1992 single-chip 8-bit microcomputer data book, Vol. 1, M37409M2-XXXSP/FP](https://bitsavers.trailing-edge.com/components/mitsubishi/melps/1992_Single-Chip_8_Bit_Microcomputers_Vol_1.pdf)
- The Mk II and ST voice filter carries its band and low-pass state at 32 bits and applies no 20-bit saturation, following the reference's separate non-Mk I filter path. Mk I keeps the saturating 20-bit filter.
- `pcm_valid` and `pcm_ready` handshake stereo samples. `dac_left/right` carry the signed 18-bit DAC values and `pcm_left/right` carry the scaled, signed 16-bit simulation output. Keep the sink ready for continuous audio.
- `gp_write` marks a completed H8 write at `gp_addr` with `gp_data`. `fault` and `sub_fault` latch illegal instructions in the H8 and Mitsubishi core, respectively. Their corresponding PC outputs identify the instruction address.

### Firmware versions and related hardware

The pinned Nuked manifest uses the same Mk I board path and Wave A/B/C images for these releases. v1.20 and v1.21 share the MCU ROM. Select the MCU and external program ROMs together when changing versions. All five select hardware model 0. [Nuked ROM manifest](https://github.com/jcmoyer/Nuked-SC55/blob/66d12727cc43000d38094aaf2f76dc30cc93f448/src/backend/standard_romsets.cpp)

| Mk I firmware | On-chip MCU ROM | External program ROM |
|---|---|---|
| v1.00 | R15199748 | R15449258 |
| v1.10 | R15199736 | R15209275 |
| v1.20 | R15199778 | R15209337 |
| v1.21 | R15199778 | R15209363 |
| v2.00 | R15199799 | R15209387 |

- **SC-155 Mk I** uses the Mk I GP and board map in the fork, with separate program ROMs and additional front-panel switches and sliders.
- **CM-300 / SCC-1** use the Mk I GP path, different ROM contents, and a reduced front panel. SCC-1 also needs its ISA MPU-401 interface.
- **SC-155 Mk II** shares the Mk II ROMs in the reference. Its model identity strap and slider inputs need board-level support. [Nuked board decoding](https://github.com/jcmoyer/Nuked-SC55/blob/66d12727cc43000d38094aaf2f76dc30cc93f448/src/backend/mcu.cpp)

## FPGA implementation

The design closes timing at 100 MHz on the board's XC7K325T-1. Each GP phase spreads its arithmetic over several fabric clocks. Every multiplier product and every pair of saturating additions is registered, and a step reads only state that earlier steps of the same phase left unchanged. One frame costs 2 clocks of DAC output and 150 clocks of effects, 6 per effect phase. Each delay-memory read spans two clocks through a second register, and the effect multiplier operands are selected during the second clock. Each voice slot then costs 15 clocks plus its five wave-ROM reads. The four wave-address steps run during those reads.

The H8 records a bus response on any clock and consumes it at the next φ edge, so its instruction logic starts from registers. A response that arrives on the φ clock itself waits one φ. The clock enables are registered accumulator carries. The interrupt requests and the highest-priority request are registered in turn. The GP register port takes a registered copy of the H8 request, which clears on the clock the GP accepts it. The SRAM and the H8 internal RAM each have their own read register and map to block RAM.

Source [sc55_timing.tcl](sc55_timing.tcl) after synthesis and call `sc55_timing` with the sc55 instance path. It gives paths between registers of each CPU core four fabric clocks. Each core changes those registers only on its enable, which is at least four clocks apart for the H8 and sixteen for the Mitsubishi core. The H8's per-clock response registers keep single-cycle timing. The GP voice registers get two clocks to apply or release reset. Reset lasts at least the 32,768-clock SRAM clear, and the GP writes none of those registers during its 16,384-clock delay-memory clear.

An out-of-context run with Vivado 2026.2 placed and routed the SC-55 alone at a 10 ns clock with default directives and these constraints.

| Measure | Before pipelining | Current |
|---|---:|---:|
| Worst setup slack | −14.872 ns | +1.213 ns |
| Worst hold slack | — | +0.081 ns |
| Slice LUTs | 32,538 | 23,756 (11.7%) |
| Slice registers | 16,904 | 17,647 (4.3%) |
| Block RAM tiles | 18.5 | 25.5 (5.7%) |
| DSP48E1 | 58 | 33 (3.9%) |

The block RAM holds the 32 KiB SRAM, the 32 KiB H8 on-chip ROM and the 32 KiB GP delay memory in eight 36 Kib tiles each, plus the 4 KiB Mitsubishi ROM and the 1 KiB H8 internal RAM. The interpolation coefficients are kept in LUTs. The GP keeps only the voice words that its register decode reaches, six of the eight bank A words and twelve of the sixteen bank B words per slot. The GP request data, write latch, reset, state and step registers are replicated because they drive most GP registers.

The worst remaining path runs from the GP voice slot register into a voice multiplier input. The 20th-worst path has 1.421 ns of slack.

The five reference GP replays below still match the fork exactly. The added GP clocks and the H8 response capture shift firmware register updates relative to synthesis frames, so playback captures differ from earlier builds.

## Simulation

Run from the repository root with Verilator, a C++ compiler, Python 3, and Make.

```sh
make -C rtl/audio/sc55 -j$(nproc) lint
make -C rtl/audio/sc55 -j$(nproc) validate ROM_DIR="$PWD/firmware/roland/sc55/mk1-v1.21"
make -C rtl/audio/sc55 -j$(nproc) validate ROM_DIR="$PWD/firmware/roland/sc55/mk2-v1.01"
make -C rtl/audio/sc55 -j$(nproc) validate ROM_DIR="$PWD/firmware/roland/sc55/st-v1.01"
```

Each case loads the on-chip ROM through the board port during reset, then boots at zero and nonzero external ROM wait states. The capture starts after the firmware enables GP oversampling. MIDI cases also allow 16,384 PCM frames for firmware startup and submit fixture bytes to the host queue at least 21 Mk I or 22 Mk II/ST output frames apart. The runner checks that the firmware executes without illegal instructions, accepts all input, and delivers every requested stereo sample at the selected model's output cadence. Playback validation measures onset and GP voice enables. It also checks held middle-C pitch and release in the GM case and stereo separation in the GS case.

Mk II and ST receive the fixture's GM or GS Reset during pre-roll. The fixture gives the firmware six additional seconds to finish that reset before sending the program and note messages.

| Case | MIDI stimulus | ROM wait clocks | Frames per run |
|---|---|---:|---:|
| `boot` | Cold start through GP configuration | 3 | 1,024 |
| `gm-note` | GM Reset, program change, note-on and release | 5 | 17,000 |
| `gs-banks-effects` | GS Reset, bank/program changes, effect sends and pan, running status and drums | 3 | 20,000 |
| `polyphony` | 30 sustained notes with running status, note-off and pedal release | 7 | 20,000 |

The default comparison requires exact agreement between the two boot runs. During playback, ROM waits shift some firmware register updates relative to the free-running audio clock. The runner reports the first PCM difference and the playback measurements for both runs.

To compare an external reference, supply `REFERENCE_DIR=/path/to/traces` and `CASE` for the captured cases. Use the generated `.build/<case>.midi` with the reference. Its first line gives capture length and skipped startup frames after the GP oversampling write. Following lines contain a signed decimal capture-frame index and a hexadecimal MIDI byte. Negative indices schedule bytes during pre-roll. The comparison uses the zero-wait run and requires exact matches in `<case>.pcm` and `<case>.gp`. PCM is little-endian signed 16-bit left then right. GP writes start at reset and are little-endian 32-bit words with address in bits 13:8 and data in bits 7:0.

The Verilator executable accepts repeated groups of `ROM.pack events.txt PCM.bin GP.bin ROM_WAIT MODEL` arguments. Each group loads its ROM window and internal images under reset on the same SC-55 instance.

### Results

All eight runs passed with Verilator 5.054 and the v1.21 ROMs. Each run maintained the 64 kHz output cadence with a maximum interval of 1,565 fabric clocks. The GP emits a frame's first sample two clocks after its sample tick and the second on the tick, so intervals alternate around the 1,562.5-clock period. The two boot runs matched all 314 GP writes and 1,024 captured idle stereo samples. The zero-wait run also matched the saved boot reference.

| Playback case | Peak GP voice enables | First active frame, zero wait | First active frame, with waits |
|---|---:|---:|---:|
| `gm-note` | 1 | 7,782 | 7,784 |
| `gs-banks-effects` | 6 | 8,702 | 8,704 |
| `polyphony` | 24 | 10,595 | 10,609 |

Both GM runs measured 264.5 Hz for the held middle C in the selected window and passed the note release check. Playback scenarios have functional validation and still need aligned external captures to establish bit-exact PCM agreement.

Boot and GM playback passed at both ROM latencies on Mk I v1.00, v1.10, v1.20, v1.21 and v2.00. All four Mk I v1.21 cases reproduced their pre-switching PCM and GP captures byte for byte.

Mk II v1.01 and ST v1.01 passed all four cases at both ROM latencies. Each reproduced its 365 boot GP writes and 1,024 idle PCM frames across latencies, with a maximum PCM interval of 1,513 fabric clocks. The pinned reference also enabled only the three drum voices in the GS fixture on both models. Bank 63, program 16 invokes capital tone fallback on Mk I.

| Playback case | Peak GP voice enables | Mk II onset, zero wait / with waits | ST onset, zero wait / with waits |
|---|---:|---:|---:|
| `gm-note` | 1 | 7,776 / 7,782 | 7,779 / 7,783 |
| `gs-banks-effects` | 3 | 9,768 / 9,770 | 9,772 / 9,770 |
| `polyphony` | 28 | 10,442 / 10,578 | 10,355 / 10,493 |

Both later models measured 264.8 Hz for held middle C in the GM case. These onsets include the GP4 8-bit timer and M37409 Timer X clock rates. The Mk I v1.21 PCM and GP captures in all four cases were unchanged by those corrections.

An instrumented Mk II boot recorded Timer X underflows exactly 1,000,000 fabric clocks (10 ms) apart. The sub firmware entered STP 1.8 ms after reset. The first H8 mailbox write woke it 81 ms after reset, and the CPU resumed 818 µs later with the IPCM0 interrupt. A single simulation instance booted Mk I, switched to Mk II and ST and played a note on each, then switched back to Mk I. The two Mk I boot PCM and GP captures matched byte for byte.

A targeted SCI simulation verified the retained byte and ERI priority on overrun, rejection of frames while ORER is set or reception is disabled, and reception resuming after the qualified SSR clear. It also checked the TX timer with the SMR clock prescaler. A board-level simulation queued a 22-byte burst without host delays after a GM Reset. The trace recorded all 28 received bytes in order, exactly 32,000 fabric clocks between successive burst frames, and all six chord voices.

An instrumented board simulation forced one overrun at the SCI frame input and exercised the v1.21 ERI firmware. With SSR at `0xe7`, vector 52 entered `0x0000e5` and called `0x0426aa`. The handler read SSR and the retained RDR byte, wrote `0x00` to SSR at `0x0426b5`, and returned through `0x0000e9` with ORER clear and SSR at `0x07`. The handler ran once. A subsequent Note On through the normal FIFO keyed one voice and produced PCM, with final SSR at `0x87`.

The board-level trace also observed simultaneous internal H8 ROM reads and GP wave-ROM reads, with no on-chip ROM address presented to external storage. Reset preserved the loaded image, and a write attempt with reset low had no effect. Rewriting the reset handler with reset held produced the expected illegal-opcode fault. Reloading v1.21 on the same instance restored boot and six-note playback. A synthetic H8 program attempted a write to its own next opcode and executed the original opcode. A wrapper synthesis run with the cores treated as black boxes mapped the 32 KiB on-chip ROM to eight Xilinx `RAMB36E1` cells.

In the chorus/reverb fixture with the original 14.4-second warm-up, the first non-idle stereo sample moved from frame 128,224 to 128,267, 43 frames (672 µs) later. The three Note On bytes completed at 320, 640 and 960 µs after host submission. The pinned Nuked renderer reached onset at frame 128,170 with its own byte pacing. The updated RTL prefix contained 135,680 stereo samples through the first attack and had SHA-256 `76b5421baedcb13a0b2c97138308744c9b69148fea2d974b00be889d3e1cd1ba`.

### GP4 filter check

`make check-gp4-filter` compares the RTL Mk II/ST voice filter function with the reference's non-Mk I filter arithmetic, built with wrapping signed overflow. Four million random cases with 20-bit, wider and full 32-bit filter state matched. GP replays of the Mk II and ST chorus/reverb fixtures, a 1.97-million-frame Mk II MIDI fixture and a maximum-resonance Mk II fixture also matched the reference with zero PCM, read and accumulator differences. None of these MIDI fixtures drove the filter state beyond 20 bits, so the function check covers that range.

## Differential verification against the Nuked-SC55 fork

The fork's reference renderer at commit `66d12727cc43000d38094aaf2f76dc30cc93f448` reproduces the published Mk I v1.21 chorus/reverb hash. [Fork regression manifest](https://github.com/jcmoyer/Nuked-SC55/blob/66d12727cc43000d38094aaf2f76dc30cc93f448/test/integration/CMakeLists.txt#L458)

The trace patch records GP bus accesses, synthesis frame boundaries, PCM and the final voice mix. The replay drives the recorded bus accesses and frame boundaries into the RTL GP, using the same external wave ROMs. It checks PCM, read data and the 20-bit mix accumulators from power-on through the end of the fixture.

Run from `rtl/audio/sc55` with a fresh checkout of the fork and the five ROM images.

```sh
rom_dir=/absolute/path/to/SC-55-v1.21
reference="$PWD/.build/nuked-sc55-reference"
git clone https://github.com/jcmoyer/Nuked-SC55.git "$reference"
git -C "$reference" checkout --detach 66d12727cc43000d38094aaf2f76dc30cc93f448
git -C "$reference" apply "$PWD/sim/reference_gp_trace.patch"
cmake -S "$reference" -B "$reference/build" -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_DISABLE_FIND_PACKAGE_SDL2=TRUE
cmake --build "$reference/build" -j24 --target nuked-sc55-render

SC55_REFERENCE_TRACE="$PWD/.build/chorus-reverb.trace" "$reference/build/nuked-sc55-render" \
    --stdout "$reference/test/integration/chorus_reverb/chorus_reverb.mid" \
    --rom-directory "$rom_dir" --romset mk1-v1.21 --reset gm > .build/reference.pcm
make -j24 replay-gp ROM_DIR="$rom_dir" REFERENCE_TRACE="$PWD/.build/chorus-reverb.trace"
cmp .build/reference.pcm .build/gp-replay.pcm
sha256sum .build/reference.pcm .build/gp-replay.pcm
```

The GP replay matched all 980,476 synthesis frames in this trace. The exported 792,000 stereo samples and the renderer output both had SHA-256 `37a3da3cb1d40e2755296a5ce7ff6046a1cae98443c1489ff05959cfaa1c0854`.

The same replay matched all 2,100,262 synthesis frames of `avmidi/0A.mid`. It exported 3,031,572 stereo samples with the published SHA-256 `1bc443bbf8142aaa65847869a4c6bd0df2bb93f4ed1de35ca57224a78732c74f`. [Fork regression manifest](https://github.com/jcmoyer/Nuked-SC55/blob/66d12727cc43000d38094aaf2f76dc30cc93f448/test/integration/CMakeLists.txt#L126)

The Mk II and ST chorus/reverb replays matched all 806,916 and 806,915 GP frames respectively, including register reads, mix accumulators and captured PCM. The Mk II `avmidi/0A.mid` replay matched all 1,965,311 GP frames and 3,136,102 stereo samples. The first divergence in an earlier replay came from the slowest envelope mode using the wrong counter bits for rounding. The RTL now uses counter bits 8 through 11, matching the reference. [Chorus/reverb hashes](https://github.com/jcmoyer/Nuked-SC55/blob/66d12727cc43000d38094aaf2f76dc30cc93f448/test/integration/CMakeLists.txt#L456) · [Mk II 0A hash](https://github.com/jcmoyer/Nuked-SC55/blob/66d12727cc43000d38094aaf2f76dc30cc93f448/test/integration/CMakeLists.txt#L52)

Before adding the MIDI wire and dedicated on-chip ROM, the full board render first differed at PCM frame 128,170. The reference began the note at that frame and the RTL began it 54 frames later. A trace of the same first-note programming routine showed identical GP register data, with the RTL enabling the voice about 0.85 ms later. Cold-start traces matched the H8 architectural state at the start of the first 560,120 instructions. The reference advances by 12 oscillator clocks per instruction, while the RTL advances by bus and execution states. This shifts writes relative to GP synthesis frames.

With both CPUs traced on the reference's instruction schedule, the first execution-path difference occurs at firmware PC `0x040571`. The word load addresses `0x00ab15`. The fork rounds it down to `0x00ab14`, and the RTL takes the documented address-error vector. The timer and SCI reset state in RTL follows the H8/532 register definitions. [Address errors](https://www.manualslib.com/manual/2965682/Hitachi-H8-500-Series.html?page=108) · [SCI](https://www.triangledigital.org.uk/tds2020hm/sci.pdf) · [8-bit timer](https://triangledigital.org.uk/tds2020hm/8bittimer.pdf) · [Free-running timer](https://www.manualslib.com/manual/3911511/Hitachi-H8-532.html?page=199)

A diagnostic simulation applied the fork's instruction schedule and odd-word alignment rule. It produced 792,000 stereo frames and still differed at frame 128,167. The 48 writes preceding the first-note attack in the traced window used identical addresses and data. The first of those writes arrived 348 oscillator clocks, or 17.4 µs, early. This diagnostic used temporary copies of the RTL and simulation harness.

### Full-device discrepancy analysis before the MIDI wire and ROM changes

The comparison uses the SC-55 Mk I v1.21 firmware and the pinned jcmoyer fork above. Replaying in the other direction, the fork's GP model reproduced every one of the 815,906 emitted stereo samples and 14,927 GP reads from a full RTL render with a 0.5-second warm-up. A second RTL trace used the original 14.4-second warm-up and matched the WAV input through the first attack. The fork also reproduced all 1,049,185 emitted stereo samples and 166 GP reads in that trace. Both replays used the RTL's logged GP writes, read side effects, and synthesis-frame boundaries.

The 54-sample onset difference at 64 kHz is 843.75 µs. In the instruction trace with a shortened RTL warm-up, the MIDI velocity reached the firmware's SCI handler slightly earlier in RTL. The gap grew after the firmware dequeued the byte. From dequeue to the GP read that commits key-on, Nuked took 2,083.8 µs and RTL took 2,916.1 µs. The IRQ bodies accounted for 119.7 µs of the difference. The FRT3-A handler restores SR and returns via `PRTS` at `0x7f90`. Outside the IRQ bodies, 3,250 Nuked instructions took 1,950.0 µs and 3,252 RTL instructions took 2,662.6 µs. There were 4.4 µs of RTL GP register stalls in the last 86 common instructions alone.

Nuked advances by six H8 system clocks for every instruction. The RTL models separate byte fetches and operand transfers, with GP access deferred while the synthesis engine is busy. Neither timing model follows the complete Hitachi timing tables. For example, the taken `BEQ` at `0x572a` in internal ROM took five system clocks in RTL, six in Nuked, and seven according to the manual. The untaken `BNE` at `0x5747` took five, six, and three respectively. The RTL also lacks the board's WAIT pin behavior documented in the schematic. [H8/532 instruction timing, Appendix A.4](https://www.triangledigital.org.uk/tds2020hm/instructions.pdf) · [SC-55 service notes, page 11](https://www.dosdays.co.uk/media/roland/sc-55/ROLAND_SC-55_SERVICE_NOTES.pdf#page=11)

Nuked derives the GP frame interval from the programmed slot count, while the RTL uses a fixed 32 kHz synthesis clock. The two models agree on 32 kHz once the firmware selects 24 slots. Before that write the fork advances at 400 kHz. The hardware's startup cadence remains unverified. The comparison harness also used the renderer's 150 µs delay after the firmware releases the receive register. At 31.25 kbaud, back-to-back bytes on the MIDI wire take 320 µs each. Both models approximate the front-panel IRQ with a timer and use different completion delays. [Fork MCU timing](https://github.com/jcmoyer/Nuked-SC55/blob/66d12727cc43000d38094aaf2f76dc30cc93f448/src/backend/mcu.cpp)

In the 14.4-second warm-up run, firmware started the free-running chorus modulator at 573.658 ms in RTL and 642.119 ms in Nuked. The two chorus delay taps were displaced by ten DSP samples in opposite directions at the first key-on. That is 312.5 µs per tap at 32 kHz. Both models use the same modulation rate after the write. The DAC dither sequence also started at different times. At the same voice age, the first different DAC samples had equal voice mix accumulators. Substituting the reference dither state removed those differences. The native dither also made the second output of the preceding synthesis frame leave idle one sample earlier.

For the first 100 ms of G3, aligning by synthesis-frame age gave a 211.96-unit RMS PCM difference. Synchronizing the dither and envelope counter in the diagnostic replay left 211.98 units. Synchronizing the chorus oscillator and its delay-tap state as well reduced the residual to 2.29 units. Running both paths with that voice's effects sends at zero gave 2.11 units after the counter and dither alignment. The remaining dry differences included envelope and filter updates arriving on different synthesis frames. The state substitutions were applied only in the offline replay.

The fork's 32-bit arithmetic optimization is a separate difference. Upstream Nuked and RTL saturate the 20-bit adder and retain the multiplier's sign and low 25 bits. The fork omits both operations. Instrumented replay found no additions or products that needed reduction in the two reference fixtures or the full RTL chorus/reverb trace. The fork describes the change as a performance optimization. [Fork arithmetic commit](https://github.com/jcmoyer/Nuked-SC55/commit/7204125304a0faae6fa8a84a33a42f29876dc72b)

The odd-word read remains an H8 architectural difference. A diagnostic run changed only the behavior at firmware PC `0x040571`. The original eight address-error traps and the aligned reads left the same register state after the following comparison, and the two native runs emitted identical PCM through the first note. [H8/532 address errors](https://www.manualslib.com/manual/2965682/Hitachi-H8-500-Series.html?page=108)

## Fidelity limits

This is an audio-focused, headless model. The Mk I board wrapper models front-panel IRQ completion. The Mk II and ST secondary ports model an idle panel and one MIDI input on UART2. The display, panel controls, MIDI output and computer serial port are outside the exposed interface. The MCU bus executes in clocked byte transfers and the GP processes DSP phases within a synthesis period. Sub-cycle H8 and GP timing, external peripheral pins, and the analog output stage have not been validated. The board build does not instantiate the SC-55 yet. Its timing results come from the out-of-context run above.
