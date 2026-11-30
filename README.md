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
- `make shadow-test` checks the BIOS copy described below, through the RAM arbiter and cache into a controller model, with CPU and ISA DMA accesses to the copies.
- `make arbiter-test` drives the DDR3 port arbiter with random traffic from the RAM cache, video and SC-55 masters into an in-order controller model. It checks each accepted request's fields and the routing of every ACK. It bounds how many other requests pass a waiting master, two 16-request turns. It also checks that a locked CPU sequence regains the port after at most one other request, and that the owner follows the previous two-master logic while the SC-55 is idle.
- `make resampler-test` feeds the synth resampler test tones at the SC-55 Mk I and Mk II rates and the LA32 rate. Every output must match a bit-exact C++ model. Passband gain is within 0.002 dB, and noise and distortion stay below −85 dBFS, near the 16-bit rounding floor. On the SC-55 rates, tones from 25 kHz upward are rejected by at least 84 dB.
- `make synth-test` runs both synth families behind the synth host, using only the I/O registers and MIDI input, with the ROM window in a DDR3 model at typical and 200-clock latency. It uploads and verifies each image, refuses an image for another model, starts the synth and plays fixtures. The SC-55 plays the core's GM note and 30-note polyphony fixtures and passes that validation's playback checks; the MT-32 2.04, CM-32L 1.00 and MT-32 1.07 play note, polyphony and reverb scenarios whose output must match the Nuked-MT32 reference byte for byte. Every word from the ROM caches is compared with the image, and the run fails on a skipped synthesis frame, a refused MIDI byte or a CPU fault. `SC55_ROMS` and `LA32_ROMS` name your ROM dumps; the defaults are under `firmware/roland`.
- `make mpu-test` runs the MPU-401 in Verilator beside DOSBox Staging's MPU-401 source, fetched at release v0.83.1, checked by SHA-256 and compiled into the testbench, with the same port accesses. Every byte read from 330h and 331h, IRQ 9 after each access, the number of IRQ requests, and every MIDI byte with the access or MPU tick that sent it must match. Each tick must fall due within one clock after DOSBox's time. Ten scenarios (UART mode, reset, a song with a conductor, tempo, clock to host, counters, send data, stop and continue, conductor commands and a 31,250-baud port) and eight random runs of 40,000 accesses use a 2 MHz clock, and a shorter set uses 100 MHz. `make mpu-mutate` breaks the RTL in 30 places and checks that the testbench catches each.
- `make cache-test` runs the RAM cache and write-combining buffer in Verilator against a memory model, behind a controller model with random stalls and latency. It checks every read and the final memory contents, using a 64-line cache and the board's 16,384-line two-way cache. It also counts fabric clocks: a hit answers in its lookup clock, a miss reaches the controller in its lookup clock and answers with the controller's reply, and a store into the buffer answers in its lookup clock.

## Sound and MIDI

The Sound Blaster Pro DSP at 220h sends MIDI bytes with command 38h and in the UART modes entered by commands 34h–37h. A DSP reset leaves UART mode. The MPU-401 at 330h follows the MPU-401 of DOSBox Staging. It starts in intelligent mode, and command 3Fh selects UART mode until the next reset. In intelligent mode its sequencer plays eight tracks and a conductor at the set tempo and timebase: it requests each track's next event (F0h–F7h) and conductor command (F9h), and reports timing overflow (F8h), the end of all tracks (FCh) and clock-to-host ticks (FDh). Commands D0h–D7h and DFh send MIDI and system messages at once, and version, revision, tempo and counter requests are answered. IRQ 9 rises while a reply or request waits to be read. A reset sends All Notes Off and Reset All Controllers on every channel, as DOSBox does.

Both devices share one MIDI output that sends 8N1 at 31,250 baud. Its 16-byte queue sets the DSP busy bit when it fills. The MPU-401 writes through its own 256-byte buffer in front of the queue, and sets its output-busy bit while the buffer is half full, or in UART mode while the queue is full and the buffer empty. The bytes go to the running Roland synth, SC-55 or MT-32 family. The board has no MIDI connector, so DSP commands 30h and 31h have no effect, and the MPU-401 records nothing.

### Roland synths

The board runs one Roland synth at a time from your own ROM dumps: the [SC-55](rtl/audio/sc55/README.md) (Mk I, Mk II, ST) or an [MT-32 family](rtl/audio/mt32/README.md) module (MT-32 with firmware 1.0x or 2.0x, CM-32L, LAPC-I, CM-64 LA part, CM-32LN, LAPC-N, CM-500 LA part). Both cores share the 4 MiB window at E000000 in DDR3, which only the synth host reaches, so switching between the families means uploading the other image. The synth keeps running across CPU resets.

1. On a PC, pack the ROMs with [tools/synth_pack.py](tools/synth_pack.py): `synth_pack.py sc55 ROM_DIRECTORY SC55.PAK`, or `synth_pack.py lapc CONTROL.ROM PCM.ROM REVERB.ROM LAPC.PAK` (also `mt32` for firmware 2.0x, `mt32old` for 1.0x, `cm32l`, `cm64`, `cm32ln`, `lapcn` and `cm500`). The last 16 bytes of the 4 MiB image hold `FP486ROM` and the model.
2. Build the loader with `make dos`, which needs [Open Watcom](https://github.com/open-watcom/open-watcom-v2) in `/opt/watcom`.
3. On the board, run `SYNTH SC55.PAK` or `SYNTH LAPC.PAK`, for example from AUTOEXEC.BAT. It stops the running synth, uploads and verifies the image, sets the Sound Blaster Pro line volume and starts the synth the image names. `/L:n` sets the line volume (0–7, default 6) and `/NV` skips verification. `SYNTH /STATUS` shows the state and `SYNTH /STOP` stops it.

The registers at 530h–53Fh are described in [synth_host.sv](rtl/audio/synth_host.sv). Uploads go through an address register and an auto-incrementing 32-bit data port, which also reads the window back. They are accepted only while the synth is stopped. Starting clears the ROM caches and checks the image's header against the selected model, then copies the SC-55's on-chip ROM images, or the MT-32 family's reverb ROM, from the window into the core and releases its reset. A header that does not match refuses the start.

Reads below 300000h (SC-55 wave ROMs, MT-32 PCM) and above it (SC-55 programs, MT-32 control ROM) each go through a 16 KiB two-way cache of 16-byte lines in block RAM, one DDR3 read per line. The synth has its own DDR3 port, which takes turns with the RAM cache and video.

The synth output enters the Sound Blaster Pro mixer's line input. Register 2Eh sets its level, and the master volume applies as for the other sources. A resampler converts 64 kHz (SC-55 Mk I), 48 MHz / (25 × (slots + 2)), about 66.2 kHz (Mk II and ST), or 32 kHz (MT-32 family) to the 48 kHz HDMI rate, where all sources are mixed. All rates come from the board crystal, so the step between output samples is an exact fraction: 4/3, 40 / (slots + 2) or 2/3. Each output is a 64-tap Kaiser-windowed sinc with weights interpolated between 128 phases, flat to 18 kHz for the SC-55 and to 14 kHz for the 32 kHz LA32 output. The tables are generated by [tools/synth_resampler_coefficients.py](tools/synth_resampler_coefficients.py). A CT1345 mixer reset sets the line volume to 0, which mutes the synth until `SYNTH.EXE` or a mixer program raises it.

`make midi-test` builds a Verilator testbench that drives both devices through their I/O ports. It checks command replies, IRQ 9, busy status while the queue is full, write order across the two devices, and the bits on the 31,250-baud line.

The CPU and ISA DMA use the lower 224 MiB of DDR3, below E000000, as RAM, and SeaBIOS reports that range. The top 32 MiB is device memory that the CPU cannot use as RAM. E000000–E3FFFFF is reserved for the SC-55 ROM window. VGA planar memory starts at F7C0000 and the VESA frame buffer at F800000, which the CPU reaches through the video device. SeaBIOS marks the whole range reserved.

The BIOS and VGA BIOS images are stored in block RAM in the bitstream. Every full CPU reset, at power-on and from the keyboard controller, copies them into DDR3 at F0000 and C0000 and holds the CPU in reset until the copy is done. The copy takes about 1.5 ms of the 10 ms reset. The 486 and the RAM cache then treat both ranges as ordinary write-back memory, so SeaBIOS can update its variables there. ISA DMA reaches them like other memory. The reset vector region at FFFF0000 maps to F0000 but is not cached by the 486. A pulse on SRESET from the Pico does not copy.

The [Pico–FPGA link design](docs/pico-link.md) records the planned wiring, packet framing, and peripheral interfaces. The FPGA's COM1 and keyboard controller are awaiting that link.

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
