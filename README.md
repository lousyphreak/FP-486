# FP-486

FP-486 is a Kintex-7 FPGA motherboard, PCI chipset, and peripheral suite for a real **3.3 V PGA-169 486 CPU**. A custom 4-layer carrier PCB pairs a QMTECH `XC7K325T` DDR3 FPGA core board with a Raspberry Pi Pico 2 W, providing HDMI video and audio, microSD-backed IDE/ATAPI/floppy storage, Wi-Fi Ethernet, PS/2 and USB HID input, battery-backed RTC, and built-in DirtyJTAG + serial consoles over USB-C.

![Assembled FP-486 carrier board with QMTECH Kintex-7 XC7K325T module, Raspberry Pi Pico 2 W, and 486 CPU](docs/images/board.jpg)

## Features

- **CPU, Memory & Chipset:** Real 3.3 V PGA-169 486 at 33.3 MHz, 224 MiB DDR3 RAM behind a 2-way 256 KiB cache with a write-combining buffer, dual AT 8237A ISA DMA with hardware cache snooping, Intel i440FX + PIIX3 PCI chipset, and SeaBIOS loaded from quad-SPI flash at reset. Press **Del** or **F2** for [BIOS Setup](docs/software.md#bios-setup).
- **Video:** S3 ViRGE/DX (`86C375`) PCI accelerator (`VIDEO=virge`, default, runs S3's video BIOS; its 3D engine is optional) with a 3dfx Voodoo Graphics for 3D, or standalone VGA/VESA (`VIDEO=vga`, SeaVGABIOS), scaled to HDMI at 1280×720, or any mode of the monitor up to 1920×1200 at 60 Hz.
- **Storage:** Up to two ATA-4 hard disks on primary IDE with SFF-8038i bus-master DMA (`HDD` and `HDD2` in `FP486.CFG`), secondary IDE ATAPI CD-ROM with streaming Red Book CD-DA audio (`CD.CUE`/`CD.ISO`, PicoRV32 firmware), and 82077AA floppy controller (`FDD.IMG`), all backed by contiguous images on a FAT32 microSD card.
- **Sound & MIDI:** Switchable Sound Blaster 16 / Pro 2 / 2.0 DSP + CT1745 mixer + OPL3, intelligent-mode MPU-401, PC speaker, PS/2 keyboard volume keys, and cycle-accurate Roland SC-55 (Mk I/Mk II/ST) and MT-32 / CM-32L / LAPC-I synths (from user-supplied ROM dumps), resampled and mixed into 48 kHz HDMI audio.
- **Network & I/O:** Realtek RTL8029AS (PCI NE2000) bridged over the Pico 2 W's 2.4 GHz Wi-Fi radio, COM1 16550 UART over USB CDC, dedicated SeaBIOS serial console, dual PS/2 + dual USB-A host (translated to PS/2), and RX8130CE RTC with CR2032 backup.
- **Control Software:** `FP486.EXE` (DOS TUI + CLI), `FP486W.EXE` (Windows 95/98 GUI + tray app), `FP486PM.EXE` (OS/2 Warp), and `tools/sdput.py` for copying files between a PC and guest drives or sending images to the microSD card over Wi-Fi or USB.

![Windows 95 OSR2 running at native 1280×720 HDMI with FP-486 Control](docs/images/win95-fp486w.png)

| S3 ViRGE/DX 3D acceleration (`Terminal Velocity 3D`, 640×480×15 over HDMI) | `FP486.EXE` DOS setup utility (1280×720 HDMI) |
| :---: | :---: |
| ![Terminal Velocity 3D running on the FP-486 S3 ViRGE/DX core](docs/images/virge-3d.jpg) | ![FP486.EXE DOS setup utility](docs/images/fp486-setup.png) |

## Hardware

> **Hardware warnings (read before building or powering on):**
> - **3.3 V CPUs only:** The PGA-169 socket runs on a fixed **+3.39 V** rail wired directly to Kintex-7 3.3 V I/O with no 5 V regulator or level shifters ([`board/power.kicad_sch`](board/power.kicad_sch)). Fit only 3.3 V 486 CPUs (3.3 V DX4, Am5x86, W-grade 3.30–3.60 V parts); **do not fit a 5 V 486DX/DX2**.
> - **15 V USB-C PD required:** `J1` negotiates a 15 V USB-C PD contract via `CYPD3177`.
> - **PCB rev `7628-legend-r2` errata:** Read [`board/ERRATA.md`](board/ERRATA.md) before ordering or assembling—the current revision has a documented `SY8205FCC` buck whine and a verified `C_ff` rework.

The KiCad 10 project is [`board/qmtech.kicad_pro`](board/qmtech.kicad_pro) (4-layer JLCPCB 7628 stackup; exported schematic in [`docs/schematic.pdf`](docs/schematic.pdf)), with the SMT BOM and CPL generator in [`board/jlcpcb/`](board/jlcpcb/) and a 3D-printable enclosure (FreeCAD + STLs) in [`board/housing/`](board/housing/). See [`docs/hardware.md`](docs/hardware.md) for JLCPCB assembly steps, the non-SMT/module BOM (`QMTECH XC7K325T`, Pico 2 W, PGA-169 ZIF socket, connectors, switches), and status LEDs.

![FP-486 in its 3D-printed enclosure showing USB-A, HDMI, service USB-C, dual PS/2, and USB-C PD ports](docs/images/enclosure.jpg)

## Quick Start

### Clone

```sh
git clone --recurse-submodules --shallow-submodules <repo-url>
# Or in an existing checkout:
git submodule update --init --recursive --depth 1
```

### Prerequisites

- **BIOS (`make bios`):** GNU Make 4.3+ (grouped targets), x86-targeting GCC & GNU binutils, Python 3, `curl`, `unzip` and `sha256sum` for FatFs.
- **FPGA bitstream (`make bitstream`):** Above plus GNU `patch`, RISC-V `clang`, `ld.lld`, `llvm-objcopy`, `llvm-size` (for `firmware/cdrom/`), and AMD Vivado 2026.1+ (built with 2026.2; the free Basic tier supports `xc7k325tffg676-1`, whereas Vivado 2025.2 and earlier require a paid/voucher license).
- **Flashing (`make program`, `make flash`):** `openFPGALoader`.
- **Pico 2 W firmware (`make pico`):** CMake, Arm GNU toolchain (`arm-none-eabi-gcc`), host C++ compiler, USB-enabled `picotool`.
- **DOS / Windows utilities (`make dos`, `make win`):** [Open Watcom v2](https://github.com/open-watcom/open-watcom-v2) (`WATCOM`, default `/opt/watcom`), `mkfs.fat`, `mtools`.
- **Simulation & tests (`make test`):** Verilator, C/C++20 compiler, `curl`, `unzip`, `sha256sum`, `mkfs.fat`, `mtools`, `fsck.fat` (`libusb-1.0` + `pkg-config` for `make pico-link`).

### Build and Flash

```sh
# 1. Pico 2 W firmware (flash via BOOTSEL or running DirtyJTAG VID/PID)
make -j$(nproc) pico
picotool load -v -x build/pico/fp486.uf2

# 2. BIOS + video BIOS firmware image
#    Default VIDEO=virge requires a user-supplied S3 ViRGE/DX BIOS (see rtl/video/virge/README.md#video-bios):
make -j$(nproc) bios VIRGE_BIOS=path/to/virgedxdiamond.vbi
#    Or build with the open-source VGA/VESA core and SeaVGABIOS (no proprietary ROMs needed):
make -j$(nproc) VIDEO=vga bios

# 3. FPGA bitstream (pass VIDEO=vga to match a VGA BIOS build)
make -j$(nproc) bitstream

# 4. Load into SRAM (volatile) or write bitstream + firmware to SPI flash
make program
make flash
make flash-firmware   # update BIOS/video BIOS in flash without re-running Vivado

# 5. DOS and Windows 95/98 control tools
make dos              # build/dos/FP486.EXE
make rambench         # build/dos/RAMBENCH.EXE (NASM + Open Watcom), e.g. rambench stream 1024
make win              # build/win/FP486W.EXE + build/win/FP486W.IMG

# 6. Run all non-ROM Verilator and host testbenches
make test
```

The default build has both synths, the ViRGE with its 2D engine, and a
[3dfx Voodoo Graphics](rtl/video/voodoo/README.md) for 3D. Pass other choices to
`make bitstream` and use the same ones with `make program` or `make flash`:

| Option | Default | |
| --- | --- | --- |
| `SC55`, `MT32` | `1` | `0` omits the synth |
| `VOODOO` | `1` | `0` omits the Voodoo |
| `VOODOO_TMUS` | `1` | `2`: a second texture unit, tested only in simulation |
| `VIRGE_3D` | `0` | `1`: the ViRGE's own 3D engine, which [DECELERATOR](demos/decelerator/README.md) needs |
| `VIRGE_FIFO` | `16` | entries of the ViRGE's S3d FIFO, as on the original chip; `4096` is the default with `VIRGE_3D=1` |
| `G3D` | `0` | `1`: all of the experimental [G3D core](rtl/video/g3d/README.md), a GeForce-class 3D pipeline with hardware transform and lighting. The Voodoo draws with a part of it. |
| `VIDEO` | `virge` | `vga`: a VGA with a VESA extension instead of the ViRGE and the Voodoo |

Each combination has its own build directory. For example,
`make -j24 program SC55=0 MT32=0 VOODOO=0` builds and loads a board with Sound
Blaster audio, OPL3 and ViRGE 2D. The ViRGE's BIOS and PCI ID are the same with
and without its 3D engine, so use software rendering or the Voodoo for 3D.
With both synths omitted, ports `530h–53Fh` report no synth host.
With one omitted, FP486 rejects images for that family before uploading.

Run `make help` for a summary of targets and `make clean` to remove `build/`.

## Repository Layout

```text
board/          KiCad 10 carrier PCB, JLCPCB BOM/CPL generator, ERRATA.md, housing/ CAD & STLs
constraints/    Vivado pinouts, 486 bus timing, and placement constraints
demos/
  decelerator/  DECELERATOR, a DOS demo for the ViRGE/DX core and the MT-32
docs/           Hardware, architecture, guest software, Pico link, and verification docs
firmware/
  cdrom/        ATAPI CD-ROM firmware for the embedded PicoRV32 (86Box port)
  dos/fp486/    FP486.EXE DOS TUI & CLI board control utility
  pico/         Raspberry Pi Pico 2 W firmware + pinned SDK/DirtyJTAG/PIO-USB/picotool submodules
  seabios/      SeaBIOS 1.17.0 & SeaVGABIOS with FP-486 board support (seabios.config)
  win/fp486w/   FP486W.EXE Windows 95/98 control utility
rtl/
  audio/        OPL3, Roland SC-55, Roland MT-32 family, synth host, resamplers, HDMI mixer
  board/        Top-level qmtech_486.sv, clocks, memory map, Pico link PHY & mailbox
  bus/          Wishbone memory/I/O decode, RAM arbiter, DMA line mux, i440FX/PIIX3 PCI config
  cpu/          486 Wishbone bus bridge + PicoRV32
  io/           PIC, PIT, RTC, ISA DMA, i8042, media keys, 16550, SB16 DSP/mixer, MPU-401, FDC, RTL8029
  memory/       DDR3 wrapper, arbiter, 2-way RAM cache, write buffer, SPI flash loader
  storage/      SD host/link, SD engine, ATA IDE disk & bus master, ATAPI CD-ROM & CD audio
  video/        HDMI transmitter, standalone VGA/VESA core, and S3 ViRGE/DX core (virge/)
tools/          Vivado TCL scripts, flash packer, sdput.py, synth_pack.py, 720p S3 driver patchers
UberDDR3/       Pinned DDR3 memory controller submodule
```

## Documentation

| Document | Contents |
| --- | --- |
| [`docs/hardware.md`](docs/hardware.md) | Carrier board, JLCPCB BOM/CPL generation, non-SMT BOM, enclosure, and LEDs |
| [`docs/schematic.pdf`](docs/schematic.pdf) | Exported 8-page carrier schematic (KiCad 10) |
| [`board/ERRATA.md`](board/ERRATA.md) | `7628-legend-r2` buck whine root cause, bench measurements, and rework |
| [`docs/synth-core.md`](docs/synth-core.md) | Using the SC-55 and MT-32 core in other FPGA designs |
| [`docs/architecture.md`](docs/architecture.md) | Memory map, flash loader, ISA DMA snooping, PCI, video, storage, network, sound & MIDI |
| [`docs/software.md`](docs/software.md) | `FP486.CFG`, `FP486.EXE`, `FP486W.EXE`, `sdput.py`, Roland `.PAK` packing, 720p S3 drivers |
| [`docs/pico-link.md`](docs/pico-link.md) | Pico 2 W build/flashing, USB console commands, 50 MHz link protocol, mailbox, acceptance checks |
| [`docs/verification.md`](docs/verification.md) | Vivado build/flash flow, Verilator differential testbenches, and mutation suites |
| [`rtl/video/virge/README.md`](rtl/video/virge/README.md) | Standalone S3 ViRGE/DX (86C375) core design, video BIOS checksums, and verification |
| [`rtl/audio/sc55/README.md`](rtl/audio/sc55/README.md) | Standalone Roland SC-55 (Mk I / Mk II / ST) core and ROM layout |
| [`rtl/audio/mt32/README.md`](rtl/audio/mt32/README.md) | Standalone Roland MT-32 / CM-32L / LAPC-I core and tests |
| [`rtl/audio/opl3/README.md`](rtl/audio/opl3/README.md) | Vendored OPL3 FPGA core and local integration notes |

## License

FP-486 is licensed under the **GNU General Public License v3.0** ([LICENSE](LICENSE)), matching the combined FPGA bitstream and firmware. Third-party components retain their respective licenses:

| Component | Path | License |
| --- | --- | --- |
| UberDDR3 | `UberDDR3/` (submodule) | GPL-3.0 |
| OPL3 FPGA | `rtl/audio/opl3/` | LGPL-3.0-or-later / GPL-3.0 |
| Roland SC-55 & MT-32 cores, derived from Nuked-SC55 and Nuked-MT32 (nukeykt) and MAME's MCS-96 (Olivier Galibert) | `rtl/audio/sc55/`, `rtl/audio/mt32/`, [`synth_core.sv` and its files](docs/synth-core.md#files), `tools/synth_pack.py` | GPL-2.0-or-later, MCS-96 parts also BSD-3-Clause |
| ATAPI CD-ROM firmware (86Box port) | `firmware/cdrom/` | GPL-2.0-or-later |
| SeaBIOS & SeaVGABIOS | `firmware/seabios/` | LGPL-3.0 / GPL-3.0 |
| [SeaAwardBIOS](https://github.com/EastCation/SeaAwardBIOS/tree/b8f756ad) POST and Setup | `firmware/seabios/src/award.c`, `award_logo.h` | LGPL-3.0 |
| HDMI transmitter (`hdl-util/hdmi`, with runtime video modes) | `rtl/video/hdmi/` | MIT / Apache-2.0 |
| PicoRV32 | `rtl/cpu/picorv32.v` | ISC |
| Pico SDK & `picotool` | `firmware/pico/pico-sdk/`, `picotool/` (submodules) | BSD-3-Clause |
| Pico DirtyJTAG & Pico-PIO-USB | `firmware/pico/pico-dirtyJtag/`, `pico-pio-usb/` (submodules) | MIT |
| ChaN's FatFs (fetched at build time) | `build/fatfs/` | FatFs (BSD-1-clause style) |

No proprietary ROMs, BIOSes, drivers, or game files are included in this repository. Users must supply their own S3 ViRGE video BIOS (`VIRGE_BIOS`, unless building `VIDEO=vga`) and Roland synth ROM dumps (`SC55_ROMS`, `LA32_ROMS`).
