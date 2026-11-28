# Roland SC-55 Mk I

This standalone SystemVerilog device runs the original SC-55 Mk I firmware on an H8/532 CPU datapath. The firmware receives MIDI through the H8 SCI and programs the Roland GP. The GP reads the original wave ROMs and produces digital stereo output.

| Module | Responsibilities |
|---|---|
| [sc55.sv](sc55.sv) | Main-board address decoding, SRAM, loadable H8 on-chip ROM, clocks, front-panel interrupt, and external ROM arbitration |
| [h8_532.sv](h8_532.sv) | H8/500 maximum-mode instruction decoding, ALU, register pages, byte bus, stack and exceptions |
| [h8_peripherals.sv](h8_peripherals.sv) | Free-running timers, 8-bit timer, SCI, ADC, and interrupt priority |
| [midi_wire.sv](midi_wire.sv) | Host queue and 31,250-baud MIDI frame scheduling |
| [gp.sv](gp.sv) | TC24SC201AF register interface, wave playback and looping, voice filters and envelopes, chorus and reverb delay memory, and DAC formatting |
| [gp_math.sv](gp_math.sv) | GP arithmetic, interpolation coefficient ROM, envelope steps and delay-word encoding |

The CPU and GP can be instantiated independently. The C++ in `sim/` supplies ROM responses and MIDI bytes to Verilator and captures the HDL outputs. It contains no synth or CPU model.

The hardware references are the [Roland SC-55 service notes](https://www.dosdays.co.uk/media/roland/sc-55/ROLAND_SC-55_SERVICE_NOTES.pdf) and the [Hitachi H8/532 hardware manual, CPU chapter](https://www.triangledigital.org.uk/tds2020hm/cpu.pdf). GP arithmetic and coefficients use the published decap research. See the pinned [Nuked-SC55 source](https://github.com/nukeykt/Nuked-SC55/tree/8b0a13621f9aa3d6bb365f7c7d165bf595d41e10) by nukeykt and [COPYING](COPYING) for GPL-2.0-or-later terms.

## ROMs and device interface

Supply the five Mk I ROM images in `firmware/roland/sc55/mk1-v1.21/` at the repository root, or pass a different directory as `ROM_DIR`. Git ignores `firmware/roland/`. The simulation packer checks image sizes and applies the wave-ROM address and data pin permutations. Use the MCU and external program ROM pair for the same release.

| Image file | Pack byte base | Size | Device interface |
|---|---:|---:|---|
| `sc55_waverom1.bin` | `0x000000` | 1 MiB | External `rom_*`, Wave A |
| `sc55_waverom2.bin` | `0x100000` | 1 MiB | External `rom_*`, Wave B |
| `sc55_waverom3.bin` | `0x200000` | 1 MiB | External `rom_*`, Wave C |
| `sc55_rom1.bin` | `0x300000` | 32 KiB | On-chip ROM load port only |
| `sc55_rom2.bin` | `0x340000` | 256 KiB | External `rom_*`, program ROM |

- `clk` defaults to 100 MHz. The board generates a 10 MHz MCU clock enable and a 64 kHz output tick. The GP synthesizes at 32 kHz and emits two output words per synthesis period with oversampling enabled.
- A rising edge with `midi_valid` and `midi_ready` queues `midi_data[7:0]`. The default `MIDI_FIFO_DEPTH` is 16 bytes, including the frame on the wire. This fits a GS Reset, a program change, and a Note On in one burst. Longer bursts use the same handshake. Keep valid and data stable until accepted. Reset empties the queue.
- The sender schedules one completed 8N1 character per 320 µs, including the first queued character, at H8 clock-enable resolution. Sender timing is independent of the SCI's baud settings. SCI drops a completed byte with receiver enable clear. If RDRF is already set, SCI retains the previous RDR byte and raises ORER. It drops further bytes until software reads ORER set in SSR and writes it clear. ERI (vector 52) outranks RXI (vector 53) at their shared priority. This interface models complete MIDI frames and does not sample serial bits. The existing TX completion timer uses the BRR and SMR clock-select divisor for internal 8N1 operation. [Hitachi SCI manual, sections 14.2–14.4](https://www.triangledigital.org.uk/tds2020hm/sci.pdf)
- Keep `reset` asserted while writing the on-chip ROM. Every rising edge with `reset` and `irom_load_valid` high writes `irom_load_data[7:0]` at `irom_load_addr[14:0]`. The port accepts one byte per clock in reset. Deassert load-valid and then release reset after the last byte and once external images are available. Writes with reset low are ignored. H8 reads at `0x0000–0x7fff` use the synchronous on-chip RAM without GP arbitration. H8 bus writes cannot change it. Its contents survive reset and are unspecified before the first load.
- `rom_valid` and the four-byte-aligned `rom_addr` stay asserted until `rom_ready`. Present the four bytes with the lowest address in `rom_data[7:0]`. The arbiter gives a new GP read priority and holds an outstanding transfer through completion. External storage supplies the three decoded wave images and the matched external program image. If a smaller power-of-two program image is used, mirror it over the 256 KiB window in storage. The pack range at `0x300000` is used by the simulation loader and is never fetched through this port.
- `pcm_valid` and `pcm_ready` handshake signed 16-bit left and right samples at the digital DAC input. Keep the sink ready for continuous audio. Sustained ROM or output stalls can overrun a synthesis period.
- `gp_write` marks a completed H8 write at `gp_addr` with `gp_data`. `fault` latches an illegal H8 opcode and `fault_pc` retains its address.

### Firmware versions and related hardware

The pinned Nuked manifest uses the same Mk I board path and Wave A/B/C images for these releases. v1.20 and v1.21 share the MCU ROM. Select the MCU and external program ROMs together when changing versions. The RTL has no firmware revision selector. The recorded RTL playback validation uses v1.21. [Nuked ROM manifest](https://github.com/jcmoyer/Nuked-SC55/blob/66d12727cc43000d38094aaf2f76dc30cc93f448/src/backend/standard_romsets.cpp)

| Mk I firmware | On-chip MCU ROM | External program ROM |
|---|---|---|
| v1.00 | R15199748 | R15449258 |
| v1.10 | R15199736 | R15209275 |
| v1.20 | R15199778 | R15209337 |
| v1.21 | R15199778 | R15209363 |
| v2.00 | R15199799 | R15209387 |

- **SC-155 Mk I** uses the Mk I GP and board map in the fork, with separate program ROMs and additional front-panel switches and sliders.
- **CM-300 / SCC-1** use the Mk I GP path, different ROM contents, and a reduced front panel. SCC-1 also needs its ISA MPU-401 interface.
- **SC-55 Mk II, SC-155 Mk II, and SC-55ST** need the Mk II GP behavior and audio cadence, the 2 MiB plus 1 MiB wave mapping, and the M37450M2 sub-MCU with its mailbox. They also have different GP, interrupt and SRAM decoding. The H8 load port covers their MCU ROM size, but these board variants require additional RTL. [Nuked board decoding](https://github.com/jcmoyer/Nuked-SC55/blob/66d12727cc43000d38094aaf2f76dc30cc93f448/src/backend/mcu.cpp)

## Simulation

Run from the repository root with Verilator, a C++ compiler, Python 3, and Make.

```sh
make -C rtl/audio/sc55 -j24 lint
make -C rtl/audio/sc55 -j24 validate ROM_DIR="$PWD/firmware/roland/sc55/mk1-v1.21"
make -C rtl/audio/sc55 -j24 validate ROM_DIR="$PWD/firmware/roland/sc55/mk1-v1.21" CASE=gm-note
```

Each case loads the on-chip ROM through the board port during reset, then boots at zero and nonzero external ROM wait states. The capture starts after the firmware enables GP oversampling. MIDI cases also allow 16,384 PCM frames for firmware startup and submit fixture bytes to the host queue at least 21 output frames apart. The runner checks that the firmware executes without illegal instructions, accepts all input, and delivers every requested stereo sample at the 64 kHz cadence. Playback validation measures onset and GP voice enables. It also checks held middle-C pitch and release in the GM case and stereo separation in the GS case.

| Case | MIDI stimulus | ROM wait clocks | Frames per run |
|---|---|---:|---:|
| `boot` | Cold start through GP configuration | 3 | 1,024 |
| `gm-note` | GM Reset, program change, note-on and release | 5 | 17,000 |
| `gs-banks-effects` | GS Reset, bank/program changes, effect sends and pan, running status and drums | 3 | 20,000 |
| `polyphony` | 30 sustained notes with running status, note-off and pedal release | 7 | 20,000 |

The default comparison requires exact agreement between the two boot runs. During playback, ROM waits shift some firmware register updates relative to the free-running audio clock. The runner reports the first PCM difference and the playback measurements for both runs.

To compare an external reference, supply `REFERENCE_DIR=/path/to/traces` and `CASE` for the captured cases. Use the generated `.build/<case>.midi` with the reference. Its first line gives capture length and skipped startup frames after the GP oversampling write. Following lines contain a decimal capture-frame index and a hexadecimal MIDI byte. The comparison uses the zero-wait run and requires exact matches in `<case>.pcm` and `<case>.gp`. PCM is little-endian signed 16-bit left then right. GP writes start at reset and are little-endian 32-bit words with address in bits 13:8 and data in bits 7:0.

### Results

All eight runs passed with Verilator 5.054 and the v1.21 ROMs. Each run maintained the 64 kHz output cadence with a maximum interval of 1,564 fabric clocks. The two boot runs matched all 314 GP writes and 1,024 captured idle stereo samples. The zero-wait run also matched the saved boot reference.

| Playback case | Peak GP voice enables | First active frame, zero wait | First active frame, with waits |
|---|---:|---:|---:|
| `gm-note` | 1 | 7,778 | 7,784 |
| `gs-banks-effects` | 6 | 8,702 | 8,702 |
| `polyphony` | 24 | 10,583 | 10,601 |

Both GM runs measured 264.5 Hz for the held middle C in the selected window and passed the note release check. Playback scenarios have functional validation and still need aligned external captures to establish bit-exact PCM agreement.

A targeted SCI simulation verified the retained byte and ERI priority on overrun, rejection of frames while ORER is set or reception is disabled, and reception resuming after the qualified SSR clear. It also checked the TX timer with the SMR clock prescaler. A board-level simulation queued a 22-byte burst without host delays after a GM Reset. The trace recorded all 28 received bytes in order, exactly 32,000 fabric clocks between successive burst frames, and all six chord voices.

An instrumented board simulation forced one overrun at the SCI frame input and exercised the v1.21 ERI firmware. With SSR at `0xe7`, vector 52 entered `0x0000e5` and called `0x0426aa`. The handler read SSR and the retained RDR byte, wrote `0x00` to SSR at `0x0426b5`, and returned through `0x0000e9` with ORER clear and SSR at `0x07`. The handler ran once. A subsequent Note On through the normal FIFO keyed one voice and produced PCM, with final SSR at `0x87`.

The board-level trace also observed simultaneous internal H8 ROM reads and GP wave-ROM reads, with no on-chip ROM address presented to external storage. Reset preserved the loaded image, and a write attempt with reset low had no effect. Rewriting the reset handler with reset held produced the expected illegal-opcode fault. Reloading v1.21 on the same instance restored boot and six-note playback. A synthetic H8 program attempted a write to its own next opcode and executed the original opcode. A wrapper synthesis run with the cores treated as black boxes mapped the 32 KiB on-chip ROM to eight Xilinx `RAMB36E1` cells.

In the chorus/reverb fixture with the original 14.4-second warm-up, the first non-idle stereo sample moved from frame 128,224 to 128,267, 43 frames (672 µs) later. The three Note On bytes completed at 320, 640 and 960 µs after host submission. The pinned Nuked renderer reached onset at frame 128,170 with its own byte pacing. The updated RTL prefix contained 135,680 stereo samples through the first attack and had SHA-256 `76b5421baedcb13a0b2c97138308744c9b69148fea2d974b00be889d3e1cd1ba`.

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

This is an audio-focused, headless model. The board wrapper models the front-panel IRQ completion without a T7934 display or key matrix. The MCU bus executes in clocked byte transfers and the GP processes DSP phases within a synthesis period. Sub-cycle H8 and GP timing, external peripheral pins, and the analog output stage have not been validated. This folder provides standalone simulation without FPGA board integration.
