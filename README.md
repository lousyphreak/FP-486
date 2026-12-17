# FP-486

FP-486 is a Kintex-7 FPGA motherboard, PCI chipset, and peripheral suite for a real **3.3 V PGA-169 486 CPU**. A custom 4-layer carrier PCB pairs a QMTECH XC7K325T DDR3 FPGA core board with a Raspberry Pi Pico 2 W and exposes HDMI (720p video + 48 kHz audio), microSD storage, dual PS/2, dual USB-A host (translated to PS/2), 2.4 GHz Wi-Fi (bridged as a PCI NE2000), RTC with CR2032 backup, and USB-C service serial / DirtyJTAG.

**Implemented hardware:**
- **CPU & RAM:** Real 3.3 V 486 (PGA-169) at 33.3 MHz (or 40 MHz overclock), 224 MiB DDR3 RAM behind a 2-way 256 KiB write-back/write-combining cache, AT dual 8237A ISA DMA with hardware cache snooping, i440FX + PIIX3 PCI chipset, SeaBIOS loaded from quad-SPI configuration flash.
- **Video:** S3 ViRGE/DX (86C375) 2D/3D PCI accelerator (`VIDEO=virge`, default, requires user-supplied S3 BIOS) or standalone VGA/VESA (`VIDEO=vga`, SeaVGABIOS), scaled to 1280×720 60 Hz HDMI.
- **Storage:** Primary IDE ATA-4 hard disk + SFF-8038i bus-master DMA (`HDD.IMG`), secondary IDE ATAPI CD-ROM with CD-DA audio (`CD.CUE`/`CD.ISO`), and 82077AA floppy controller (`FDD.IMG`), all backed by contiguous images on a FAT32 microSD card.
- **Sound & MIDI:** Switchable Sound Blaster 16 / Pro 2 / 2.0 DSP + CT1745 mixer + OPL3, intelligent-mode MPU-401, PC speaker, and cycle-accurate Roland SC-55 (Mk I/Mk II/ST) and MT-32 / CM-32L / LAPC-I synths (from user-supplied ROM dumps), resampled and mixed into 48 kHz HDMI audio.
- **I/O & Network:** Realtek RTL8029AS (PCI NE2000) bridged over the Pico 2 W's Wi-Fi radio, COM1 16550 UART over USB CDC, dedicated BIOS serial console, RX8130CE battery-backed RTC, and DOS (`FP486.EXE`) + Windows 95/98 (`FP486W.EXE`) control utilities.

**Contents:** [Carrier board & BOM](#carrier-board) · [Build the BIOS and FPGA](#build-the-bios-and-fpga) · [Disks & CD-ROM](#disks) · [PCI](#pci) · [Video](#video) · [Network](#network) · [Sound and MIDI](#sound-and-midi) · [Pico USB bring-up](#pico-usb-bring-up) · [License](#license)

## Carrier board

> **Hardware warnings (read before building or powering on):**
> - **3.3 V CPUs only:** The CPU socket runs on a fixed **+3.39 V** rail wired directly to Kintex-7 3.3 V I/O with no 5 V regulator or level shifters (`board/power.kicad_sch`). Fit only 3.3 V 486 CPUs (e.g. 3.3 V DX4, Am5x86, W-grade 3.30–3.60 V parts); **do not fit a 5 V 486DX/DX2**.
> - **15 V USB-C PD required:** `J1` negotiates a 15 V USB-C PD contract via `CYPD3177`.
> - **PCB rev `7628-legend-r2` errata:** Read [board/ERRATA.md](board/ERRATA.md) before ordering or assembling—the current revision has a documented `SY8205FCC` buck whine and a verified `C_ff` rework.

Open [`board/qmtech.kicad_pro`](board/qmtech.kicad_pro) in KiCad 10. The carrier is the `7628-legend-r2` revision for the QMTECH XC7K325T DDR3 module and Raspberry Pi Pico 2 W, using JLCPCB’s four-layer 7628 stackup. A 3D-printable enclosure (FreeCAD scripts, `.FCStd` assemblies, and `.stl` parts) lives in [`board/housing/`](board/housing/).

### JLCPCB assembly and non-SMT parts

The PCB contains physical footprint positions and rotations. The [assembly BOM](board/jlcpcb/Carrier-BOM.csv) records the JLCPCB-assembled SMT parts and designators, and the [CPL generator](board/jlcpcb/generate_cpl.py) applies the JLC package-origin and rotation offsets to the PCB coordinates. When a footprint moves in KiCad, regenerate the CPL to carry that move into the upload. For a placement correction specific to JLC’s package, update the offset in the generator.

Run this from the repository root with a Python installation that can import KiCad’s `pcbnew` module.

```sh
python3 board/jlcpcb/generate_cpl.py
```

Upload `board/jlcpcb/Carrier-BOM.csv` and the generated `board/jlcpcb/Carrier-CPL.csv` with Gerbers exported from the same board revision. Save fabrication exports under `board/production/`.

**Additional modules and through-hole parts not in `Carrier-BOM.csv`:**

| Designator | Part | Notes |
| --- | --- | --- |
| `U4` | QMTECH Kintex-7 `XC7K325T` DDR3 Core Board | 256 MiB DDR3, S25FL256L quad-SPI flash, 2× 64-pin headers |
| `A1` | Raspberry Pi Pico 2 W | Mounted with THT headers + USB wire pads |
| `U1` | PGA-169 ZIF socket + 3.3 V 486 CPU | 3.3 V parts only; fit a heatsink / 12 V fan (`J8`/`J9`) |
| `J6` | CUI `UJ2-ADH-1-TH` | Stacked dual horizontal USB-A host connector |
| `SW3`, `SW4` | `200MSP1T1B1M2QE` | Toggle switches |
| `SW1`, `SW2` | 1×3 2.54 mm header / slide power switch | `SW2` fits a flush-mounted `12D00G` for the switch enclosure lid |
| `BT1` | CR2032 coin cell | RTC backup battery |

## Build the BIOS and FPGA

`rtl/` contains the 486 Wishbone design. `firmware/seabios/` contains SeaBIOS 1.17.0 and SeaVGABIOS with board-specific additions (`src/fw/qmtech486.*`, `src/hw/qmtech_sd.c`, `src/hw/qmtech_cue.h`, `vgasrc/qmtechvga.*`) and board configuration in `firmware/seabios.config`.

`VIDEO` picks the graphics at build time, for both `bios` and `bitstream`: `virge` (the default) builds the S3 ViRGE/DX, `vga` the earlier VGA with its VESA extension ([Video](#video)). To build a bootable BIOS without any proprietary ROMs, pass `VIDEO=vga`.

Clone with `git clone --recurse-submodules <repo-url>`. In an existing checkout, run `git submodule update --init --recursive` to fetch the pinned FPGA and Pico dependencies.

**Prerequisites:**
- **BIOS (`make bios`):** GNU Make 4.3+ (grouped targets), x86-targeting GCC and GNU binutils, Python 3.
- **FPGA bitstream (`make bitstream`):** Everything above plus `clang`, `ld.lld`, `llvm-objcopy`, and `llvm-size` with RISC-V support (to build `firmware/cdrom` for the embedded PicoRV32), and AMD Vivado with Kintex-7 support and a license covering `xc7k325tffg676-1` (not included in Vivado Standard Edition).
- **Flashing (`make program`, `make flash`):** `openFPGALoader`.
- **Pico firmware (`make pico`):** CMake, Arm GNU toolchain (`arm-none-eabi-gcc`), host C++ compiler, and USB-enabled `picotool`.
- **DOS / Windows tools (`make dos`, `make win`):** [Open Watcom v2](https://github.com/open-watcom/open-watcom-v2) (`WATCOM`, default `/opt/watcom`), plus `mkfs.fat` and `mtools` (`mcopy`) for `FP486W.IMG`.
- **Simulation & tests (`make test`, `make fp486-test`, etc.):** Verilator, C/C++20 compiler, `curl`, `unzip`, `sha256sum`, `mkfs.fat`, `mtools`, `fsck.fat`; `libusb-1.0` and `pkg-config` for `make pico-link`.

- `make -j$(nproc) bios` builds SeaBIOS and packs it with the video BIOS into `build/bios/firmware.bin` for the flash's firmware area ([tools/flash_image.py](tools/flash_image.py)). The ViRGE's BIOS is S3's own, which is copyrighted and kept outside the repository: `VIRGE_BIOS` names the image, by default `rtl/video/virge/bios/86c375_1.bin` (see [its README](rtl/video/virge/README.md#video-bios) for the images and checksums). With `VIDEO=vga` the image is `build/bios/firmware-vga.bin`, with SeaVGABIOS (no proprietary files needed).
- `make -j$(nproc) bitstream` builds the CD-ROM firmware and the FPGA bitstream for FP-486, which does not contain the BIOS. Set `VIVADO` to the executable path if Vivado is outside `PATH`. The ViRGE build goes to `build/wb-100-div-3-cache-assoc/`, the VGA build to the same name with `-vga`.
- `make test` runs the full suite of non-ROM simulation and host tests listed below (and `make clean` removes `build/`).
- Place and route runs Vivado's default directives first and repeats with the exploring directives, from the optimized netlist, only if that misses timing. Expected warnings from vendored code and a few deliberate constructs are lowered to INFO by `tools/messages.tcl`, so the log shows only warnings that need attention. The configuration options are written by `tools/bitstream.tcl` from the routed checkpoint, so changing them rewrites only the bitstream.
- `make program` loads the bitstream into the FPGA until the next power cycle, and `make flash` writes it and the firmware area to the core board's S25FL256L configuration flash and verifies them. `make flash-firmware` writes only the firmware area, so a new BIOS needs no Vivado run; the FPGA reloads afterwards. Both use openFPGALoader through the Pico's DirtyJTAG (`JTAG_CABLE`, `JTAG_FREQ`). The bitstream reads the flash over four data lines at 50 MHz, so the BIOS starts about 0.3 s after power-on instead of after 15 s on one data line. Quad reads need the flash's quad-enable bit, which QMTECH sets at the factory. A board that does not configure from flash has the bit clear; openFPGALoader cannot set it on the S25FL256L.
- `make loader-test` checks the firmware load described below against a SPI flash model, through the RAM arbiter and cache into a controller model, with CPU and ISA DMA accesses to the loaded images.
- `make dma-test` runs both ISA DMA controllers in Verilator behind the I/O decode, the RAM arbiter and a RAM cache, with a model of the 486 bridge's snoop handshake and a DDR3 controller model with random stalls and latency. An 8237A model follows every register access and transfer: each register read, each transferred byte and word, and terminal count must match it, and every transfer the model allows must happen. Directed runs check that sequential reads and writes take exactly one snoop per 16-byte line, that a program polling the count finds written data at once, that an idle line is written back, and that reprogramming a channel drops its fetched line. Random runs program every transferring channel with random modes, directions, counts, addresses and pages, with devices requesting at random rates, while the CPU polls registers and accesses memory; a fuzz phase writes and reads every DMA port with random byte enables. Each line operation must take one snoop and one RAM access per 32-bit word it carries, every byte written back must match the memory model, and so must all memory read through the CPU at the end. Eight seeds run in parallel. `make dma-mutate` breaks the RTL in 29 places and checks that the testbench catches each.
- `make arbiter-test` drives the DDR3 port arbiter with random traffic from the RAM cache, video and SC-55 masters into an in-order controller model. It checks each accepted request's fields and the routing of every ACK. It bounds how many other requests pass a waiting master, two 16-request turns. It also checks that a locked CPU sequence regains the port after at most one other request, and that the owner follows the previous two-master logic while the SC-55 is idle.
- `make resampler-test` feeds the synth resampler test tones at the SC-55 Mk I and Mk II rates and the LA32 rate. Every output must match a bit-exact C++ model. Passband gain is within 0.002 dB, and noise and distortion stay below −85 dBFS, near the 16-bit rounding floor. On the SC-55 rates, tones from 25 kHz upward are rejected by at least 84 dB.
- `make sb-resampler-test` drives the Sound Blaster resampler from a model of the DSP's frame timing, a phase accumulator at rates from 3.9 kHz to 46 kHz, and requests outputs at 48 kHz. Every output must match a bit-exact C++ model. Tones from 0.05 to 0.45 of the input rate have passband gain within 0.01 dB, noise and distortion below −86 dBFS and images above the input Nyquist frequency at least 90 dB down; a sweep with rate changes and dac_valid up to three clocks off dac_phase must track the ideal waveform as closely. Gaps between DMA blocks, a pause, the end of a stream and a restart must follow the ideal interpolation of the DSP's held output, direct DAC writes must reach the output at once, and a DSP whose accumulator stops or restarts between blocks must still give a continuous output.
- `make pci-test` runs the PCI configuration space behind the I/O decode with random configuration traffic: dword and partial accesses to CF8h, every lane of CFCh–CFFh, missing functions and buses, and BAR4 moving the bus master's block around, also over other devices' ports. Every read must match a model of the four functions, and the bus master's block and the network card's must decode exactly while their command bits are set.
- `make net-test` runs the RTL8029 network card, the Pico mailbox and the link PHY against a pin-level model of the Pico that answers each exchange as `firmware/pico/net.c` does, with an NE2000 driver on the bus. It checks the PROM, the IDs and the EEPROM, remote DMA round trips at each width, frames sent with and without a WLAN link, 120 received frames through the address, broadcast, multicast-hash and promiscuous filters with runts, ring wraps and a full ring, the WLAN command channel, and recovery from a Pico that stops answering. Four seeds run in parallel.
- `make media-keys-test` sends random keyboard traffic with volume keys, scan-set changes and resets through the volume key filter and checks the bytes reaching the i8042, the volume steps and the mute against a model. `make sb-test` checks the steps in the mixer registers.
- `make mixer-test` checks the HDMI mix arithmetic against a bit-exact C++ model with random sources and CT1745 settings, then each volume level against −62 dB to 0 dB in 2 dB steps, the mute, the output gain, the line switches, bass and treble against the designed shelves, the SB Pro filter and saturation.
- `make synth-test` runs both synth families behind the synth host, using only the I/O registers and MIDI input, with the ROM window in a DDR3 model at typical and 200-clock latency. It uploads and verifies each image, refuses an image for another model, starts the synth and plays fixtures. The SC-55 plays the core's GM note and 30-note polyphony fixtures and passes that validation's playback checks; the MT-32 2.04, CM-32L 1.00 and MT-32 1.07 play note, polyphony and reverb scenarios whose output must match the Nuked-MT32 reference byte for byte. Every word from the ROM caches is compared with the image, and the run fails on a skipped synthesis frame, a refused MIDI byte or a CPU fault. `SC55_ROMS` and `LA32_ROMS` name your ROM dumps; the defaults are under `firmware/roland`.
- `make mpu-test` runs the MPU-401 in Verilator beside DOSBox Staging's MPU-401 source, fetched at release v0.83.1, checked by SHA-256 and compiled into the testbench, with the same port accesses. Every byte read from 330h and 331h, IRQ 9 after each access, the number of IRQ requests, and every MIDI byte with the access or MPU tick that sent it must match. Each tick must fall due within one clock after DOSBox's time. Ten scenarios (UART mode, reset, a song with a conductor, tempo, clock to host, counters, send data, stop and continue, conductor commands and a 31,250-baud port) and eight random runs of 40,000 accesses use a 2 MHz clock, and a shorter set uses 100 MHz. `make mpu-mutate` breaks the RTL in 30 places and checks that the testbench catches each.
- `make sb-test` runs the Sound Blaster DSP and CT1745 mixer (`sb_dsp.sv`, `sb_mixer.sv`) in Verilator beside DOSBox Staging's Sound Blaster, fetched at the same release, checked by SHA-256 and compiled into the testbench, as an SB 2.0, an SB Pro 2 and an SB16. The two take the same port accesses and the same DMA memory. Every byte read, the pending 8-bit and 16-bit interrupts before each access and the number of each raised, every DMA unit read or written, every output frame and direct DAC write, the frame rate and every MIDI byte must match. Eleven scenarios per card (detection, 8-bit, SB Pro stereo, high-speed, ADPCM, 16-bit, pause, interrupts, input, speaker, MIDI), a configuration-register check and eight random runs of 3,000 operations per card run at 100 MHz. The exceptions, where the RTL follows Creative's documentation or the card where DOSBox has an artefact of its emulation, are listed in `rtl/io/sim/sb_tb.cpp`. `make sb-mutate` breaks the RTL in 64 places and checks that the testbench catches each.
- `make cache-test` runs the RAM cache and write-combining buffer in Verilator against a memory model, behind a controller model with random stalls and latency. It checks every read and the final memory contents, using a 64-line cache and the board's 16,384-line two-way cache. It also counts fabric clocks: a hit answers in its lookup clock, a miss reaches the controller in its lookup clock and answers with the controller's reply, and a store into the buffer answers in its lookup clock.
- `make ide-test` runs the IDE hard disk and its bus master (`ide_disk.sv`, `ide_busmaster.sv`) in Verilator beside 86Box's IDE controller and SFF-8038i bus master (`hdc_ide.c`, `hdc_ide_sff8038i.c`), fetched at release v6.0, checked by SHA-256 and compiled into the testbench. Both take the same port accesses, with the drive's command steps and resets timed so that every byte, word and dword read, the IRQ 14 line and the alternate status after each access must match. DMA commands run with descriptor tables that fit their data, end short or run long, with the bus master started before the command or while the drive waits for it, and both memories must match after each command. A model of the SD card port answers the drive's transfers with random latency. Random runs of commands, register and data accesses, device control and drive selection on six image sizes, from no drive to 70 million sectors, compare both disk images every 256 steps. A directed run checks card errors, which 86Box's image never gives, and the read cache's reach. A second testbench runs the drive and the BIOS engine of `sd_disk.sv` on one card model and interleaves their commands word by word, including raw card writes that the engine must refuse where they touch a mounted image, read-only and locked slots, ejects and the boot word. Every sector either side reads must match what the bench wrote through the other, and the card must hold exactly that at the end. The differences from 86Box are listed in `rtl/storage/sim/ide_tb.cpp`. `make ide-mutate` breaks the RTL in 109 places, including the SD card interface below, and checks that the testbenches catch each.
- `make sd-host-test` runs the SD card interface (`sd_host.sv`, `sd_link.sv`) against a model of an SDHC card on the CMD and DAT0 lines. The card checks each command's framing, CRC and state, answers with random response, data and busy delays within the SD specification, and flags both ends driving a line. After the initialisation and the switch to high speed, random reads and writes of 1 to 32 sectors (CMD17/18 and CMD24/25, ended by CMD12 and checked by CMD13) must move exactly their data. Some get a data CRC error on one block; the transfer must then fail, and only the blocks before it may reach the card.
- `make fdc-test` runs the floppy controller (`fdc.sv`) in Verilator beside QEMU's `hw/block/fdc.c`, fetched at v9.2.0, checked by SHA-256 and compiled into the testbench with stubs. Both take the same port accesses and DMA transfers, and after each step the main status, data direction and position, FIFO, IRQ 6, DREQ, DOR, both drives' positions and the READ ID timer must match. Random command sequences, including invalid ones, seeks, READ ID, PIO and DMA transfers, resets and media changes run on eight images, from none to an odd size and a read-only 1.44 MB disk, and both memory and images are compared after every DMA transfer. The differences from QEMU are listed in `rtl/io/sim/fdc_tb.cpp`. The shared-card testbench of `ide-test` also runs the floppy beside the IDE drive and the BIOS engine. `make fdc-mutate` breaks the RTL in 49 places and checks that the testbench catches each.
- `make cd-fw-native-test` and `make cd-test` run the ATAPI CD-ROM firmware (`firmware/cdrom/`) natively and on the `cdrom_drive.sv` PicoRV32 RTL in Verilator against 86Box's IDE/ATAPI CD-ROM reference, checking ISO and BIN/CUE reads, DMA, media changes, and CD-DA audio.

## Disks

SeaBIOS mounts the images that `FP486.CFG` names (see below), by default `HDD.IMG` and `FDD.IMG` in the root directory of the SD card's FAT32 volume. Each must be contiguous. The hard disk is an ATA drive on the primary IDE channel at 1F0h–1F7h and 3F6h, IRQ 14 ([rtl/storage/ide_disk.sv](rtl/storage/ide_disk.sv)), so DOS, drivers and other operating systems can use it without the BIOS. It behaves as 86Box's IDE hard disk behind a PIIX3: ATA-4 commands in PIO mode, including READ/WRITE MULTIPLE up to 16 sectors, with 16-bit and 32-bit data access, and READ/WRITE DMA through the PIIX3's SFF-8038i bus master ([rtl/storage/ide_busmaster.sv](rtl/storage/ide_busmaster.sv)). The drive reports PIO modes 0–4, multiword DMA 0–2 and Ultra DMA 0–5 and accepts SET FEATURES for any of them; the mode does not change its speed. The card is read up to 16 sectors per command (CMD18) into a 32-sector read cache with read-ahead. Writes collect in a 32-sector buffer that reaches the card as one multiple block write (CMD25) when it fills or the command's data ends; a command ends only once the card has its data. Between commits the drive takes the next sector at once, so a PIO write's sectors are reported done before they are on the card, as with a drive's write cache. The geometry is 16 heads and 63 sectors per track, with as many cylinders as fit (at most 65,535). Images under 1,008 sectors leave the drive absent, and sectors past the last whole cylinder are reachable only by LBA. The model reads `FP-486 SD HDD.IMG`. `FDD.IMG` is drive A on an 82077AA floppy controller at 3F0h–3F5h and 3F7h, IRQ 6, DMA channel 2 ([rtl/io/fdc.sv](rtl/io/fdc.sv)). It behaves as QEMU's `isa-fdc` with a 2.88 MB drive, which picks the medium's geometry from the image size as QEMU does. SeaBIOS's own floppy driver serves it and accepts 720 KB, 1.44 MB and 2.88 MB images; DOS and other operating systems can program the controller directly. The hard disk boots before the floppy unless `FP486.CFG` says otherwise. The BIOS also fills in an AT's CMOS setup bytes (drive types, the disk's geometry, memory sizes): Windows 95 reads its memory size there, and its 32-bit disk driver wants the disk's type.

The drive and the BIOS engine take turns on the card, and the BIOS engine goes first. A write through either side drops the other side's cached sectors.

### ATAPI CD-ROM drive

The secondary IDE channel (170h–177h, 376h, IRQ 15, plus the secondary half of the PIIX3 SFF-8038i bus master) implements an 8× ATAPI CD-ROM drive ([rtl/storage/cdrom_drive.sv](rtl/storage/cdrom_drive.sv)) backed by a PicoRV32 running a C port of 86Box's ATAPI/MMC command set ([firmware/cdrom/](firmware/cdrom/), built by `make cdrom-firmware`). It mounts contiguous `.ISO` or `.CUE`/`.BIN` images from slot 2 of the SD engine (selected by `CD=` in `FP486.CFG` or switched live with `FP486 CD` / `FP486W.EXE`). Audio tracks in BIN/CUE images stream directly from the SD card through [rtl/storage/cd_audio.sv](rtl/storage/cd_audio.sv) and a dedicated resampler into the Sound Blaster mixer's CD input at 48 kHz.

### Boot list and FP486.EXE

`FP486.CFG` in the card's root chooses what the BIOS mounts at power-on. It holds `KEY=value` lines; `;` starts a comment and the last occurrence of a key wins. `HDD=`, `FDD=` and `CD=` name the images, with a path on the card (`\` or `/`, 8.3 or long names). An empty value leaves the drive empty. Without the file, the BIOS mounts `HDD.IMG`, `FDD.IMG`, and `CD.CUE` or `CD.ISO`. `CD=` takes a cue sheet (`.CUE`) or anything else as an ISO image. `BOOT=HDD`, `FDD` or `CD` picks the first boot device; the hard disk is the default. `WLAN_SSID=` and `WLAN_KEY=` name the network the Pico joins for the network card (see below). Drive A is always present: an empty one is a 1.44 MB drive. The BIOS reads at most 4,096 bytes of a contiguous file.

The SD engine at 500h–51Fh ([rtl/storage/sd_disk.sv](rtl/storage/sd_disk.sv)) reads and writes the card for the BIOS and FP486.EXE, 1–32 sectors per command. It mounts image slots (hard disk, floppy, CD) at a card extent and reports each slot's extent and its read-only and locked flags. A raw card write that would touch any mounted image is refused, so nothing outside a drive can corrupt a mounted disk. The BIOS locks the hard disk slot after mounting it, so the disk under a running OS changes only on a reboot. A floppy mounted read-only is write-protected for the controller. A boot word at 518h makes the next boot start from a chosen device once. It survives a CPU reset and is cleared at power-on and once the BIOS reads it.

`FP486.EXE` ([firmware/dos/fp486](firmware/dos/fp486), built by `make dos`) is the board's control program, a 32-bit DOS/32A executable. It reads and writes the card's FAT32 volume through the SD engine as the BIOS does, with ChaN's FatFs; DOS sees the card only through the drives.

`FP486` alone opens a setup screen in 80×25 text mode ([setup.c](firmware/dos/fp486/setup.c), [ui.c](firmware/dos/fp486/ui.c)), with a page each for the drives, the boot device, the Sound Blaster, the synth, the network and the SD card's files. It works with the keyboard and, when a mouse driver is loaded, the mouse (wheel included with CuteMouse). Tab, or a click on a tab, changes the page. The arrows or a letter select a row, Enter changes it, and Esc leaves the screen as it was. The SD card page is a file manager: Enter opens a directory or offers what fits a file (the drive its kind goes in, copy, rename, delete), Del deletes, F2 renames, F3 and F5 copy from and to DOS, F4 makes a new image and F7 a new directory. Each change runs the command below and shows its result on the status line, or in a box when it fails. When the output is not a console, `FP486` prints the board's state instead, as `FP486 INFO` does: the card, the drives and their images, the boot setting, the Sound Blaster, the synth and the Pico link.

`FP486 /?` lists the commands:

- `DIR [dir]` lists the card's files and marks images by kind, the mounted ones and fragmented ones.
- `FDD path [/RO] [/S]` and `CD path [/S]` change the floppy or the disc while the PC runs; `/E` ejects and `/S` also saves the choice in `FP486.CFG`. `/NEXT` steps through the comma-separated `FDDLIST=` or `CDLIST=` keys. The BIOS reports a disk change line for drive A, so DOS rereads a new floppy at its next access. The CD-ROM drive reports a media change as a real drive does, but UDVD2 and SHSUCDX look for one only about every 7 seconds, so `CD` waits 8 seconds after a change (`/NW` skips the wait).
- `HDD path` sets the hard disk for the next boot; `BOOT HDD|FDD|CD` sets the boot device, `/ONCE` only for the next boot, and `/R` restarts the PC.
- `NEW path size` makes a contiguous, unformatted image: a floppy size (720K, 1.44M, 2.88M and the other sizes the controller knows) or a hard disk size rounded up to whole cylinders. Format it with DOS once it is mounted.
- `PUT` copies a DOS file to the card as a contiguous file, `GET` copies one back, and `DEL`, `REN` and `MD` manage files; `DEL` refuses a mounted image and `REN` updates `FP486.CFG`.
- `FETCH name [cardpath]` copies a file from the PC onto the card, as below. `/Y` replaces a file, `/M` mounts it and saves that in `FP486.CFG` (a hard disk at the next boot), and `/V` reads it back and compares.
- `CFG [KEY=value ...]` shows or changes `FP486.CFG`.
- `SB` sets the Sound Blaster's card type and resources and `SYNTH` loads a Roland synth image (see below).
- `WLAN` shows the network card's WLAN, `WLAN /SCAN` lists the networks in range, `WLAN ssid [key]` joins one and saves it in `FP486.CFG` (`/NS` does not), and `WLAN /OFF` leaves it and removes it from the file.

#### FP-486 Control, for Windows 95 and 98

`FP486W.EXE` ([firmware/win/fp486w](firmware/win/fp486w)) does the same from a window with Drives, SD Card, Network, Sound and System pages, and from an icon next to the clock. `make win` builds it with Open Watcom, along with `FP486W.IMG`, a floppy image that holds it. Put that image on the card, insert it as drive A and run `A:\FP486W.EXE`: it offers to set itself up on the hard disk and to start with Windows. It shares the sources of `FP486.EXE` and drives the board's ports directly, so it does not run on Windows NT. The two programs keep out of each other's way with a lock file in the Windows directory.

It asks before it changes a floppy with files open. A hard disk is changed at the next restart, and so is the Sound Blaster, whose Windows driver has to match. **From PC...** copies a file served by `tools/sdput.py --serve DIR`, at about 770 KB/s over the network and 280 KB/s over USB.

`make win-sim` builds it against the model of the board's ports that `make fp486-test` uses, to run in Wine.

#### Files from a PC

[tools/sdput.py](tools/sdput.py) puts files on the card from a PC, disc and disk images included:

```sh
tools/sdput.py WIN95.ISO ISO/WIN95.ISO --mount   # a file, to a path on the card
tools/sdput.py -d IMAGES WIN95.IMG WIN98.IMG     # files, into a directory on the card
```

It types `FP486 FETCH` on the BIOS console, so the board has to be at a DOS prompt with `FP486` in its path, and serves the files while the board pulls them. `--serve DIR` only serves, for `FETCH` typed on the board. The files go over the network, at about 1.3 MB/s, or over COM1's USB port at 250 KB/s, and zeros at 3 MB/s either way. `FETCH` tries the network first and goes on over USB from the same place when that fails; `--net` and `--usb` (`/NET` and `/USB`) choose one. It needs no driver: it runs the RTL8029 itself ([netlink.c](firmware/dos/fp486/netlink.c), with DHCP) and switches COM1 to 3 Mbaud through port 520h ([usblink.c](firmware/dos/fp486/usblink.c)), and leaves both as they were. A network without a route between the board's WLAN and the PC, or a PC firewall that blocks UDP port 4860, leaves USB.

Each block has a CRC, and the file has a temporary name until it is whole, so a transfer that fails leaves nothing behind and the file it was to replace in place. Esc stops it. A mounted image is not replaced; eject it first.

`make fp486-test` builds FP486's sources for Linux against a model of the board's ports and runs its commands on a FAT32 card image, `FETCH` against `sdput.py`'s server included, then checks the volume with `fsck.fat`.

The board's LEDs are driven by the FPGA: LED 0 lights on SD card activity, LED 1 while drive A's motor runs.

## PCI

Software sees an Intel i440FX host bridge (00:00.0) and a PIIX3 (00:01.0 ISA bridge, 00:01.1 IDE), the ViRGE (00:02.0, [Video](#video)) and the network card (00:03.0, below) through configuration mechanism #1 at CF8h/CFCh ([rtl/bus/pci_config.sv](rtl/bus/pci_config.sv)), the chipset that QEMU and 86Box present, so BIOSes, DOS drivers and operating systems know it. The functions only describe the board's devices. The IDE function's BAR4 places the bus master's 16-byte block, and its command register enables the block (bit 0) and its memory access (bit 2). SeaBIOS puts the block at C000h, enables it, offers the PCI BIOS (INT 1Ah B1xxh) and uses DMA for its own disk access, except in V86 mode (Windows, EMM386), where it does not know a buffer's physical address. It also selects the drive's highest Ultra DMA mode with SET FEATURES, as a PC BIOS does: DOS drivers such as UIDE take the mode the BIOS chose and refuse a drive without one. The legacy IDE ports stay decoded whatever the IDE timing registers hold. Registers 40h–7Fh of each function are plain read/write storage with the chips' reset values.

The bus master moves data between the drive and memory in 16-byte lines through the same port as the ISA DMA controllers, which it shares with them line by line. Each line is snooped from the 486's cache once. Its descriptor table and buffers may lie anywhere in the 4 GiB space; memory past RAM reads as FFh and takes no writes. A DOS UltraDMA driver such as UIDE or UHDD finds the controller through the PCI BIOS.

## Video

The default build has an S3 ViRGE/DX (86C375) at 00:02.0, the PCI 2D and 3D accelerator that S3's drivers and S3D games were written for ([rtl/video/virge](rtl/video/virge/README.md)). Its configuration space belongs to the core, which the chipset forwards configuration cycles to. SeaBIOS places BAR0, the 64 MiB window with the linear frame buffer and the memory-mapped registers, at E0000000, enables I/O and memory access, and routes INTA to IRQ 10 through the PIIX3's PIRQB, with a `$PIR` table describing the board's slots. It then runs the video BIOS at C0000 as a PC BIOS runs a card's option ROM. The card's VGA ports, A0000–BFFFF and every memory address outside RAM go to the core, which decodes its own BARs (RAM being the low 224 MiB without A0000–BFFFF, and the reset vector region at FFFF0000); the ROM BAR stays empty since the BIOS lives in the flash. The 4 MiB of video memory is DDR3 F800000–FBFFFFF. The picture leaves as 1280×720 HDMI, with each mode scaled into the frame. IRQ 10 is also one of the Sound Blaster's choices (`FP486 SB /I:10`); the two must not share it.

Programs see a vertical retrace in step with HDMI's 60 Hz in every mode, so a game that flips its frame buffers at the retrace never shows one it is drawing. VGA's text and 320×200 modes ran at 70 Hz on a monitor, and some games take their speed from that. `FP486 VIDEO /70`, or the setup screen's Display page, gives modes faster than 60 Hz their own rate (they may then flicker), until `FP486 VIDEO /60` or a reset of the PC. The setting is bit 0 of port 528h.

A mode 1280 pixels wide fills the frame, and 1280×720 shows pixel for pixel. [tools/s3virge_720p.py](tools/s3virge_720p.py) patches S3's Windows 3.1 driver to offer 1280×720 in place of 1280×1024. [tools/s3w95_720p.py](tools/s3w95_720p.py) makes a driver floppy for Windows 95: S3's driver with 1280×720 added, and a monitor for the HDMI output.

`VIDEO=vga` builds the earlier VGA instead ([rtl/video/vga_display.sv](rtl/video/vga_display.sv)), run by SeaVGABIOS. It has the VESA extension's registers at 540h–550h, VGA planar memory at F7C0000 and the VESA frame buffer at F800000, and no PCI function.

On Linux, [tools/hdmi_view.sh](tools/hdmi_view.sh) and [tools/hdmi_grab.sh](tools/hdmi_grab.sh) are optional capture helpers for viewing or grabbing 1280×720 frames (and PipeWire audio) from a MacroSilicon V4L2 USB HDMI capture dongle (`HDMI_DEVICE`).

## Network

The board has a Realtek RTL8029AS, the PCI NE2000, at 00:03.0 ([rtl/io/rtl8029.sv](rtl/io/rtl8029.sv)). SeaBIOS places its 32-byte I/O block at C100h and routes INTA to IRQ 11 through the PIIX3's PIRQC. DOS uses an NE2000 packet driver (`NE2000 0x60 11 0xC100`) or Realtek's RTL8029 driver. Windows 98 and Linux include drivers for the chip, and Realtek's cover the other Windows versions. The card behaves as QEMU's and 86Box's NE2000: 32 KB of buffer RAM, remote DMA in byte, word and dword width, the physical, broadcast, multicast-hash and promiscuous filters, and page 3's configuration registers and 93C46 contents.

The Pico's WLAN radio carries the frames ([docs/pico-link.md](docs/pico-link.md)). The card's station address is the radio's, and the Pico passes frames between the mailbox and the radio unchanged, with no network stack of its own, so the PC is a station on the WLAN with its own DHCP and protocols. The card has a link only while the radio has joined a network; without one, transmissions report a lost carrier and their frames are dropped. At power-on SeaBIOS asks the Pico to join the network that `FP486.CFG` names. `FP486 WLAN` joins, scans and shows the link state. The radio joins open and WPA2 personal networks, not WEP, WPA3-only or enterprise ones.

## Sound and MIDI

### Sound Blaster

The board has a Sound Blaster 16 at 220h with its OPL3 at 388h and 220h–223h, IRQ 5, 8-bit DMA 1 and 16-bit DMA 5 (`BLASTER=A220 I5 D1 H5 P330 T6`). `FP486 SB` ([firmware/dos/fp486/sound.c](firmware/dos/fp486/sound.c)) switches it to a Sound Blaster Pro 2 (`/T:4`, DSP 3.02) or a Sound Blaster 2.0 (`/T:3`, DSP 2.01) for games that do not get along with an SB16, and selects the IRQ (`/I:` 2, 5, 7 or 10), the 8-bit DMA (`/D:` 0, 1 or 3) and the 16-bit DMA (`/H:` 5, 6 or 7, or the 8-bit channel to move 16-bit samples over it). Without arguments it prints the setting and the matching BLASTER line. The setting lives in a board register at 52Ch and survives reboots; power-on restores the defaults. Mixer registers 80h and 81h read and change the IRQ and DMA channels too, as on later SB16s. Each card type answers the DSP commands of that card as DOSBox Staging does, with the exceptions listed in `rtl/io/sim/sb_tb.cpp`. The mixer is a CT1745 in every card type: the SB Pro registers keep working and map onto it, so the SB Pro and SB 2.0 modes are a superset of those cards. The SB Pro's output filter (mixer register 0Eh) applies only in SB Pro 2 mode. Recording delivers silence, since the board has no analog input.

DSP output frames reach the 48 kHz HDMI mix through a resampler: the DSP times its frames with a phase accumulator in the bus clock, so the position of every 48 kHz output between two frames is exact, and a 128-tap Kaiser-windowed sinc interpolates there at any rate from 4 kHz to 45.5 kHz. The mix applies the CT1745's volumes (2 dB steps from −62 dB to 0 dB), output gain, bass and treble shelves and line switches, and the mixer resets to Creative's levels: master, voice and FM at −14 dB, line at 0.

The keyboard's volume keys work without a driver. Volume Up and Down step the mixer's master volume (30h and 31h, which 22h and 02h also read) by 2 dB, each channel held between −62 dB and 0 dB, so mixer programs and games see the new level. A key held down keeps stepping at the typematic rate. The CT1745 has no master mute, so Mute silences the HDMI output separately; a second press or a volume key unmutes. A mixer reset or CPU reset returns the master volume to −14 dB and leaves the mute alone. [rtl/io/media_keys.sv](rtl/io/media_keys.sv) takes the keys' scan set 2 sequences out of the keyboard stream before the i8042, so DOS programs never see them. Programs that switch the keyboard to scan set 1 or 3 receive the keys unchanged and lose the volume control until the keyboard returns to set 2. A USB keyboard's volume keys use a separate HID report the Pico does not forward, so they have no effect.

### MIDI

The Sound Blaster DSP at 220h sends MIDI bytes with command 38h and in the UART modes entered by commands 34h–37h. A DSP reset leaves UART mode. The MPU-401 at 330h follows the MPU-401 of DOSBox Staging. It starts in intelligent mode, and command 3Fh selects UART mode until the next reset. In intelligent mode its sequencer plays eight tracks and a conductor at the set tempo and timebase: it requests each track's next event (F0h–F7h) and conductor command (F9h), and reports timing overflow (F8h), the end of all tracks (FCh) and clock-to-host ticks (FDh). Commands D0h–D7h and DFh send MIDI and system messages at once, and version, revision, tempo and counter requests are answered. IRQ 9 rises while a reply or request waits to be read. A reset sends All Notes Off and Reset All Controllers on every channel, as DOSBox does.

Both devices share one MIDI output that sends 8N1 at 31,250 baud. When its 16-byte queue is full, the DSP is busy for the MIDI byte that has to wait. The MPU-401 writes through its own 256-byte buffer in front of the queue, and sets its output-busy bit while the buffer is half full, or in UART mode while the queue is full and the buffer empty. A reset drops the bytes still waiting in the buffer before queuing its device reset, so back-to-back resets leave the busy bit clear; Doom's DMX driver gives up on the MPU-401 when it is still set about 10 ms after a reset. The bytes go to the running Roland synth, SC-55 or MT-32 family. The board has no MIDI connector, so DSP commands 30h and 31h have no effect, and the MPU-401 records nothing.

### Roland synths

The board runs one Roland synth at a time from your own ROM dumps: the [SC-55](rtl/audio/sc55/README.md) (Mk I, Mk II, ST) or an [MT-32 family](rtl/audio/mt32/README.md) module (MT-32 with firmware 1.0x or 2.0x, CM-32L, LAPC-I, CM-64 LA part, CM-32LN, LAPC-N, CM-500 LA part). Both cores share the 4 MiB window at E000000 in DDR3, which only the synth host reaches, so switching between the families means uploading the other image. The synth keeps running across CPU resets.

1. On a PC, pack the ROMs with [tools/synth_pack.py](tools/synth_pack.py): `synth_pack.py sc55 ROM_DIRECTORY SC55.PAK`, or `synth_pack.py lapc CONTROL.ROM PCM.ROM REVERB.ROM LAPC.PAK` (also `mt32` for firmware 2.0x, `mt32old` for 1.0x, `cm32l`, `cm64`, `cm32ln`, `lapcn` and `cm500`). The last 16 bytes of the 4 MiB image hold `FP486ROM` and the model.
2. Build FP486.EXE with `make dos`, which needs [Open Watcom](https://github.com/open-watcom/open-watcom-v2) in `/opt/watcom`.
3. On the board, run `FP486 SYNTH SC55.PAK` or `FP486 SYNTH LAPC.PAK`, for example from AUTOEXEC.BAT, or load the image from the SD card with `FP486 SYNTH SD:SC55.PAK`. It stops the running synth, uploads and verifies the image, sets the Sound Blaster line volume and starts the synth the image names. `/L:n` sets the line volume (0–7, default 6) and `/NV` skips verification. `FP486 SYNTH /STATUS` shows the state and `FP486 SYNTH /STOP` stops it.

The registers at 530h–53Fh are described in [synth_host.sv](rtl/audio/synth_host.sv). Uploads go through an address register and an auto-incrementing 32-bit data port, which also reads the window back. They are accepted only while the synth is stopped. Starting clears the ROM caches and checks the image's header against the selected model, then copies the SC-55's on-chip ROM images, or the MT-32 family's reverb ROM, from the window into the core and releases its reset. A header that does not match refuses the start.

Reads below 300000h (SC-55 wave ROMs, MT-32 PCM) and above it (SC-55 programs, MT-32 control ROM) each go through a 16 KiB two-way cache of 16-byte lines in block RAM, one DDR3 read per line. The synth has its own DDR3 port, which takes turns with the RAM cache and video.

The synth output enters the Sound Blaster mixer's line input. Register 2Eh (or 38h/39h) sets its level, and the master volume applies as for the other sources. A resampler converts 64 kHz (SC-55 Mk I), 48 MHz / (25 × (slots + 2)), about 66.2 kHz (Mk II and ST), or 32 kHz (MT-32 family) to the 48 kHz HDMI rate, where all sources are mixed. All rates come from the board crystal, so the step between output samples is an exact fraction: 4/3, 40 / (slots + 2) or 2/3. Each output is a 64-tap Kaiser-windowed sinc with weights interpolated between 128 phases, flat to 18 kHz for the SC-55 and to 14 kHz for the 32 kHz LA32 output. The tables are generated by [tools/synth_resampler_coefficients.py](tools/synth_resampler_coefficients.py). A mixer reset sets the line volume to 0, which mutes the synth until `FP486 SYNTH` or a mixer program raises it.

`make midi-test` builds a Verilator testbench that drives both devices through their I/O ports. It checks command replies, IRQ 9, busy status while the queue is full, write order across the two devices, and the bits on the 31,250-baud line.

The CPU and ISA DMA use the lower 224 MiB of DDR3, below E000000, as RAM, and SeaBIOS reports that range. The top 32 MiB is device memory that the CPU cannot use as RAM. E000000–E3FFFFF is reserved for the synth ROM window (SC-55 or MT-32 family). The video memory starts at F800000 (and VGA planar memory at F7C0000 in the VGA build), which the CPU reaches through the video device. SeaBIOS marks the whole range reserved.

Both AT DMA controllers are present: channels 0–3 at 00h–0Fh and 4–7 at C0h–DEh, with their page registers at 81h–8Fh. Channel 4 cascades, and the word channels 5–7 move 16-bit words within 128 KiB pages. Each controller buffers one 16-byte line. Transfers from memory are served from a fetched line, and transfers to memory are collected in the line and written back when the transfer leaves it, at terminal count, when the channel is reprogrammed, when a program reads its address or count or the status register, and after 4 µs without a new byte. The CPU is held and snooped once per line instead of once per transfer. Memory that the CPU changes inside a line already fetched is seen by the DMA only after the next fetch, and reprogramming the channel drops the fetched line.

The BIOS and video BIOS lie in the configuration flash's firmware area at C00000h, after the bitstream. Every full CPU reset, at power-on and from the keyboard controller, loads them into DDR3 at F0000 and C0000 ([rtl/memory/flash_loader.sv](rtl/memory/flash_loader.sv)) and holds the CPU in reset until the load is done, about 42 ms at 100 MHz. The area holds pieces one after another, each a 12-byte header (the magic `FPRM`, the RAM address and the length, little-endian) and its data; the first piece without the magic, as on erased flash, ends the load. The loader reads the area with one single-bit Fast Read at a quarter of the Wishbone clock, through STARTUPE2 for the flash clock, and stops the clock while a RAM write is outstanding. A BIOS written to the flash takes effect at the next full reset; `make flash-firmware VIRGE_BIOS=<image>` swaps the video BIOS this way. The 486 and the RAM cache then treat both ranges as ordinary write-back memory, so SeaBIOS can update its variables there. ISA DMA reaches them like other memory. The reset vector region at FFFF0000 maps to F0000 but is not cached by the 486. A pulse on SRESET from the Pico does not load anything.

The [Pico–FPGA link](docs/pico-link.md) routes COM1, the BIOS console, keyboard, mouse, RTC, HDMI DDC, and soft reset at 50 MHz. See the [hardware acceptance steps](docs/pico-link.md#hardware-acceptance) for programming and verification.

## Pico USB bring-up

Run `make -j$(nproc) pico` to produce `build/pico/fp486.uf2`. The build uses CMake, the Arm GNU toolchain and a host C++ compiler. It uses the pinned Pico SDK, Pico DirtyJTAG and Pico-PIO-USB submodules. If a compatible `picotool` is unavailable, the SDK builds its UF2 conversion tool from the picotool submodule. Use a USB-enabled installation of `picotool` to flash the Pico.

The firmware builds with one guest USB CDC serial port by default. Set `FP486_SERIAL_PORTS` to 0–3 in the CMake cache to choose how many guest ports to expose alongside the console. A last CDC interface, "FP-486 BIOS Console", carries the SeaBIOS serial console, which keeps it away from COM1.

```sh
cmake -S firmware/pico -B build/pico -DFP486_SERIAL_PORTS=3
make -j$(nproc) pico
```

If `build/pico` was configured against an installed SDK, run `cmake --fresh -S firmware/pico -B build/pico` once before building.

Load the first image in BOOTSEL mode with `picotool load -v -x build/pico/fp486.uf2`. The service USB port exposes a serial console, DirtyJTAG and the Pico reset interface. Open the console with `picocom --baud 115200 /dev/ttyACM0`.

- `scan` lists nearby 2.4 GHz access points with channel and signal strength.
- `connect` prompts for an SSID and a WPA2 passphrase and starts association in the background. Leave the passphrase empty for an open network. The console hides it as you type. The Pico keeps network settings in RAM until reboot.
- `status` shows link state and the assigned IPv4 address. Ping that address from another host on the same network to check connectivity.
- `disconnect` leaves the network.
- `wlan` shows the MAC address, mode, and frame counters. The radio starts in `wlan raw` mode for the 486's network card; `wlan dhcp` switches to the Pico's own DHCP client for bring-up testing, and `wlan rx` / `wlan tx` exercise the raw Ethernet queues (the transmit command accepts a hex Ethernet frame without an FCS).
- `usb` shows the VID, PID and speed of devices enumerated on the two carrier USB-A host ports. USB-A0 uses GP21 (D+) and GP20 (D−). USB-A1 uses GP27 (D+) and GP26 (D−). The carrier supplies power to the USB-A ports.
- `rtc` reads the RX8130CE on the powered carrier. Set it with `rtc set YYYY-MM-DD HH:MM:SS`. A successful write enables CR2032 backup and clears the oscillator-stop flag.
- `serial` shows the guest CDC ports and their line settings. Use `serial 1 loop` to echo data on COM1's separate USB port, and `serial 1 data` to return it to data mode. The ports share the full-speed USB connection.
- `hdmi` shows monitor hot-plug status. `hdmi edid 0` reads the base EDID block, and higher block numbers read extensions.
- `crash` shows how long the Pico has run, what the chip says started it, and why it last restarted itself: a fault, a panic, or a main loop that stopped for 5 s, with the code address it was at (`arm-none-eabi-addr2line -e build/pico/fp486.elf ADDRESS`). A hardware watchdog restarts it after 8 s if even that fails. `crash hang`, `stop`, `fault` and `panic` cause one, to test it. The 486 keeps running while the Pico restarts.
- `sreset` pulses the 486's active-high SRESET input for 1 ms on GP8.
- `ps2 kbd` and `ps2 mouse` show the active source and queued bytes. The first USB boot keyboard and first USB boot mouse take over their matching PS/2 streams while attached. The USB adapter emits keyboard scan set 2 and standard three-button mouse packets. Append a two-digit hex byte to send a device command. For example, `ps2 mouse f4` enables mouse reporting and `ps2 kbd ed 07` sends the keyboard LED command and its parameter. Read the port again for later replies and input.

See the [Pico–FPGA link documentation](docs/pico-link.md) for the wire protocol, peripheral mailbox layout, and hardware acceptance checks.

With the carrier powered, run `openFPGALoader -c dirtyJtag --detect --freq 1000000` to detect the Kintex-7. JTAG uses GP15 (TCK), GP11 (TDI), GP14 (TDO), and GP10 (TMS), as wired on the carrier. Pico-PIO-USB runs with a 120 MHz system clock. At that clock, a 16 MHz request gives a 15 MHz JTAG shift clock with the upstream PIO divider.

For later updates, target the running firmware by its DirtyJTAG USB ID. The reset interface takes it into BOOTSEL and the serial port reappears after the update.

```sh
picotool load -v -x -f --vid 0x1209 --pid 0xc0ca build/pico/fp486.uf2
```

## License

FP-486 is licensed under the **GNU General Public License v3.0** ([LICENSE](LICENSE)), matching the combined FPGA bitstream and firmware. Third-party components retain their respective licenses:

| Component | Path | License |
| --- | --- | --- |
| UberDDR3 | `UberDDR3/` (submodule) | GPL-3.0 |
| OPL3 FPGA | `rtl/audio/opl3/` | LGPL-3.0-or-later / GPL-3.0 |
| Roland SC-55 & MT-32 cores | `rtl/audio/sc55/`, `rtl/audio/mt32/` | GPL-2.0-or-later |
| ATAPI CD-ROM firmware (86Box port) | `firmware/cdrom/` | GPL-2.0-or-later |
| SeaBIOS & SeaVGABIOS | `firmware/seabios/` | LGPL-3.0 / GPL-3.0 |
| HDMI transmitter (`hdl-util/hdmi`) | `rtl/video/hdmi/` | MIT / Apache-2.0 |
| PicoRV32 | `rtl/cpu/picorv32.v` | ISC |
| Pico SDK & `picotool` | `firmware/pico/pico-sdk/`, `picotool/` (submodules) | BSD-3-Clause |
| Pico DirtyJTAG & Pico-PIO-USB | `firmware/pico/pico-dirtyJtag/`, `pico-pio-usb/` (submodules) | MIT |
| ChaN's FatFs (fetched at build time) | `build/fatfs/` | FatFs (BSD-1-clause style) |

No proprietary ROMs, BIOSes, drivers, or game files are included in this repository. Users must supply their own S3 ViRGE video BIOS (`VIRGE_BIOS`, unless building `VIDEO=vga`) and Roland synth ROM dumps (`SC55_ROMS`, `LA32_ROMS`).
