# FP-486

Open [`board/qmtech.kicad_pro`](board/qmtech.kicad_pro) in KiCad 10. The imported carrier is the `7628-legend-r2` revision for the QMTECH Kintex-7 module and Raspberry Pi Pico 2 W. It uses JLCPCB’s four-layer 7628 stackup.

## JLCPCB assembly

The PCB contains physical footprint positions and rotations. The [assembly BOM](board/jlcpcb/Carrier-BOM.csv) records the selected parts and designators, and the [CPL generator](board/jlcpcb/generate_cpl.py) applies the JLC package-origin and rotation offsets to the PCB coordinates. When a footprint moves in KiCad, regenerate the CPL to carry that move into the upload. For a placement correction specific to JLC’s package, update the offset in the generator.

Run this from the repository root with a Python installation that can import KiCad’s `pcbnew` module.

```sh
python3 board/jlcpcb/generate_cpl.py
```

Upload `board/jlcpcb/Carrier-BOM.csv` and the generated `board/jlcpcb/Carrier-CPL.csv` with Gerbers exported from the same board revision. Save fabrication exports under `board/production/`.

## Build the BIOS and FPGA

`rtl/` contains the 486 Wishbone design. `firmware/seabios/` contains SeaBIOS and SeaVGABIOS, with the board configuration in `firmware/seabios.config`.

Clone with `git clone --recurse-submodules <repo-url>`. In an existing checkout, run `git submodule update --init --recursive` to fetch the pinned FPGA and Pico dependencies.

The build uses GNU Make with grouped target support, an x86-targeting GCC and GNU binutils, and Python 3. The bitstream also requires Vivado with Kintex-7 support and a license for the `xc7k325tffg676-1`.

- `make -j24 bios` produces `build/bios/boot.mem` and `build/bios/vga.mem`.
- `make -j24 bitstream` builds both BIOS images and the FPGA bitstream for FP-486. Set `VIVADO` to the executable path if Vivado is outside `PATH`.
- The build keeps its post-synthesis and routed checkpoints in the build directory and uses them for the next build: synthesis and place-and-route reuse what did not change, and Vivado falls back to its full algorithms where reuse would be low. A result that misses timing is placed and routed again from scratch. A fresh checkout or a deleted build directory runs the full flow. The configuration options are written by `tools/bitstream.tcl` from the routed checkpoint, so changing them rewrites only the bitstream.
- `make program` loads the bitstream into the FPGA until the next power cycle, and `make flash` writes it to the core board's S25FL256L configuration flash and verifies it. Both use openFPGALoader through the Pico's DirtyJTAG (`JTAG_CABLE`, `JTAG_FREQ`). The bitstream reads the flash over four data lines at 50 MHz, so the BIOS starts about 0.3 s after power-on instead of after 15 s on one data line. Quad reads need the flash's quad-enable bit, which QMTECH sets at the factory. A board that does not configure from flash has the bit clear; openFPGALoader cannot set it on the S25FL256L.
- `make shadow-test` checks the BIOS copy described below, through the RAM arbiter and cache into a controller model, with CPU and ISA DMA accesses to the copies.
- `make dma-test` runs both ISA DMA controllers in Verilator behind the I/O decode, the RAM arbiter and a RAM cache, with a model of the 486 bridge's snoop handshake and a DDR3 controller model with random stalls and latency. An 8237A model follows every register access and transfer: each register read, each transferred byte and word, and terminal count must match it, and every transfer the model allows must happen. Directed runs check that sequential reads and writes take exactly one snoop per 16-byte line, that a program polling the count finds written data at once, that an idle line is written back, and that reprogramming a channel drops its fetched line. Random runs program every transferring channel with random modes, directions, counts, addresses and pages, with devices requesting at random rates, while the CPU polls registers and accesses memory; a fuzz phase writes and reads every DMA port with random byte enables. Each line operation must take one snoop and one RAM access per 32-bit word it carries, every byte written back must match the memory model, and so must all memory read through the CPU at the end. Eight seeds run in parallel. `make dma-mutate` breaks the RTL in 29 places and checks that the testbench catches each.
- `make arbiter-test` drives the DDR3 port arbiter with random traffic from the RAM cache, video and SC-55 masters into an in-order controller model. It checks each accepted request's fields and the routing of every ACK. It bounds how many other requests pass a waiting master, two 16-request turns. It also checks that a locked CPU sequence regains the port after at most one other request, and that the owner follows the previous two-master logic while the SC-55 is idle.
- `make resampler-test` feeds the synth resampler test tones at the SC-55 Mk I and Mk II rates and the LA32 rate. Every output must match a bit-exact C++ model. Passband gain is within 0.002 dB, and noise and distortion stay below −85 dBFS, near the 16-bit rounding floor. On the SC-55 rates, tones from 25 kHz upward are rejected by at least 84 dB.
- `make sb-resampler-test` drives the Sound Blaster resampler from a model of the DSP's frame timing, a phase accumulator at rates from 3.9 kHz to 46 kHz, and requests outputs at 48 kHz. Every output must match a bit-exact C++ model. Tones from 0.05 to 0.45 of the input rate have passband gain within 0.01 dB, noise and distortion below −86 dBFS and images above the input Nyquist frequency at least 90 dB down; a sweep with rate changes and dac_valid up to three clocks off dac_phase must track the ideal waveform as closely. Gaps between DMA blocks, a pause, the end of a stream and a restart must follow the ideal interpolation of the DSP's held output, direct DAC writes must reach the output at once, and a DSP whose accumulator stops or restarts between blocks must still give a continuous output.
- `make media-keys-test` sends random keyboard traffic with volume keys, scan-set changes and resets through the volume key filter and checks the bytes reaching the i8042, the volume steps and the mute against a model. `make sb-test` checks the steps in the mixer registers.
- `make mixer-test` checks the HDMI mix arithmetic against a bit-exact C++ model with random sources and CT1745 settings, then each volume level against −62 dB to 0 dB in 2 dB steps, the the mute, the output gain, the line switches, bass and treble against the designed shelves, the SB Pro filter and saturation.
- `make synth-test` runs both synth families behind the synth host, using only the I/O registers and MIDI input, with the ROM window in a DDR3 model at typical and 200-clock latency. It uploads and verifies each image, refuses an image for another model, starts the synth and plays fixtures. The SC-55 plays the core's GM note and 30-note polyphony fixtures and passes that validation's playback checks; the MT-32 2.04, CM-32L 1.00 and MT-32 1.07 play note, polyphony and reverb scenarios whose output must match the Nuked-MT32 reference byte for byte. Every word from the ROM caches is compared with the image, and the run fails on a skipped synthesis frame, a refused MIDI byte or a CPU fault. `SC55_ROMS` and `LA32_ROMS` name your ROM dumps; the defaults are under `firmware/roland`.
- `make mpu-test` runs the MPU-401 in Verilator beside DOSBox Staging's MPU-401 source, fetched at release v0.83.1, checked by SHA-256 and compiled into the testbench, with the same port accesses. Every byte read from 330h and 331h, IRQ 9 after each access, the number of IRQ requests, and every MIDI byte with the access or MPU tick that sent it must match. Each tick must fall due within one clock after DOSBox's time. Ten scenarios (UART mode, reset, a song with a conductor, tempo, clock to host, counters, send data, stop and continue, conductor commands and a 31,250-baud port) and eight random runs of 40,000 accesses use a 2 MHz clock, and a shorter set uses 100 MHz. `make mpu-mutate` breaks the RTL in 30 places and checks that the testbench catches each.
- `make sb-test` runs the Sound Blaster DSP and CT1745 mixer (`sb_dsp.sv`, `sb_mixer.sv`) in Verilator beside DOSBox Staging's Sound Blaster, fetched at the same release, checked by SHA-256 and compiled into the testbench, as an SB 2.0, an SB Pro 2 and an SB16. The two take the same port accesses and the same DMA memory. Every byte read, the pending 8-bit and 16-bit interrupts before each access and the number of each raised, every DMA unit read or written, every output frame and direct DAC write, the frame rate and every MIDI byte must match. Eleven scenarios per card (detection, 8-bit, SB Pro stereo, high-speed, ADPCM, 16-bit, pause, interrupts, input, speaker, MIDI), a configuration-register check and eight random runs of 3,000 operations per card run at 100 MHz. The exceptions, where the RTL follows Creative's documentation or the card where DOSBox has an artefact of its emulation, are listed in `rtl/io/sim/sb_tb.cpp`. `make sb-mutate` breaks the RTL in 64 places and checks that the testbench catches each.
- `make cache-test` runs the RAM cache and write-combining buffer in Verilator against a memory model, behind a controller model with random stalls and latency. It checks every read and the final memory contents, using a 64-line cache and the board's 16,384-line two-way cache. It also counts fabric clocks: a hit answers in its lookup clock, a miss reaches the controller in its lookup clock and answers with the controller's reply, and a store into the buffer answers in its lookup clock.

## Sound and MIDI

### Sound Blaster

The board has a Sound Blaster 16 at 220h with its OPL3 at 388h and 220h–223h, IRQ 5, 8-bit DMA 1 and 16-bit DMA 5 (`BLASTER=A220 I5 D1 H5 P330 T6`). `SBCFG.EXE` ([firmware/dos/sbcfg.c](firmware/dos/sbcfg.c), built by `make dos`) switches it to a Sound Blaster Pro 2 (`/T:4`, DSP 3.02) or a Sound Blaster 2.0 (`/T:3`, DSP 2.01) for games that do not get along with an SB16, and selects the IRQ (`/I:` 2, 5, 7 or 10), the 8-bit DMA (`/D:` 0, 1 or 3) and the 16-bit DMA (`/H:` 5, 6 or 7, or the 8-bit channel to move 16-bit samples over it). Without arguments it prints the setting and the matching BLASTER line. The setting lives in a board register at 52Ch and survives reboots; power-on restores the defaults. Mixer registers 80h and 81h read and change the IRQ and DMA channels too, as on later SB16s. Each card type answers the DSP commands of that card as DOSBox Staging does, with the exceptions listed in `rtl/io/sim/sb_tb.cpp`. The mixer is a CT1745 in every card type: the SB Pro registers keep working and map onto it, so the SB Pro and SB 2.0 modes are a superset of those cards. The SB Pro's output filter (mixer register 0Eh) applies only in SB Pro 2 mode. Recording delivers silence, since the board has no analog input.

DSP output frames reach the 48 kHz HDMI mix through a resampler: the DSP times its frames with a phase accumulator in the bus clock, so the position of every 48 kHz output between two frames is exact, and a 128-tap Kaiser-windowed sinc interpolates there at any rate from 4 kHz to 45.5 kHz. The mix applies the CT1745's volumes (2 dB steps from −62 dB to 0 dB), output gain, bass and treble shelves and line switches, and the mixer resets to Creative's levels: master, voice and FM at −14 dB, line at 0.

The keyboard's volume keys work without a driver. Volume Up and Down step the mixer's master volume (30h and 31h, which 22h and 02h also read) by 2 dB, each channel held between −62 dB and 0 dB, so mixer programs and games see the new level. A key held down keeps stepping at the typematic rate. The CT1745 has no master mute, so Mute silences the HDMI output separately; a second press or a volume key unmutes. A mixer reset or CPU reset returns the master volume to −14 dB and leaves the mute alone. [rtl/io/media_keys.sv](rtl/io/media_keys.sv) takes the keys' scan set 2 sequences out of the keyboard stream before the i8042, so DOS programs never see them. Programs that switch the keyboard to scan set 1 or 3 receive the keys unchanged and lose the volume control until the keyboard returns to set 2. A USB keyboard's volume keys use a separate HID report the Pico does not forward, so they have no effect.

### MIDI

The Sound Blaster DSP at 220h sends MIDI bytes with command 38h and in the UART modes entered by commands 34h–37h. A DSP reset leaves UART mode. The MPU-401 at 330h follows the MPU-401 of DOSBox Staging. It starts in intelligent mode, and command 3Fh selects UART mode until the next reset. In intelligent mode its sequencer plays eight tracks and a conductor at the set tempo and timebase: it requests each track's next event (F0h–F7h) and conductor command (F9h), and reports timing overflow (F8h), the end of all tracks (FCh) and clock-to-host ticks (FDh). Commands D0h–D7h and DFh send MIDI and system messages at once, and version, revision, tempo and counter requests are answered. IRQ 9 rises while a reply or request waits to be read. A reset sends All Notes Off and Reset All Controllers on every channel, as DOSBox does.

Both devices share one MIDI output that sends 8N1 at 31,250 baud. Its 16-byte queue sets the DSP busy bit when it fills. The MPU-401 writes through its own 256-byte buffer in front of the queue, and sets its output-busy bit while the buffer is half full, or in UART mode while the queue is full and the buffer empty. A reset drops the bytes still waiting in the buffer before queuing its device reset, so back-to-back resets leave the busy bit clear; Doom's DMX driver gives up on the MPU-401 when it is still set about 10 ms after a reset. The bytes go to the running Roland synth, SC-55 or MT-32 family. The board has no MIDI connector, so DSP commands 30h and 31h have no effect, and the MPU-401 records nothing.

### Roland synths

The board runs one Roland synth at a time from your own ROM dumps: the [SC-55](rtl/audio/sc55/README.md) (Mk I, Mk II, ST) or an [MT-32 family](rtl/audio/mt32/README.md) module (MT-32 with firmware 1.0x or 2.0x, CM-32L, LAPC-I, CM-64 LA part, CM-32LN, LAPC-N, CM-500 LA part). Both cores share the 4 MiB window at E000000 in DDR3, which only the synth host reaches, so switching between the families means uploading the other image. The synth keeps running across CPU resets.

1. On a PC, pack the ROMs with [tools/synth_pack.py](tools/synth_pack.py): `synth_pack.py sc55 ROM_DIRECTORY SC55.PAK`, or `synth_pack.py lapc CONTROL.ROM PCM.ROM REVERB.ROM LAPC.PAK` (also `mt32` for firmware 2.0x, `mt32old` for 1.0x, `cm32l`, `cm64`, `cm32ln`, `lapcn` and `cm500`). The last 16 bytes of the 4 MiB image hold `FP486ROM` and the model.
2. Build the loader with `make dos`, which needs [Open Watcom](https://github.com/open-watcom/open-watcom-v2) in `/opt/watcom`.
3. On the board, run `SYNTH SC55.PAK` or `SYNTH LAPC.PAK`, for example from AUTOEXEC.BAT. It stops the running synth, uploads and verifies the image, sets the Sound Blaster line volume and starts the synth the image names. `/L:n` sets the line volume (0–7, default 6) and `/NV` skips verification. `SYNTH /STATUS` shows the state and `SYNTH /STOP` stops it.

The registers at 530h–53Fh are described in [synth_host.sv](rtl/audio/synth_host.sv). Uploads go through an address register and an auto-incrementing 32-bit data port, which also reads the window back. They are accepted only while the synth is stopped. Starting clears the ROM caches and checks the image's header against the selected model, then copies the SC-55's on-chip ROM images, or the MT-32 family's reverb ROM, from the window into the core and releases its reset. A header that does not match refuses the start.

Reads below 300000h (SC-55 wave ROMs, MT-32 PCM) and above it (SC-55 programs, MT-32 control ROM) each go through a 16 KiB two-way cache of 16-byte lines in block RAM, one DDR3 read per line. The synth has its own DDR3 port, which takes turns with the RAM cache and video.

The synth output enters the Sound Blaster mixer's line input. Register 2Eh (or 38h/39h) sets its level, and the master volume applies as for the other sources. A resampler converts 64 kHz (SC-55 Mk I), 48 MHz / (25 × (slots + 2)), about 66.2 kHz (Mk II and ST), or 32 kHz (MT-32 family) to the 48 kHz HDMI rate, where all sources are mixed. All rates come from the board crystal, so the step between output samples is an exact fraction: 4/3, 40 / (slots + 2) or 2/3. Each output is a 64-tap Kaiser-windowed sinc with weights interpolated between 128 phases, flat to 18 kHz for the SC-55 and to 14 kHz for the 32 kHz LA32 output. The tables are generated by [tools/synth_resampler_coefficients.py](tools/synth_resampler_coefficients.py). A mixer reset sets the line volume to 0, which mutes the synth until `SYNTH.EXE` or a mixer program raises it.

`make midi-test` builds a Verilator testbench that drives both devices through their I/O ports. It checks command replies, IRQ 9, busy status while the queue is full, write order across the two devices, and the bits on the 31,250-baud line.

The CPU and ISA DMA use the lower 224 MiB of DDR3, below E000000, as RAM, and SeaBIOS reports that range. The top 32 MiB is device memory that the CPU cannot use as RAM. E000000–E3FFFFF is reserved for the SC-55 ROM window. VGA planar memory starts at F7C0000 and the VESA frame buffer at F800000, which the CPU reaches through the video device. SeaBIOS marks the whole range reserved.

Both AT DMA controllers are present: channels 0–3 at 00h–0Fh and 4–7 at C0h–DEh, with their page registers at 81h–8Fh. Channel 4 cascades, and the word channels 5–7 move 16-bit words within 128 KiB pages. Each controller buffers one 16-byte line. Transfers from memory are served from a fetched line, and transfers to memory are collected in the line and written back when the transfer leaves it, at terminal count, when the channel is reprogrammed, when a program reads its address or count or the status register, and after 4 µs without a new byte. The CPU is held and snooped once per line instead of once per transfer. Memory that the CPU changes inside a line already fetched is seen by the DMA only after the next fetch, and reprogramming the channel drops the fetched line.

The BIOS and VGA BIOS images are stored in block RAM in the bitstream. Every full CPU reset, at power-on and from the keyboard controller, copies them into DDR3 at F0000 and C0000 and holds the CPU in reset until the copy is done. The copy takes about 1.5 ms of the 10 ms reset. The 486 and the RAM cache then treat both ranges as ordinary write-back memory, so SeaBIOS can update its variables there. ISA DMA reaches them like other memory. The reset vector region at FFFF0000 maps to F0000 but is not cached by the 486. A pulse on SRESET from the Pico does not copy.

The [Pico–FPGA link](docs/pico-link.md) routes COM1, keyboard, mouse, RTC, HDMI DDC, and soft reset at 50 MHz. See the [hardware acceptance steps](docs/pico-link.md#hardware-acceptance) for programming and verification.

## Pico USB bring-up

Run `make -j24 pico` to produce `build/pico/fp486.uf2`. The build uses CMake, the Arm GNU toolchain and a host C++ compiler. It uses the pinned Pico SDK, Pico DirtyJTAG and Pico-PIO-USB submodules. If a compatible `picotool` is unavailable, the SDK builds its UF2 conversion tool from the picotool submodule. Use a USB-enabled installation of `picotool` to flash the Pico.

The firmware builds with one guest USB CDC serial port by default. Set `FP486_SERIAL_PORTS` to 0–3 in the CMake cache to choose how many guest ports to expose alongside the console.

```sh
cmake -S firmware/pico -B build/pico -DFP486_SERIAL_PORTS=3
make -j24 pico
```

If `build/pico` was configured against an installed SDK, run `cmake --fresh -S firmware/pico -B build/pico` once before building.

Load the first image in BOOTSEL mode with `picotool load -v -x build/pico/fp486.uf2`. The service USB port exposes a serial console, DirtyJTAG and the Pico reset interface. Open the console with `picocom --baud 115200 /dev/ttyACM0`.

- `scan` lists nearby 2.4 GHz access points with channel and signal strength.
- `connect` prompts for an SSID and a WPA2 passphrase and starts association in the background. Leave the passphrase empty for an open network. The console hides it as you type. The Pico keeps network settings in RAM until reboot.
- `status` shows link state and the assigned IPv4 address. Ping that address from another host on the same network to check connectivity.
- `disconnect` leaves the network.
- `wlan` shows the MAC address, mode, and frame counters. The default `wlan dhcp` mode gives the Pico its own IP address. Select `wlan raw` and reconnect to exercise the Ethernet queues with `wlan rx` and `wlan tx`. The transmit command accepts a hex Ethernet frame without an FCS.
- `usb` shows the VID, PID and speed of devices enumerated on the two carrier USB-A host ports. USB-A0 uses GP21 (D+) and GP20 (D−). USB-A1 uses GP27 (D+) and GP26 (D−). The carrier supplies power to the USB-A ports.
- `rtc` reads the RX8130CE on the powered carrier. Set it with `rtc set YYYY-MM-DD HH:MM:SS`. A successful write enables CR2032 backup and clears the oscillator-stop flag.
- `serial` shows the guest CDC ports and their line settings. Use `serial 1 loop` to echo data on COM1's separate USB port, and `serial 1 data` to return it to data mode. The ports share the full-speed USB connection.
- `hdmi` shows monitor hot-plug status. `hdmi edid 0` reads the base EDID block, and higher block numbers read extensions.
- `sreset` pulses the 486's active-high SRESET input for 1 ms on GP8.
- `ps2 kbd` and `ps2 mouse` show the active source and queued bytes. The first USB boot keyboard and first USB boot mouse take over their matching PS/2 streams while attached. The USB adapter emits keyboard scan set 2 and standard three-button mouse packets. Append a two-digit hex byte to send a device command. For example, `ps2 mouse f4` enables mouse reporting and `ps2 kbd ed 07` sends the keyboard LED command and its parameter. Read the port again for later replies and input.

The [serial console bring-up plan](docs/pico-link.md#serial-console-bring-up) lists the diagnostics planned for each peripheral.

With the carrier powered, run `openFPGALoader -c dirtyJtag --detect --freq 1000000` to detect the Kintex-7. JTAG uses GP15 (TCK), GP11 (TDI), GP14 (TDO), and GP10 (TMS), as wired on the carrier. Pico-PIO-USB runs with a 120 MHz system clock. At that clock, a 16 MHz request gives a 15 MHz JTAG shift clock with the upstream PIO divider.

For later updates, target the running firmware by its DirtyJTAG USB ID. The reset interface takes it into BOOTSEL and the serial port reappears after the update.

```sh
picotool load -v -x -f --vid 0x1209 --pid 0xc0ca build/pico/fp486.uf2
```
