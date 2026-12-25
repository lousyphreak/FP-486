# Build Flow and Verification

## Vivado Bitstream & Flash Details

- **Place and route:** `make bitstream` runs placement, pre-route physical optimization and routing once each. If setup or hold fails, the build leaves the timing and utilization reports and stops before writing a new routed checkpoint ([`tools/build.tcl`](../tools/build.tcl)). Expected warnings from vendored code and deliberate constructs are demoted to INFO by [`tools/messages.tcl`](../tools/messages.tcl).
- **Fast bitstream updates:** Configuration options are applied in [`tools/bitstream.tcl`](../tools/bitstream.tcl) from `routed.dcp`, so tweaking flash/config properties rewrites only the bitstream.
- **Quad-SPI boot:** `make flash` writes the bitstream and the firmware image (`0xC00000`) to the QMTECH core board's S25FL256L via `openFPGALoader` through the Pico's DirtyJTAG (`JTAG_CABLE`, `JTAG_FREQ`). Quad reads at 50 MHz configure the FPGA in ~0.3 s instead of ~15 s on x1 SPI. Quad reads require the flash's QE bit (factory-set on QMTECH modules; `openFPGALoader` cannot set QE on the S25FL256L).
- **BIOS-only updates:** `make flash-firmware` rewrites only the firmware area at `0xC00000` and reloads the FPGA—no Vivado rebuild needed.

## Experimental 1080p60 HDMI route

The standalone DDR3 framebuffer experiment targets the Pico carrier pinout in [hdmi_pins_pico.xdc](../constraints/hdmi_pins_pico.xdc). The experiment came before the FP-486 system could switch HDMI modes: the system now starts in 720p60 and [changes to modes up to 1920×1200 at 60 Hz](architecture.md#hdmi-output) at runtime. With the local sibling project available, run `make -C ../hdmi-framebuffer -j24 pico1080` to build its SRAM image. The framebuffer fills itself with eight colour bars and a one-pixel checkerboard after DDR3 calibration.

VIC 16 needs 2200 × 1125 × 60 = 148.5 MHz. A 10-bit DDR serializer needs 742.5 MHz to send 1.485 Gb/s per lane. Vivado 2026.2 routed both clock arrangements on the XC7K325T-1 with the same 742.5 MHz MMCM VCO and no relaxation of the serializer clock period.

| Serializer / pixel clock | Worst setup | Worst hold | Serializer minimum-period slack |
| --- | ---: | ---: | ---: |
| BUFG / BUFG | +0.857 ns | +0.084 ns | −0.253 ns |
| BUFIO / BUFR | +1.695 ns | +0.067 ns | −0.061 ns |

The BUFIO route has one failing timing endpoint. The 1.347 ns period is shorter than the rated 1.408 ns minimum at the BUFIO input. [DS182, tables 36–37](https://www.mouser.com/pdfDocs/ds182_Kintex_7_Data_Sheet.pdf#page=43) gives 625 MHz for BUFG and 710 MHz for BUFIO. A generated bitstream does not establish hardware operation. [Project F](https://github.com/projf/display_controller) reports success with a TMDS141 buffer on Nexys Video. The [FP-486 schematic](../board/hdmi.kicad_sch) uses a [TPD12S016](https://www.ti.com/lit/ds/symlink/tpd12s016.pdf#page=15) for TMDS protection and has no active TMDS redriver.

The standalone result covers scanout at 248.832 MB/s of active RGB565 data. A system build would also need to accommodate the regional pixel clock, widen the raster coordinates to 12 and 11 bits, update VGA and ViRGE scaling, blanking and line-fetch deadlines, and retime the 48 kHz audio divider and OPL resampling in [hdmi_audio.sv](../rtl/audio/hdmi_audio.sv).

## Simulation and Test Suite

Run all non-ROM Verilator and host tests with:

```sh
make test
```

Individual test targets and mutation suites:

| Target | What it tests |
| --- | --- |
| `make loader-test` | `flash_loader.sv` against a SPI flash model through the RAM arbiter and cache into a DDR3 model, with CPU and ISA DMA accesses to the loaded BIOS images. |
| `make cache-test` | `ram_cache.sv` and `ddr_write_buffer.sv` (both 64-line and board-sized 16,384-line 2-way) against a memory model with random stalls/latency, verifying data and fabric-clock hit/miss/post latencies. |
| `make arbiter-test` | `ddr_arbiter.sv` with random RAM cache, video, synth and display traffic: checks field routing, ACK routing, starvation bounds of every master, the display's share when it is late, and locked CPU priority. |
| `make display-bandwidth-test` | The display's reads at 1920×1200 with 32 bits against ten loads from the other masters, on the real DDR3 controller with its PHY replaced. Every row must arrive within its line. |
| `make vga-test` | The board's VGA and the HDMI output's port `554h`: 20,000 random register sets must give the same picture settings as the ViRGE's display, small pictures in five formats must match pixel for pixel, and a CPU reset must bring 720p back. |
| `make dma-test` / `dma-mutate` | Dual 8237A ISA DMA behind I/O decode, RAM arbiter, and cache with snoop model vs. an 8237A reference across 8 parallel seeds + port fuzzing. `dma-mutate` injects 29 RTL faults. |
| `make ring-test` / `ring-mutate` | The ViRGE's command DMA ring between CPU and DDR3: bus bridge, RAM arbiter, RAM cache and `ring_guard.sv` with a pin model of a 486 with write-back L1. After every sync the ring read from DDR3 must hold all earlier CPU writes. 8 parallel seeds. `ring-mutate` injects 17 RTL faults. |
| `make voodoo-display-test` | The Voodoo's picture on the HDMI output: every pixel of 720p frames with pictures from 320×200 to 1024×768 and random gamma tables, switches to and from the ViRGE's picture with its hardware cursor, and new buffers in the blanking and in the middle of a frame. |
| `make -C rtl/video/voodoo/sim test` | The Voodoo with the G3D core: traces of register writes, textures and frame buffer accesses give the same pictures in the RTL, with the whole core and with only its Voodoo part, and in the core's model, also while the core's own interface is used in between and while the CPU pauses. The core's performance counters have to match what was written. `make compare` plays them against pictures from 86Box (`reference/`) |
| `make pci-test` | `pci_config.sv` behind `wb_io_decode.sv` with random dword/partial `CF8h`/`CFCh` traffic, BAR4/NIC relocation, and command enable bits. |
| `make g3d-test` | The experimental G3D core against its C++ model: scenes and random state, on the core alone and through its bus interface with ViRGE traffic, resets while it draws, stalls and latencies; every byte in memory is compared. |
| `make net-test` | `rtl8029.sv` + Pico mailbox + link PHY vs. a pin-level Pico model (`net.c`), testing PROM/EEPROM, remote DMA widths, address/broadcast/multicast/promiscuous filters, runts, ring wrap/full, WLAN commands, and Pico disconnect recovery (4 seeds). |
| `make ide-test` / `ide-mutate` | Single-disk `ide_disk.sv` + `ide_busmaster.sv` lockstep against 86Box v6.0 (`hdc_ide.c`, `hdc_ide_sff8038i.c`, SHA-256 verified) across 6 image sizes, DMA PRD edge cases and card errors. The shared-card simulation checks both disks’ geometry, data and locks while interleaving IDE with floppy, CD-ROM, audio and BIOS traffic. `ide-mutate` injects 109 faults. |
| `make sd-host-test` | `sd_host.sv` + `sd_link.sv` against an SDHC card model on `CMD`/`DAT0`, checking framing, CRCs, high-speed init, 1–32 sector reads/writes, bus contention, and mid-transfer CRC error abort. |
| `make fdc-test` / `fdc-mutate` | `fdc.sv` lockstep against QEMU v9.2.0 `hw/block/fdc.c` (SHA-256 verified) across 8 disk image geometries/states (including read-only and empty) with PIO/DMA/seeks/resets/media changes. [The reference adapter](../rtl/io/sim/fdc_qemu.c) models the board's drive selection, disk-change latch, media replacement, empty-drive READ ID and DREQ reset behavior. `fdc-mutate` injects 49 faults. |
| `make cd-fw-native-test` / `cd-test` | ATAPI CD-ROM firmware (`firmware/cdrom/`) natively and on `cdrom_drive.sv` (PicoRV32) + `cd_audio.sv` against 86Box v6.0's ATAPI/MMC reference for ISO and BIN/CUE images, DMA, and CD audio. |
| `make sb-test` / `sb-mutate` | `sb_dsp.sv` + `sb_mixer.sv` lockstep against DOSBox Staging v0.83.1 (SHA-256 verified) as SB 2.0, SB Pro 2, and SB16 across 11 directed scenarios + 8 random seeds per card at 100 MHz. `sb-mutate` injects 64 faults. |
| `make mpu-test` / `mpu-mutate` | `mpu401.sv` lockstep against DOSBox Staging v0.83.1 across 10 intelligent/UART scenarios + 8 random seeds (40,000 accesses each) at 2 MHz and 100 MHz. `mpu-mutate` injects faults, including the UART busy rule. |
| `make midi-test` | Shared 31,250-baud MIDI arbiter (`sb_dsp.sv`, `mpu401.sv`, `midi_port.sv`): replies, IRQ 9, queue backpressure, MPU UART bursts into its buffer without busy, per-source write ordering without lost bytes, and serial bit timing. |
| `make resampler-test` | `synth_resampler.sv` vs. bit-exact C++ model at SC-55 Mk I/II and LA32 rates (<0.002 dB passband ripple, <−85 dBFS THD+N, ≥84 dB stopband rejection). |
| `make sb-resampler-test` | `sb_resampler.sv` vs. bit-exact C++ model across 3.9–46 kHz, rate sweeps, DMA gaps, pause/restart, and direct DAC writes (<0.01 dB ripple, <−86 dBFS THD+N, ≥90 dB image rejection). |
| `make mixer-test` | `audio_mixer.sv` vs. bit-exact C++ model across random sources, −62 to 0 dB steps, mute, gain, line switches, bass/treble shelves, SB Pro filter, voice AC coupling (held DAC level fades, 20 Hz within 0.05 dB), and saturation. |
| `make media-keys-test` | `media_keys.sv` volume/mute filtering across random scan-set-2 traffic, scan-set switches, and resets. |
| `make fp486-test` | Builds `FP486.EXE` natively for Linux against a board port model, exercises all CLI/TUI commands and `FETCH` against `tools/sdput.py` on a FAT32 image, and verifies the filesystem with `fsck.fat`. |
| `make synth-test` | *(Requires local ROM dumps in `SC55_ROMS` / `LA32_ROMS`, default `firmware/roland/`)* All SC-55 and MT-32 tests, about six minutes on a busy 16-core machine: tunes through `synth_host.sv` with slow DDR3 reads, starts cut short at random moments, the MT-32 family byte for byte against Nuked-MT32, its CPU in lockstep and with random programs, its sound chips and the SC-55's GP against recorded traces, slow envelopes, a GM Reset on ST, and the SC-55 CPUs' shared RAM. `make synth-lint` checks the core alone with either synth left out. `ONLY=text` selects tests by name ([SC-55](../rtl/audio/sc55/README.md#simulation), [MT-32](../rtl/audio/mt32/README.md#tests)). |

Standalone core test suites (including mutation and out-of-context synthesis):
- **S3 ViRGE/DX:** `make -C rtl/video/virge test` / `lint` / `mutate` / `synth` ([`rtl/video/virge/README.md`](../rtl/video/virge/README.md))
