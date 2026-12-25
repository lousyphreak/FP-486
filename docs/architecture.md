# System Architecture

FP-486 connects a physical 3.3 V 486 CPU to a Kintex-7 Wishbone bus (`rtl/board/qmtech_486.sv`) with 256 MiB DDR3, a PCI chipset, S3 ViRGE/DX (or VGA/VESA) graphics, IDE/ATAPI/floppy storage over microSD, Sound Blaster 16 + OPL3 + MPU-401 + Roland synths over HDMI audio, and a Raspberry Pi Pico 2 W for external I/O and Wi-Fi.

## Memory Map and Flash Loader

The CPU and DMA use the lower **224 MiB** of DDR3 (`0000000`–`DFFFFFF`) as system RAM. SeaBIOS marks the top 32 MiB (`E000000`–`FFFFFFF`) reserved in E820. The CPU can read this entire window. CPU writes are ignored except through the active VGA/VESA framebuffer. DMA has no access to the reserved window.

| DDR3 range | Use |
| --- | --- |
| `0000000`–`DFFFFFF` | System RAM (224 MiB), behind a 2-way 256 KiB cache + write-combining buffer |
| `E000000`–`E3FFFFF` | Synth ROM window (4 MiB, shared between SC-55 and MT-32 family) |
| `E400000`–`F7BFFFF` | Available for read-only firmware loaded at reset (19.75 MiB) |
| `F7C0000`–`F7FFFFF` | VGA planar memory (`VIDEO=vga` build only) |
| `F800000`–`FFFFFFF` | VESA framebuffer (8 MiB for `VIDEO=vga`). ViRGE/DX uses the first 4 MiB. |

The reserved window uses one 32 MiB address decode. Reads bypass the 486 L1. The FPGA RAM cache can retain firmware lines, and the flash loader updates them on full reset. Synth and video writes bypass that cache, so raw reads of their backing memory can be stale. Use the normal device interfaces for live data. The VGA build routes the linear framebuffer through the video port in all modes.

The BIOS and video BIOS live in the configuration flash's firmware area at `C00000h`, after the bitstream. Every full CPU reset (at power-on and from the keyboard controller) loads them into DDR3 at `E0000` and `C0000` ([`rtl/memory/flash_loader.sv`](../rtl/memory/flash_loader.sv)) and holds the CPU in reset until the load completes (~63 ms at 100 MHz).

The 128 KiB system ROM ends at 1 MiB. SeaBIOS relocates its initialization code, including [Setup](software.md#bios-setup) and FatFs, to temporary RAM during POST. The OS can reclaim that space after boot. Runtime BIOS code stays in the F segment. Writable low-memory data and the ATAPI buffer still use upper memory outside the F segment.

The firmware area holds pieces sequentially, each with a 12-byte header (magic `FPRM`, little-endian RAM address, and length) followed by its data; the first piece without the magic (as on erased flash) ends the load. The loader reads with single-bit Fast Read at a quarter of the Wishbone clock via `STARTUPE2` and pauses the clock while a RAM write is outstanding. A BIOS written to flash takes effect on the next full reset (`make flash-firmware VIRGE_BIOS=<image>` swaps the video BIOS without re-running Vivado). The 486 and RAM cache then treat both ranges as ordinary write-back memory so SeaBIOS can update its variables there, and ISA DMA reaches them like other RAM. The reset vector alias at `FFFF0000` maps to `F0000` (uncached by the 486). A soft reset (`SRESET`) from the Pico does not reload flash.

At the end of POST, [SeaBIOS](../firmware/seabios/src/malloc.c) marks the occupied upper memory with an option ROM header. It also publishes the free span in a UMBPCI-compatible `$UMBTbl!` table for [FreeDOS UMBM](software.md#freedos-upper-memory). UMBM scans 4 KiB boundaries starting at `C8000h`. The table occupies the first such boundary after the video ROM and reports a segment and length in paragraphs up to the reserved header. UMBM copies the entry before DOS reuses the table's storage.

## ISA DMA and Cache Snooping

Both AT 8237A DMA controllers are implemented ([`rtl/io/isa_dma.sv`](../rtl/io/isa_dma.sv)): channels 0–3 at `00h–0Fh`, channels 4–7 at `C0h–DEh`, and page registers at `81h–8Fh`. Channel 4 cascades, and channels 5–7 move 16-bit words within 128 KiB pages.

Each controller buffers one 16-byte line. Reads from memory are served from a fetched line; writes to memory collect in the line and flush when leaving the line, at terminal count, on channel reprogramming, when software reads address/count/status, or after 4 µs idle. The CPU is held and snooped once per 16-byte line rather than once per transfer. CPU modifications inside an already-fetched line are visible only on the next fetch, and reprogramming a channel drops its fetched line.

## PCI Chipset

Software sees an Intel i440FX host bridge (`00:00.0`), PIIX3 ISA bridge (`00:01.0`) and IDE controller (`00:01.1`), the ViRGE/DX (`00:02.0`), and the RTL8029AS network card (`00:03.0`; builds with `G3D=1` add the [G3D core](../rtl/video/g3d/README.md) as `00:04.0`, and with `VOODOO=1` a Voodoo Graphics as `00:05.0`) via configuration mechanism #1 at `CF8h`/`CFCh` ([`rtl/bus/pci_config.sv`](../rtl/bus/pci_config.sv))—the same chipset layout QEMU and 86Box present.

- The IDE function's BAR4 places the 16-byte SFF-8038i bus-master block (`C000h` under SeaBIOS), enabled via its command register (bit 0 I/O, bit 2 bus master). SeaBIOS enables both primary (`40h`) and secondary (`42h`) IDE decode bits in PIIX3 config, programs PIIX3's Edge/Level Control Registers (`4D0h`/`4D1h`, implemented in [`rtl/io/dual_pic.sv`](../rtl/io/dual_pic.sv)) for routed PCI IRQs, exposes the PCI BIOS (`INT 1Ah B1xxh`), uses DMA for its own disk I/O outside V86 mode (Windows/EMM386), and issues `SET FEATURES` for the highest Ultra DMA mode so DOS drivers like `UIDE` / `UHDD` accept the drive. Legacy IDE ports remain decoded regardless of timing registers; registers `40h–7Fh` are plain read/write storage with chip reset values.
- The IDE bus master shares the 16-byte line port with ISA DMA line by line, snooping the 486's cache once per line. Its PRD table and buffers may lie anywhere in the 4 GiB space (memory past RAM reads as `FFh` and drops writes).

## Video

Both display cores share the optional [DOS game pacer and recorder](game-timing.md) on the CPU write path to `A0000h–BFFFFh`. Ports `570h`, `574h` and `578h` control pacing and read back VGA activity. Ctrl+Alt+F12 freezes a recording in hardware.

### S3 ViRGE/DX (`VIDEO=virge`, default)

The default build instantiates an S3 ViRGE/DX (86C375) PCI 2D/3D accelerator at `00:02.0` ([`rtl/video/virge/README.md`](../rtl/video/virge/README.md)). SeaBIOS maps BAR0 (the 64 MiB LFB + MMIO window) at `E0000000`, routes `INTA#` to IRQ 10 through PIIX3 `PIRQB` (with a `$PIR` table), and runs the S3 option ROM at `C0000`. All VGA ports, `A0000–BFFFF`, and memory accesses outside RAM route to the core, which decodes its own BARs; the ROM BAR stays empty because the video BIOS comes from flash. The 4 MiB of VRAM occupies DDR3 `F800000–FBFFFFF`, scaled to 1280×720 HDMI. IRQ 10 is also a Sound Blaster option (`FP486 SB /I:10`); do not assign both to IRQ 10.

The ViRGE's command DMA reads its ring straight from DDR3, past the CPU's caches. [`rtl/bus/ring_guard.sv`](../rtl/bus/ring_guard.sv) makes the ring write-through in the 486's L1, snoops out lines the L1 held before and empties the RAM cache's write buffer before the ViRGE reads up to a new write pointer.

Programs see vertical retrace synchronized to HDMI in every mode so page-flipping games do not tear. For DOS games paced to VGA's 70 Hz text/320×200 retrace, `FP486 VIDEO /70` (bit 0 of port `528h`) gives faster modes their native retrace rate until `FP486 VIDEO /60` or reset. Modes at least 1280 pixels wide have square pixels on the HDMI frame, and a mode of its size displays 1:1. All others are shown as 4:3.

### Voodoo Graphics (`G3D=1 VOODOO=1`)

SeaBIOS maps the 16 MiB of the Voodoo (`121A:0001`, `00:05.0`) at `E5000000`. It has no interrupt. Its picture goes through the ViRGE's display ([`rtl/video/video_virge.sv`](../rtl/video/video_virge.sv)): while the Voodoo is on, the output shows its 16-bit buffer as 4:3 in the current HDMI mode, with the same filters. The colours go through the Voodoo's gamma table of 33 entries before they are scaled. The switch between the two cards and the picture's size take effect with the next frame, so no frame shows parts of both. A new buffer address counts from the next row that is read: in the blanking, that is a new frame, and otherwise the picture tears at that row, as on the card.

### Legacy VGA/VESA (`VIDEO=vga`)

`VIDEO=vga` builds the standalone VGA core ([`rtl/video/vga_display.sv`](../rtl/video/vga_display.sv)) driven by SeaVGABIOS (no proprietary video BIOS required). It exposes custom VESA registers at `540h–550h`, places VGA planar memory at DDR3 `F7C0000` and the VESA frame buffer at `F800000`, and has no PCI function.

### Linux HDMI Capture Helpers

### HDMI output

Both display devices draw through the same core, [`rtl/video/display`](../rtl/video/display), which scales the PC's picture to the HDMI mode. [`rtl/video/video_output.sv`](../rtl/video/video_output.sv) starts in 720p at 60 Hz and changes to any other timing up to 1920×1200 at 60 Hz (154 MHz) at runtime, by reprogramming the video MMCM. A PC reset goes back to 720p. The sound does not depend on the video clock: it runs from the 100 MHz system clock.

Port `554h` controls it, with dword accesses only. A write has the register in bits 31:28 and the value below. Reads return the register last selected through register 0, with the values that are active.

| Register | Value |
| --- | --- |
| 0 | Write: register to read. Read: status, `56h` in bits 31:24, clock losses (15:12), modes that did not start (11:8), switches (7:4), a late row since the last switch (1), picture on (0) |
| 1, 2 | Horizontal: active (12:0) and front porch (25:13), sync (12:0) and total (25:13) |
| 3, 4 | Vertical: active (11:0) and front porch (23:12), sync (11:0) and total (23:12) |
| 5 | Positive hsync (11) and vsync (10), VIC (9:3), RGB range (2:1), DVI (0) |
| 6 | Reference divider (23:17), multiplier in eighths (16:7) and serial divider (6:0) for a pixel clock of 200 MHz / divider × multiplier / serial divider / 5. Writing it switches to the mode in 1 to 6. |
| 7 | CRT look (2), filter (1:0): 0 nearest, 1 sharp bilinear, 2 hq4x |
| 8 | Write only: index (20:16) and gains (15:0) of the CRT look ([`crt_pkg.sv`](../rtl/video/display/crt_pkg.sv)) |

If the clock does not start with new settings, the last mode that worked comes back. `FP486 VIDEO` offers the modes in the monitor's EDID.

The display reads DDR3 through its own port of [`ddr_arbiter.sv`](../rtl/memory/ddr_arbiter.sv). It gets a turn of up to 16 lines after every other owner's turn. When a row is late, the others are cut to 2 requests a turn. That covers 1920×1200 with 32 bits (553 MB/s) beside random traffic from all other masters.

On Linux, [`tools/hdmi_view.sh`](../tools/hdmi_view.sh) and [`tools/hdmi_grab.sh`](../tools/hdmi_grab.sh) are optional V4L2/PipeWire helpers for viewing or grabbing 1920×1080 frames from a MacroSilicon USB HDMI capture dongle (`HDMI_DEVICE`).

## Storage

All drives are backed by contiguous image files on the microSD card's FAT32 volume, mounted by SeaBIOS from `FP486.CFG` (or default filenames `HDD.IMG`, `FDD.IMG`, `CD.CUE`/`CD.ISO`) via the SD engine at `500h–51Fh` ([`rtl/storage/sd_disk.sv`](../rtl/storage/sd_disk.sv)).

- **SD engine (`500h–51Fh`):** Serves 1–32 sector card transfers for SeaBIOS and `FP486.EXE`, manages image slot extents, read-only flags, and locks. Raw card writes overlapping any mounted slot are refused. SeaBIOS locks both hard disk slots at boot, including empty slots, until the next reset. Port `518h` holds a one-shot boot-device override that survives CPU reset and clears at power-on or once read by SeaBIOS. The BIOS engine and drives arbitrate card access (BIOS engine has priority), and writes from either side invalidate the other's cached sectors.
- **Primary IDE hard disks (`1F0h–1F7h`, `3F6h`, IRQ 14 — [`rtl/storage/ide_disk.sv`](../rtl/storage/ide_disk.sv), [`rtl/storage/ide_busmaster.sv`](../rtl/storage/ide_busmaster.sv)):** The primary master (SD slot 0) and optional slave (slot 3) have independent ATA task files, geometry, transfer modes and interrupt state. Both use a single command engine, bus master and 16 KiB dual-port RAM. The 32-sector buffer handles read-ahead (up to 16 sectors per `CMD18`) and batched writes (`CMD25`). Changing drives discards cached reads. A pending write retains its destination through an ATA soft reset. Both disks support 16/32-bit PIO, `READ`/`WRITE MULTIPLE` (up to 16 sectors) and bus-master DMA. They advertise PIO 0–4, MWDMA 0–2 and UDMA 0–5. Geometry is 16 heads × 63 sectors per track, up to 65,535 cylinders. Images smaller than 1,008 sectors leave the drive absent. SeaBIOS sets the AT CMOS type and geometry for each populated position.
- **Secondary IDE ATAPI CD-ROM (`170h–177h`, `376h`, IRQ 15 — [`rtl/storage/cdrom_drive.sv`](../rtl/storage/cdrom_drive.sv)):** 8× ATAPI CD-ROM drive (plus secondary half of the PIIX3 bus master) backed by a PicoRV32 running a C port of 86Box's ATAPI/MMC command set ([`firmware/cdrom/`](../firmware/cdrom/)). Mounts `.ISO` or `.CUE`/`.BIN` images in SD slot 2. Red Book CD-DA tracks stream directly from the SD card through [`rtl/storage/cd_audio.sv`](../rtl/storage/cd_audio.sv) and a dedicated resampler into the mixer's CD input at 48 kHz.
- **Floppy controller (`3F0h–3F5h`, `3F7h`, IRQ 6, DMA 2 — [`rtl/io/fdc.sv`](../rtl/io/fdc.sv)):** 82077AA modeled after QEMU's `isa-fdc`. Drive A detects geometry from image size. SeaBIOS supports 720 KB, 1.44 MB and 2.88 MB. Read-only slots report write-protect. Mounting or ejecting sets the disk-change latch. A step to another cylinder with media inserted clears it. DIR bit 7 exposes the latch only when DOR selects the drive and enables its motor. OS/2 checks polarity with all motors off, so this bit must read zero then. Update SeaBIOS with the FPGA so INT 13h selects the drive before sampling DIR.

## Network

The board implements a Realtek RTL8029AS (PCI NE2000) at `00:03.0` ([`rtl/io/rtl8029.sv`](../rtl/io/rtl8029.sv)). SeaBIOS assigns a 32-byte I/O BAR at `C100h` and routes `INTA#` to IRQ 11 via PIIX3 `PIRQC`. It provides 32 KB buffer RAM, byte/word/dword remote DMA, physical/broadcast/multicast-hash/promiscuous filtering, and page 3 configuration / 93C46 EEPROM contents (matching QEMU/86Box).

Frames bridge over the [Pico–FPGA link](pico-link.md) to the Pico 2 W's 2.4 GHz Wi-Fi radio in raw Ethernet mode—the PC uses the radio's MAC address and runs its own TCP/IP/DHCP stack (DOS `NE2000 0x60 11 0xC100` packet driver, Realtek drivers, or built-in Windows 98 / Linux drivers). Supports open and WPA2-Personal networks (not WEP, WPA3-only, or Enterprise).

## Sound, MIDI, and Roland Synths

### Sound Blaster (`220h`, OPL3 `388h` / `220h–223h`)

Default configuration is a Sound Blaster 16 at `220h`, IRQ 5, 8-bit DMA 1, 16-bit DMA 5 (`BLASTER=A220 I5 D1 H5 P330 T6`). Port `52Ch` (configured via `FP486 SB` and preserved across CPU resets) switches between SB16 (`T6`), SB Pro 2 (`T4`, DSP 3.02), and SB 2.0 (`T3`, DSP 2.01) and selects IRQ (`2`/`5`/`7`/`10`), 8-bit DMA (`0`/`1`/`3`), and 16-bit DMA (`5`/`6`/`7`, or the 8-bit channel). Mixer registers `80h`/`81h` also read and update IRQ/DMA channels.

The mixer is a CT1745 across all card types (with SB Pro registers mapped onto it; the SB Pro output filter in register `0Eh` applies only in SB Pro 2 mode). Recording delivers silence. DSP output is timed by a phase accumulator and resampled to 48 kHz via a 128-tap Kaiser-windowed sinc across 4–45.5 kHz, AC-coupled like the cards' voice input (a held DAC level fades instead of leaving a DC offset), then mixed with OPL3, PC speaker, CD audio, and the synth line input with CT1745 volumes (−62 to 0 dB in 2 dB steps), output gain, and bass/treble shelves.

### Keyboard Volume Keys

[`rtl/io/media_keys.sv`](../rtl/io/media_keys.sv) intercepts scan-set-2 Volume Up/Down/Mute sequences before the i8042 so DOS/Windows never see them. Volume Up/Down steps the CT1745 master volume registers (`30h`/`31h`) by 2 dB; Mute silences HDMI separately. Works with PS/2 keyboards in scan set 2 (USB keyboard media keys use a separate HID report not forwarded by the Pico).

### MIDI and MPU-401 (`330h`, IRQ 9)

Both the Sound Blaster DSP (command `38h` and UART commands `34h–37h`) and the intelligent-mode MPU-401 ([`rtl/io/mpu401.sv`](../rtl/io/mpu401.sv), matching DOSBox Staging with 8-track sequencer, conductor, tempo/timebase, and UART mode via `3Fh`) feed a shared 31,250-baud internal MIDI stream into the active Roland synth. The MPU-401 buffers 256 bytes ahead of the 16-byte shared queue and flushes pending bytes on reset so drivers like Doom's DMX do not time out. In UART mode its busy bit (DRR) is set only while that buffer is full, so a burst is taken at once; drivers that wait for DRR only briefly and then drop the byte (Monkey Island) lose nothing. The MPU leaves the queue's last two free entries to the DSP, so a DSP MIDI write that found the DSP ready is never ignored. There is no external MIDI connector; MIDI input/recording is unsupported.

### Roland Synth Host (`530h–53Fh`)

The synth host ([`rtl/audio/synth_host.sv`](../rtl/audio/synth_host.sv)) connects the board-independent [synth core](synth-core.md) ([`rtl/audio/synth_core.sv`](../rtl/audio/synth_core.sv)) to the I/O ports, DDR3 and the MIDI stream. The core runs either the [SC-55](../rtl/audio/sc55/README.md) (Mk I, Mk II, ST) or the [MT-32 family](../rtl/audio/mt32/README.md) (MT-32 1.0x/2.0x, CM-32L, LAPC-I, CM-64 LA, CM-32LN, LAPC-N, CM-500 LA) from user-supplied ROM dumps uploaded into the 4 MiB DDR3 window at `E000000`. The synth keeps running across CPU resets.

- Uploads go through an address register and auto-incrementing 32-bit data port while the synth is stopped; starting validates the `FP486ROM` header, clears both 16 KiB 2-way ROM caches (wave/PCM below `300000h`, program/control above), loads on-chip MCU or reverb ROMs into block RAM while it clears the work and delay RAMs, and releases reset.
- Only one synth runs at a time, so both share one 32 KiB work RAM, one 32 KiB on-chip ROM image and one 16K × 16 delay RAM in the core.
- Output (64 kHz Mk I, ~66.2 kHz Mk II/ST, or 32 kHz MT-32 family) is converted to 48 kHz by a 64-tap, 128-phase Kaiser-windowed sinc resampler ([`tools/synth_resampler_coefficients.py`](../tools/synth_resampler_coefficients.py)) and fed into the mixer's line input (`2Eh` / `38h–39h`, muted on mixer reset until raised by `FP486 SYNTH` or a mixer).

## Pico–FPGA Link

See [`docs/pico-link.md`](pico-link.md) for the 50 MHz 4-bit half-duplex link, peripheral mailbox layout (COM1, BIOS console, PS/2, USB HID, RTC, HDMI EDID, SRESET, and WLAN), and Pico 2 W firmware details.

### PS/2 keyboard and mouse

The [i8042](../rtl/io/i8042.sv) samples reads of ports `60h` and `64h` once and returns the bus acknowledgement after six 8.33 MHz ISA clocks (720 ns). OS/2 Warp's `MOUSE.SYS` counts status reads while waiting for the mouse to finish its reset self-test. A single fabric clock per read lets that loop expire before a physical mouse can reply. Buffered writes, A20 changes and fast port `92h` retain their own handshakes.

The Pico routes each PS/2 port to the corresponding physical connector unless a USB HID device owns it. A controller port can therefore be present with no responding device. The guest sees the actual mouse's identification and self-test bytes on the physical path.
