# S3 ViRGE/DX (86C375) core

This is the design for an S3 ViRGE/DX in synthesizable SystemVerilog: the S3 extended registers, the S3d engine's 2D and 3D units, the primary stream of the Streams Processor, the RAMDAC modes and the chip's interrupts. VGA compatibility comes from a copy of the board's VGA core (`rtl/video/vga_*`), adapted in this folder; the originals stay unchanged. The ViRGE is built and verified as a standalone core in this folder, like the SC-55 and MT-32. Since phase 5 the board builds it as its graphics by default (`VIDEO=virge`, see [docs/architecture.md](../../../docs/architecture.md#video)).

The core follows the chip's documented internal organisation:
- independent command and S3d FIFOs;
- a memory port controller that arbitrates the memory clients by the databook's priorities, thresholds and timeouts;
- a CRTC that times the display from its registers;
- a pipelined pixel path (filter, generate, light, fog, alpha blend) with real FIFO, busy and status behaviour.

Emulators are used only as test references. Where they are known approximations, the core follows the databook, and the testbench lists each deviation.

Phases 1 to 5 are built and tested:
- phase 1: the host interface, PCI configuration, the extended registers, the address decode, both FIFOs, status and interrupts, the S3d register file and the CPU's path to video memory through the MIU;
- phase 2: VGA (registers, graphics controller, CRTC timing, DAC), the display with the RAMDAC modes, the primary stream and the hardware cursor, and the S3 banking and memory mapping;
- phase 3: the S3d 2D unit (BitBLT from the screen or by image transfer, rectangle fill, line, polygon, wide 128-bit path);
- phase 4: the S3d 3D unit (3D lines, Gouraud and textured triangles, mipmaps, perspective, lighting, fog, Z/MUX/destination/texture caches);
- phase 5: board integration as the default graphics core (`VIDEO=virge`).

[Status](#status) records the test, timing and resource results for each milestone; the rest of this document records the research and design notes.

## Scope

| Block | Status |
|---|---|
| S3d 2D unit (BitBLT, rectangle fill, line, polygon, image transfer) | Built (phase 3) |
| S3d 3D unit (lines, triangles, texturing, Z, MUX buffering, fog, alpha) | Built (phase 4): 3D lines, Gouraud and textured triangles (all eight texel formats, every filter, mipmaps, wrap and border, perspective, lighting, source alpha and fog) with Z, MUX buffering, alpha blending and clipping at 8/16/24 bpp, with the Z, destination and texture caches |
| S3 extended registers (CR2D–CR6F, CR81–CR91, SR08–SR1C), PCI configuration, MMIO map | Built (phase 1) |
| Interrupts: vertical retrace, S3d engine and FIFO conditions (MM8504), PCI INTA | Built (phase 1); S3d done comes from the 2D unit (phase 3), the 3D unit adds its own |
| Primary stream of the Streams Processor (needed for 32 bpp, and used by drivers for 16 and 24 bpp) | Built (phase 2) |
| VGA (sequencer, graphics controller, attribute controller, CRTC, DAC) | Built (phase 2): a copy of the board's `rtl/video/vga_*` core with the S3 registers, banking and display formats |
| Clock synthesizer (SR10–SR18), RAMDAC sense, DPMS, memory timing (CR68, MM8204) | Registers only: they store and read back what software writes |
| Command DMA (MM8590–MM859C): S3d commands from a ring in system memory | Built, see [Command DMA](#command-dma) |
| Video DMA (MM8580–MM8588) | Not built: the CPU writes video memory in the shared DDR3 directly. Registers documented below |
| Secondary stream (video overlay: YUV/KRGB, scaling, colour and chroma key, blending) | Documented, not built now |
| Hardware cursor (64×64, MS-Windows and X11 modes, CR45–CR4F, CR55 bit 4) | Built: in the enhanced modes and over the primary stream, its pattern read once a frame |
| DDC/I²C serial port (MMFF20), local peripheral bus / Scenic Highway (MMFF00–MMFF5C) | Documented, not built now |
| Big-endian apertures (upper 32 MiB of BAR0, CR53/CR54/CR61 byte swapping) | Documented, not built now |

## Sources

| Source | Use |
|---|---|
| [ViRGE databook DB019-B](https://vgamuseum.info/images/doc/s3/virge.pdf), 384 pages | Primary specification: internal organisation (Figure 15-1), memory access priorities (7.5), MMIO map (Table 15-1), every register, S3d programming and pixel colouring (15.4) |
| [ViRGE/VX databook DB025-A](https://archive.decromancer.ca/bitsavers.org/components/s3/DB025-A_ViRGE_VX_Integrated_3D_Accelerator_Jun1996.pdf) | Same S3d engine, later text; cross-check for ambiguous register descriptions |
| [ViRGE/MX databook](https://vgamuseum.info/images/doc/s3/virgemx.pdf), July 1998, 523 pages | The newest description of the S3d engine (sections 15.4 and 19, Appendix B). Its "extended S3d mode" (MMB508 bit 31, fast bilinear, log-D mip selection) is MX-only; the ViRGE-compatible mode is a cross-check for DX register text |
| [ViRGE/DX & GX product overview PO036-B](https://www.dosdays.co.uk/media/s3/ViRGE_DX_GX/ViRGE_DX_GX_Product_Overview.pdf) | DX changes: 170 MHz RAMDAC, parallel perspective engine, SmartFilter, Streams Processor vertical interpolation and colour controls, 1 MiB configurations |
| 86Box `src/video/vid_s3_virge.c`, pinned master commit, GPL-2.0-or-later | Golden model for register behaviour, the 2D engine and, with listed deviations, the 3D engine; DX-specific `_375` sampling paths |
| DOSBox-X `src/hardware/vga_s3d.cpp` | Second opinion where 86Box lacks a feature (Alpha4/Blend4/palettised texels, M2TPP/M8TPP/V2TPP, 8 bpp destination, Z compare 000) |
| xf86-video-s3virge, Linux `s3fb.c`, Haiku, Mesa 7.0 `s3v` DRI | Register usage by real drivers: BIOS-less mode set, PLL order, CR36/CR68 straps, triangle setup as the hardware expects it |
| MAME `s3virge.cpp` | Strap value `0x0aff0912` measured on a Diamond Stealth 3D 2000 Pro |
| [S3D Toolkit 2.6](https://github.com/kytulendu/S3DTK) (S3 copyright, test software only) | DOS sample programs that drive the S3d engine directly |

The S3 databooks and the S3D Toolkit are proprietary. The core is written from them, but no text from them is copied here. 86Box and DOSBox-X are GPL and are compiled only into the testbench, as DOSBox Staging is for `make sb-test`.

No 86C375 databook is public, and no bit-level captures from a real card exist. DX-only behaviour comes from the product overview, the drivers and 86Box's `_375` paths, and is marked as inferred. That covers the perspective U/V scaling, the trilinear "SmartFilter", the streams vertical interpolation, and CR86 and related registers.

DB019-B misprints a few things that matter here:
- The 3YCNT offset is B17C, not "AB1CH".
- The triangle FOG_CLR is B4F4, not "B0F4H".
- The filter list on page 15-28 shows code 110 twice; 111 is the reserved one.
- The PLL N field is bits 4–0, not "bits 15-11".
- Appendix B gives the wrong width for BAR0. Bits 31–26 are writable, a 64 MiB window.
- Appendix B swaps the clip fields. Left is in bits 26–16 and right in bits 10–0, as section 19 and XFree86 have it.

### Video BIOS

The core runs the original S3 86C375/86C385 BIOS, versions 1.01.03 and 2.01.16, with Diamond's Stealth 3D 2000 Pro BIOS 1.01 as a board variant. The images come from the [86Box ROM set](https://github.com/86Box/roms/tree/master/video/s3virge). They are copyrighted, so they stay in `bios/`, which this folder's `.gitignore` excludes. The `rom` test reads them through the ROM BAR. On the board the BIOS comes from the configuration flash at C0000 rather than the ROM BAR. The `bios` capture runs the S3 and the Diamond BIOS on 86Box from power-on through their text, VGA and VESA modes, and the replay plays that into the core ([Real-program replay](#real-program-replay)).

| Image | SHA-256 |
|---|---|
| `bios/86c375_1.bin` (S3 1.01.03) | `d5d34807bcaa6de32f1916e416de9291d4f79c7815ec164fd319294ecb7002c9` |
| `bios/86c375_4.bin` (S3 2.01.16) | `df0fba7d82e734e000e51608d39b2e330ad0d21dbd615a6b83e5cfed1037931d` |
| `bios/virgedxdiamond.vbi` (Diamond 1.01, board default) | `01ca23c9bde3d92810c923f125bbc255662291adbcf15df0498c7e6a30ce2a68` |

## Block structure

```
host port (PCI target semantics: config, I/O, memory, expansion ROM)
  └─ BIU: address decode, PCI config space, read bypass, ordering, interrupt status
       ├─ command FIFO 8×64 ── VGA/extended registers, linear-address writes
       └─ S3d FIFO 4096×48 ─── S3d registers, image transfer data
            └─ command DMA (MM8590–MM859C) ── the same from a ring in system memory
  MIU / memory port controller (MM8200–MM8224)
       clients: CPU, S3d engine, command DMA (and later secondary stream)
       backend: 128-bit line port to DDR3 (board) or memory model (standalone)
  VGA: registers, DAC and CRTC timing (copied from rtl/video), graphics controller on the CPU path
  display: registers → the board's display core (rtl/video/display), which reads memory through a port of its own
  S3d engine: register file with autoexecute, 2D unit, 3D unit, status and interrupts (MM8504)
  register-only blocks: clock synthesizer, DPMS, memory timing, video DMA, LPB/DDC
```

There is one core clock: 100 MHz, the board's Wishbone clock, standing in for MCLK. Frequencies and analog outputs are out of scope. The PLL registers only feed a nominal dot rate for the CRTC status bits and the retrace interrupt. The display side is a frame scanout of the programmed mode, not a pixel-exact analog raster.

Video memory is 4 MiB, the DX maximum. VGA planes sit in bytes 0–3 of each 32-bit word, as on S3 chips, so planar and packed modes share one linear memory. The MIU keeps the chip's 64-bit internal data path (the S3d engine works on quadwords) and groups accesses into 16-byte DDR3 lines.

### VGA reuse

The board's VGA core (`vga_registers.sv`, `vga_memory.sv`) already runs a lot of real software. The ViRGE uses copies of it in this folder (`virge_vga_regs.sv`, `virge_vga_mem.sv`), so the originals stay as they are. Both share the display core in `rtl/video/display`. The ViRGE adds what the S3 chip has on top:
- **Extended registers.** The existing register file indexes CR00–CR1F and SR0–SR7 only. The S3 registers (SR08–SR1C, CR2D–CR6F, CR81–CR91) live in a separate file in this folder. It applies the unlock keys (SR08 = 06h, CR38 = 48h, CR39 = A0h/A5h) and the strap registers CR36, CR37 and CR68.
- **Overflow bits.** Several extended registers widen standard CRTC fields: display start (CR31, CR69), logical width (CR43, CR51), the horizontal and vertical overflows (CR5D, CR5E), and enhanced mode (CR3A, CR66). These feed the existing display configuration.
- **Memory.** The VGA aperture reaches the ViRGE's 4 MiB video memory through the S3 banking (CR31, CR35, CR51, CR6A) instead of the board's separate VGA and VESA areas. The board's custom VESA registers at 540h are replaced by the S3 mode registers.
- **One memory path.** Every CPU access to video memory, through the VGA aperture or a linear window, passes through the graphics controller, as in the chip. Enhanced modes set it to the identity (chain 4, write mode 0, bit mask FFh), so it is a plain byte path there. The display reads the same memory through its own port instead of a dedicated VGA RAM.

### Host interface and FIFOs

- **PCI configuration space:**
  - vendor 5333h, device 8A01h (DX/GX);
  - revision and subsystem IDs (CR81–CR84) from the chosen board's straps;
  - BAR0 a 64 MiB window, of which the little-endian half is decoded now;
  - expansion ROM BAR;
  - interrupt pin INTA#.
- **MMIO and VGA access:**
  - new MMIO (CR53 bit 3, the PCI default) at BAR0 + 16 MiB, and old MMIO (CR53 bit 4) at A0000h–AFFFFh, or B8000h–BFFFFh (offsets 8000h–FFFFh only) with CR53 bit 5;
  - linear addressing through CR58–CR5A, and 64 KiB banking through CR6A;
  - VGA ports 3B0h–3DFh and their MMIO aliases at +8000h.
- **Ordering:** reads bypass the FIFOs but wait until the relevant FIFO is empty, as the databook describes (15.3). Writes on different paths complete in no guaranteed order, like the chip.
- **Deep S3d FIFO:** the chip's has 16 entries, about half a triangle's registers, so the CPU soon waits for the engine and the engine then waits for the CPU. The core's has 4096 (`S3D_FIFO`) in board builds with the 3D engine (`VIRGE_3D=1`); without it, as in the default build, 16 are enough (`VIRGE_FIFO` in the board's Makefile chooses; 16 gives the chip's depth). The first 16 sit in distributed RAM and the rest in block RAM behind them (`virge_queue.sv`), so a short queue is as quick as before. More work can be waiting when a program flips pages, so programs must wait for engine idle first, as on the chip.
- **Status:** MM8504 reports the free S3d FIFO slots (bits 12–8) and engine idle (bit 13). The field can only show 0–16, and drivers take 16 to mean empty. The deep FIFO reports 16 only when it is empty, 15 while it holds something and has at least 15 free, and the real number below that.
- **Interrupts:**
  - The vertical retrace interrupt follows CR11 and CR32.
  - The S3d engine raises interrupts for engine done, 3D done, FIFO empty and FIFO overflow. They are enabled and cleared through MM8504.
  - All sources combine onto INTA#.

### Command DMA

The CPU can write its S3d commands into a ring in system memory instead of the S3d FIFO, and carry on while the core reads them (databook 15.6.2 and 23.2, `virge_cmd_dma.sv`). The core reads the ring straight from DDR3, so the only write to the card is the write pointer.

- **Set-up:** set PCI command bit 2 (bus master), write the ring's base and size (4 or 64 KiB, aligned) to MM8590, clear both pointers (MM8594, MM8598), then set MM859C bit 0.
- **Blocks:** a header, then its data. Header bits 15–0 count the doublewords that follow, bits 29–16 are bits 15–2 of the first register's MMIO offset, and bit 31 marks image data. Consecutive doublewords go to consecutive registers.
- **Starting:** write the new write pointer to MM8594 with bit 16 (WPU) set. The bit reads 1 until the core has taken the update. While the DMA is off, pointer writes need no WPU. Keep at least one doubleword free: equal pointers mean an empty ring.
- **Finishing:** the read pointer (MM8598) reaches the write pointer, and MM8504 bit 5 is set (interrupt enable bit 12). Engine idle (MM8504 bit 13) waits for the DMA too. The free-slot field still counts the S3d FIFO alone.
- **Partial blocks:** a block may continue past a write pointer update. Writing the base or the read pointer drops a partial block.
- **Mixing:** the CPU's own S3d writes go first when both arrive, in no fixed order with the ring's. Wait for idle before changing from one to the other.
- **Rings outside of RAM** are not read, as after a PCI master abort.

**Coherency.** A PC's chipset snoops the CPU's cache on each read of a bus master. Here the board brings memory up to date before the core reads. The core raises `ring_sync` for each write pointer update and waits for `ring_synced`. On the FP-486, [`rtl/bus/ring_guard.sv`](../../bus/ring_guard.sv) answers it:
- the ring is write-through in the 486's L1 from its first sync on;
- lines that the L1 held before are snooped out, once per ring: up to 0.4 ms for 4 KiB and 6 ms for 64 KiB in simulation;
- the RAM cache's write buffer is emptied at every sync, which takes about 20 clocks on average.

**What it brings.** `make dmatest` on the board (2026-12-24, 750 register blocks and 150 pictures without a difference). The ring is a longer queue, not a faster one:

| Triangles of 32 registers | CPU free after, direct | 4 KiB ring | 64 KiB ring |
| --- | --- | --- | --- |
| 2000 of 3×3 (the CPU is the limit) | 7.8 ms | 10.7 ms | 11.2 ms |
| 450 of 120×120 (more than the S3d FIFO holds) | 46.2 ms | 41.8 ms | 3.1 ms |
| 2000 of 120×120 (more than any queue holds) | 269 ms | 265 ms | 200 ms |

The engine takes the same time either way. A store costs the CPU the same to the ring, to other RAM outside the L1 and to the card: 60 ns, two bus clocks, and 97 ns in a copy loop (Am486DX4 at 100 MHz). The ring's times above are longer because of the test's own work for each triangle: checking for room, writing the header and wrapping, about 1.4 µs. The first use of a 64 KiB ring took about 1.5 ms.

86Box differs from the databook in three ways, and the core follows the databook. 86Box clears both pointers on each MM859C write, forgets a block at a write pointer update and ignores the PCI bus master bit.

### Memory port controller

Clients and their priority follow databook 7.5. The built clients are the CPU, the S3d engine and the command DMA, which comes last and gives way after each run of up to 16 lines. The primary stream and the cursor's pattern do not go through the MIU: at 1920×1200 the display needs its share of the DDR3 whatever the card does, so it has its own port on the board's arbiter (`ddr_arbiter.sv`). The other slots (refresh, secondary stream, LPB, video DMA) stay in the order, unused. The high/low threshold and timeout fields (MM8200–MM8224) are registers that drive the arbiter, with values the DDR3 backend can honour.

### Memory access and pipelining

Video memory is the board's shared DDR3, so every access the core makes is costly.

**How the DDR3 port behaves:**
- The unit is a 16-byte line. Nothing smaller exists.
- Runs of consecutive lines are much cheaper per byte than scattered lines. The controller maps addresses as row, bank, column, with 2 KiB per bank row, so lines inside one 2 KiB block are row hits and the next 2 KiB block opens another bank.
- The board arbiter gives the port away after 16 accepted lines (256 bytes) when another master waits.
- Latency is long and variable: tens of clocks idle, a few hundred under load.

The core is built around that. Every unit is a deep pipeline that issues its memory requests well ahead of the stage that uses the data, so the latency is hidden rather than waited for.

**Rules for every client:**
- **Whole lines, in runs.** A client asks the MIU for a run of consecutive lines: a start line and a count. The MIU issues the run back to back with many requests outstanding. Replies come back in order, tagged by client.
- **Runs are clamped to what is known to be needed:** the span end, scanline end or blit width, never more. A run never crosses a 2 KiB row and never exceeds 16 lines. A per-client maximum run length register sits beside the MPC fields for tuning.
- **Writes carry byte enables.** Partial lines are written with the 16-bit select, so the core never reads a line just to merge into it. The only exceptions are where the result depends on the destination: ROPs that use D, alpha blending, Z compare, and MUX buffering.
- **Write combining.** Each writer collects one or two lines before handing them to the MIU. A line that becomes fully covered goes out with all bytes enabled.
- **Decoupled stages.** Address generation runs ahead of data use, joined by FIFOs sized for at least 256 clocks of DDR3 latency. Stages use valid/ready handshakes with skid buffers, so a stall propagates without long combinational paths. Arithmetic is split into DSP-sized registered steps for 100 MHz on the XC7K325T with margin.
- **Counters.** Each client counts lines requested and bytes actually used. Over-fetch is measured in simulation, not guessed.

**Per client:**

| Client | Read strategy | Write strategy |
|---|---|---|
| Display | Not a client: runs of 16 lines on its own port, a row ahead of the picture, urgent when late. | – |
| CPU linear/VGA | One line per miss. When reads are sequential (e.g. `REP MOVSD` from video memory), the next line is read ahead, up to a short run. | Write-combining buffer of whole lines with byte enables; flushed when the CPU leaves the line, on an idle timeout, and before any read on another path. |
| 2D unit | Source and destination are read per span in runs of the span's width. The destination is read only if the ROP uses D. Mono patterns and image transfer data need no memory reads. | Span results go out as whole lines with byte enables. |
| 3D Z and colour | The edge walker knows each span's start and end before its pixels exist. The span's Z lines (unless compare is always or never) and destination lines (only for alpha blending) are looked up in two 16 KiB line caches at span start, and the misses are read as runs, so the data arrives as the pixels do. Lines a span only writes take a cache set without being read. | Z and colour collect into whole lines with byte enables; the finished lines go to memory and into the caches. Z writes are skipped when Z update is off. |
| 3D texture | Texture layout is fixed by software (row-major per mip level), so a cache line is 16 bytes of one texel row. Four caches, by texel row parity and line parity, look up a 2×2 block's lines in one clock. They are non-blocking: up to 127 passes wait for their fills, which go out one line at a time, or two where a row's even and odd caches miss neighbouring lines. Nothing is fetched speculatively. | – |

These numbers are starting points. Run lengths, FIFO depths and cache size are parameters, chosen from the over-fetch and stall counters on real traces before synthesis fixes them.

### S3d engine

The register file holds programmed values and the engine's working copy. That lets autoexecute (command bit 0) launch the same command again with new parameters. It also means register reads while busy give the databook's "undefined" (working) values rather than a model's.

- **2D unit:** see the next section.
- **3D unit:**
  - The edge walker steps the driver-supplied start values and gradients from the bottom scan line upwards, side 02 against sides 01/12. There is no setup engine, as on the chip.
  - Span interpolators carry Z, G/B/A/R, U/V/W and D.
  - A pipelined perspective unit (an exact restoring divider for 2^46 / W, two quotient bits a stage, then U and V times Q in DSPs) supplies the texture coordinates per pixel. It runs in parallel with the span walk, as the DX's "parallel processing perspective engine" does.
  - The texel address unit handles every texture format, the mipmap level from D, wrap and border colour. A pixel filtering between two levels takes two passes.
  - Four texture caches (row parity × line parity) look up a 2×2 block in one clock. They are flushed when the unit drains and when the CPU writes video memory.
  - The pixel pipeline follows databook Figure 15-7: filter (1/2/4/8 texels per pixel), generate (Blend4, Alpha4), light (reflection, modulate, decal), fog, then alpha blend with the destination.
  - Z is 16-bit, with all eight compare modes, Z update and MUX buffering.
  - Destination formats are 8, 16 and 24 bpp.
  - A write-combining buffer turns colour and Z traffic into line writes.

### 2D unit

Behaviour follows databook section 19.3. The points below are the ones an implementation can easily get wrong. Where 86Box disagrees with the databook, the deviation goes in the testbench list.

**Registers**
- Registers with the same mnemonic are one physical register with several addresses (19.1). SRC_BASE is shared by the three 2D commands, CLIP_L_R/CLIP_T_B and DEST_BASE by all five commands including 3D, and PAT_FG_CLR by BitBLT, line and polygon.
- Bases are quadword aligned, bits 21–3. Strides are 12 bits, multiples of 8 bytes. Coordinates and clip limits are 11 bits (0–2047) and wrap at 2048.
- Power-on values are undefined in the databook. The core resets them to zero, and the tests never read them before writing them.
- Autoexecute fires on the highest register of the command's set: RDEST_XY, LYCNT or PYCNT. Writing CMD_SET with AE clear and command 1111b (NOP) turns autoexecute off without drawing.

**Pixel data**
- Formats are 8 bpp, 16 bpp (1555 and 565 alike, since the engine never interprets colour) and 24 bpp RGB888. There is no 32 bpp destination, so drivers cannot accelerate 32 bpp modes. 24 bpp pixels straddle quadwords and lines.
- Source pixels have the destination's depth, except for mono source. There is no format conversion.
- There is no plane mask. Drivers fold it into the ROP.

**ROP datapath**
- All 256 ternary ROPs, evaluated per bit as the minterm mux of source, pattern and destination (Appendix A). The decoder derives which operands the ROP uses, so source and destination are fetched only when needed.
- Only BitBLT has a source. Rectangle fill, line and polygon use the source-less ROPs, and when the ROP has a pattern term, the hardware forces it to PAT_FG_CLR whatever the mono pattern registers hold. A source term reads PAT_FG_CLR too, as in 86Box. 86Box patterns polygons with the colour or mono pattern; the reference is patched.
- The mono pattern is 8×8 with the leftmost pixel in the most significant bit of each byte, rows 0–3 in MONO_PAT_0 and rows 4–7 in MONO_PAT_1. The colour pattern at A100–A1BC is packed at the destination depth: 16, 32 or 48 dwords, with 24 bpp pixels crossing dwords.
- The pattern is aligned to the screen: pixel (x, y) uses pattern entry (x mod 8, y mod 8). There is no pattern origin register.

**BitBLT direction and overlap**
- XP and YP choose the scan direction, and software sets them for overlapping copies.
- A right-to-left span is still fetched as an ascending run of lines and consumed backwards from the line buffer. A bottom-to-top blit walks lines in descending order.
- Source reads for a span complete before the span's destination writes, so overlapping copies in the correct direction never read pixels the same blit has already written.

**Clipping and draw enable**
- With HC set, pixels outside CLIP_L_R/CLIP_T_B (inclusive limits) are not written. Source data, including image transfer data, is still consumed for them.
- With DE clear, the command runs completely and leaves every working register as if it had drawn, but writes nothing.

**Transparency (TP)**
- TP only acts on image transfers (IDS = 1).
- Mono: only pixels whose source bit is 1 are written.
- Colour: a pixel is skipped when it equals SRC_FG_CLR. This works only at 8 and 16 bpp, never at 24 bpp. At 8 bpp, software must put the key in both bytes 0 and 1 of SRC_FG_CLR, which suggests the comparator works on 16-bit lanes. The core compares each byte lane against the matching byte.
- 86Box also applies the colour key to screen-to-screen blits and at 24 bpp, and compares the whole rest of the image dword, so a key only matched a dword's last pixel. The reference is patched for all three.
- XFree86 marks mono transparency as unreliable on every ViRGE (`MONO_TRANS_BUG`, "which aren't broken?") and never uses it. No description of the failure exists, so the core implements the documented behaviour.

**Image transfer**
- Data arrives as dwords through the S3d FIFO, from writes anywhere in 100_0000–100_7FFF or the alternate port at 100_D000–100_EFFF. A full FIFO stalls the host write; on PCI that would be a retry.
- "All image transfers are doublewords" (ITA, 19.3): the core takes all four bytes of every write, whatever its byte enables. 86Box takes byte and word writes as 8 or 16 bits, which the tests do not use.
- FDO (command bits 13–12) skips 0–3 leading bytes of the command's first dword. 86Box ignores FDO; the reference is patched.
- ITA (bits 11–10) sets the line-end rule: dword-aligned lines discard the rest of the dword; word-aligned lines start the next line in a remaining upper word; byte-aligned lines continue in the next byte. The next line starts with what is left even when that is less than a pixel, and a colour pixel may straddle two dwords. 86Box drops bits a colour pixel left over at a line end and mishandles a remainder smaller than a pixel; the reference is patched.
- Colour data is little-endian. Mono data is consumed in address order, MSB first within each byte.
- The data is consumed in order across lines and clipping, so the transfer count always matches what software sends.

**Lines and polygons**
- A 2D line is drawn bottom to top as one horizontal run per scan line. The run is stepped by an S11.20 X accumulator with LdX, clamped to LXEND0 on the first line and LXEND1 on the last, and its direction comes from LYCNT bit 31.
- A polygon is a sequence of trapezoids drawn bottom to top. Each scan line is filled from the left edge's X to the right edge's X. PYCNT bits 28 and 29 reload the right and left edge starts, so software can chain trapezoids.
- Because both are span-based, they use the same span write path and line combining as BitBLT. The run endpoints follow 86Box's per-scan-line loop, which the databook formulas (19-17 to 19-23) describe, and are compared with it directly.
- A line's X is 12 bits signed (LXSTART's integer part), so a scan line can be up to 4096 pixels; it goes out as two spans. Pixels at negative X are drawn (and clipped by HC), at the row's base address minus the offset. A polygon's edges use X bits 30–20 (0–2047), and PYSTART wraps at 2048.
- PYSTART is written back when a polygon ends, one above its last scan line, so a chained trapezoid starts where the last one stopped. The polygon's edge accumulators persist between commands until PYCNT bits 29/28 reload them.

**Engine control**
- The engine is reset through CR66 bit 1 (or the MM8504 reset bits). XFree86 saves the FIFO control, MIU control and both timeout registers (MM8200, MM8204, MM8208, MM820C) before a reset and restores them afterwards, so the reset clears them too. The core reproduces that.
- MM8504 must read as engine idle with an empty FIFO (bits 13–8 = 110000b) once the last command's writes have reached memory, not merely when the engine's last pixel leaves the pipeline. Drivers read video memory directly after polling this.
- XFree86 applies a `BLT_BUG` workaround to the ViRGE and VX but not to the DX/GX. The DX needs no equivalent.
- Autoexecute stays armed: with AE left set in CMD_SET, writing a command's last register launches that command again. A driver ends autoexecute with a CMD_SET write with AE clear (a NOP draws nothing). A command that waits for image data holds the S3d FIFO, so register writes behind it wait too, as on the chip.

**Implementation (`virge_s2d.sv`)**

The unit works in spans: one row of a BitBLT or rectangle (split where X wraps at 2048), or one scan line of a line or polygon. Three units run concurrently, joined by small queues:

- **Walker.** Steps the command's coordinates, one span per clock (BitBLT rows, line and polygon scan lines alike), into a registered 4-entry span queue. Row addresses come from one multiply per command (Y × stride, a DSP), then ± stride per row. It keeps the line's X accumulator, one scan line ahead, and the polygon edges.
- **Fetch.** Reads a span's source (screen BitBLT whose ROP uses S) and destination (ROP uses D) lines into ring buffers, as runs of up to 16 lines that never cross a 2 KiB DDR3 row. Source and destination rings hold 1024 lines each, split into even and odd banks so a 24 bpp pixel crossing a line reads both halves at once (8 RAMB36 in all). Spans take ring lines in order and give them back once their last pixel has read them, so up to 32 spans wait on memory at once: short rows and steep lines hide the DDR3 latency instead of waiting it out one by one. Spans that read nothing pass straight through. A span's reads wait while they overlap the destination lines of any span taken and not yet written to memory; that range only grows until the unit has written everything, which the scan direction a driver picks never runs into.
- **Pixel unit.** One pixel per clock in drawing order, from span to span without a gap (the next span's buffer offsets, pattern row and clip row are set up while the one before is drawn), over four stages: buffer read, image data and pattern; operand select (source from the screen, image data or mono expansion; destination); ROP, clip, transparency and line masks; then two line accumulators (one per line parity, by memory address) that hand whole lines with byte enables to a 16-entry write queue. A line leaves once a pixel arrives that does not touch it, or once the unit runs dry, so a line two spans share goes out once. The destination is never read just to merge into it.
- **Wide path.** Every command but lines and image transfers goes a destination line (16 bytes) a clock instead of a pixel, through the same four stages:
  - A takes the line's pattern bytes, and the bytes the span and the clip rectangle cover (byte ranges kept relative to the line, stepped by 16).
  - B shifts the 16 source bytes out of the line pair in the source ring.
  - C applies the ROP to all 128 bits.
  - D hands the line, with its byte enables, straight to the write queue.

  A span's whole source and destination are in the rings before it draws, so its lines can go in address order whatever the X direction. The pattern is screen aligned: the row's bytes for 8 pixels (colour, mono expanded to the two colours, or the foreground for rectangles and polygons) are turned once per span so that byte 0 falls under the first line's byte 0. At 24 bpp they turn on by 16 bytes a line; at 8 and 16 bpp a row repeats within a line. Lines need their per-pixel end masks, and image transfers run at the rate the host supplies data, so both stay a pixel a clock.

Busy runs from the launch pulse until every span is drawn and every write acknowledged by the MIU, so MM8504 reads idle only once video memory holds the result. An engine reset drops the reads still due and waits for them before the unit reads idle. Wide commands are bound by memory, not by the unit: the MIU takes one 16-byte line a clock, reads and writes together. A fill writes one line per 16 bytes, a copy reads and writes one each, and a copy whose ROP reads the destination reads two. Lines and image transfers stay one pixel per clock, so the 100 MHz core clock bounds them at 100 Mpixels/s. The `perf` test measures from launch until every write is acknowledged, in pixels per clock (8, 16 and 24 bpp):

| Command | typical DDR3 | fast DDR3 | Before the wide path (typical, all bpp) |
|---|---|---|---|
| Fill 640×480 | 11.6, 5.8, 3.8 | 16.0, 8.0, 5.3 | 1.0 |
| Polygon (a triangle) | 9.4, 5.3, 3.8 | 13.7, 7.5, 5.2 | 1.0 |
| Copy 640×480, ROP CC | 5.9, 2.8, 1.9 | 8.0, 4.0, 2.7 | 0.95–1.0 |
| Copy 640×480, ROP 66 (reads the destination) | 3.9, 1.9, 1.3 | 5.3, 2.7, 1.8 | 0.95–1.0 |
| Copy 16×480 (480 short rows) | 4.2, 2.7, 1.8 | 7.5, 4.0, 2.6 | 1.0 |
| 64 copies of 16×16, one command each | 1.4, 1.2, 1.1 | 3.8, 3.1, 2.1 | 0.67 |
| Line: vertical, 45°, shallow | 0.56–0.89 | 0.85–0.96 | same |
| Vertical line, ROP reading the destination | 0.23–0.26 | 0.43–0.46 | same |
| Colour image 256×64 from the host | 0.80, 0.67, 0.44 | same | same |

With fast memory every wide command reaches exactly one line a clock. With the typical model's stalls and competing traffic it gets about 73% of that. (Lines vary by ±10% between runs of the typical model: the stalls are random and shift with the traffic before them.)

Steep lines write one line per pixel, so the memory model's stalls show; a line whose ROP reads the destination makes two requests per pixel against one request per clock. Short commands pay about 115 clocks each in the test, register writes included: the unit drains completely, writes acknowledged, before the next command launches, because it reads the registers live. Image transfers run at the rate the host supplies data. The per-command cost now dominates small copies: 64 copies of 16×16 spend most of their time between commands.

### Display

- The CRTC counts the programmed horizontal and vertical totals at the programmed dot clock (25.175 or 28.322 MHz, or the SR12/SR13 PLL). The status bits (3DAh display enable and retrace), the vertical retrace interrupt and the start address latch come from these counters. With a 15 or 16 bpp picture (by CR67 bits 7–4, or by MM8180 in a streams mode) characters pass at twice that rate: S3's BIOS and drivers set those modes up with twice the horizontal counts and the same dot clock. (The databook does not say so; 86Box does the same.)
- **The vertical retrace is HDMI's.** A program that flips frame buffers waits for the retrace and then draws into the old one at once, so HDMI must be done with it by then. When HDMI's vertical blanking starts, the CRTC goes to its retrace line. A mode faster than HDMI waits on the line before it, and a slower one skips the rest of its lines. With the `emulate_refresh` input (the board's port 528h bit 0), a mode that takes less than 1/66 s from one retrace to the next keeps its own rate, such as VGA's 70 Hz.
- The picture is scaled to the HDMI output's mode, which can be anything up to 1920×1200 at 60 Hz (`rtl/video/video_output.sv`). Pictures at least 1280 wide have square pixels, all others fill a 4:3 view. The scaling is nearest neighbour, sharp bilinear or hq4x, with an optional CRT look.
- Formats: text (8- or 9-dot, blink, line graphics, cursor), 16-colour planar, CGA 2 and 4 colour, VGA 256-colour, and the enhanced modes (CR3A bit 4, with or without GR5 bit 6) at 8, 15, 16, 24 and 32 bpp by CR67 bits 7–4. With CR67 bits 3–2 = 11b the primary stream shows instead: format MM8180, frame buffer MM81C0 or MM81C4 (MM81CC bit 0), stride MM81C8, width and height MM81F4. The address takes effect at the vertical retrace that MM8504 reports, like the VGA start address. (The databook says this of the VGA's address and of other streams registers, not of this one; 86Box does the same.)
- Rows follow the CRTC: start address (CR0C/CR0D, CR31/CR51 or CR69), offset (CR13, CR51 bits 5–4 or CR43 bit 2), maximum scan line, double scan, line compare with the split screen starting unpanned, byte and pixel panning, and CR32 bit 6 wrapping rows inside 256 KiB.
- Each source row is fetched whole, once, into one of two row buffers, while the previous row is shown. Runs never cross a 2 KiB DDR3 row. The databook's 24×65 stream FIFO becomes these row buffers, since the HDMI line rate differs from the CRTC's.
- Text glyphs come from a 64 KiB mirror of plane 2, written from every line write the MIU issues, so the pixel pipeline never waits on DDR3 for a glyph.
- The hardware cursor (databook 15.5) is read once a frame. At the start of vertical blanking the display takes the cursor settings for the next frame and reads its pattern into the end of the row buffers. The cursor never waits on DDR3 while the picture runs.

## Documented, not built now

These blocks keep their registers decoded so software sees sensible values. A later phase can add each one without changing the rest.

- **Video DMA, MM8580–MM8588.**
  - It moves a system-memory buffer to or from video memory.
  - On the board, the CPU writes the shared DDR3 directly, so the enable bits read back as written and nothing moves.
- **Secondary stream, MM8180–MM81FF.**
  - YUV 4:2:2 and KRGB16/KRGB32/RGB formats.
  - Horizontal DDA scaling, plus vertical interpolation on the DX.
  - Colour and chroma keys, and blend modes between the streams.
  - Window position and size, and double buffering.
  - DirectDraw overlays and video players use it.
- **DDC/I²C, MMFF20.** Open-drain clock and data bits for the monitor's EDID. The board's HDMI EDID could be routed here.
- **Local peripheral bus, MMFF00–MMFF5C.** The Scenic Highway port for video capture and MPEG decoder chips, with its LPB FIFO (8×32). The board has none.
- **Big-endian apertures.** The upper 32 MiB of BAR0 mirrors the map with byte swapping selected by CR53 bits 2–1 (linear aperture), CR54 (registers) and CR61 bits 6–5 (image writes).

## Verification

Each block gets its own Verilator testbench, and the whole core runs against reference models compiled into the C++ testbench, as `make sb-test` does with DOSBox.

1. **Unit models.** Bit-exact C++ models written from the databook for the ROP unit, filter and blend arithmetic, edge walker and perspective unit. Random and directed vectors.
2. **86Box reference.** `vid_s3_virge.c` at a pinned master commit, checked by SHA-256 and patched by a script to run synchronously: the FIFO thread and render threads become direct calls, and VRAM gets a guard band. The RTL and the reference take the same host accesses.
   - Every register read must match.
   - VRAM and the Z buffer must match after each S3d command completes.
   - Display frames must match the reference's scanout of the same VRAM.
3. **Deviation list.** At the top of the testbench, like `rtl/io/sim/sb_tb.cpp`. Expected entries:
   - 86Box divides by 255 in blends and fog, and computes perspective with an exact 64-bit divide.
   - Its bilinear filter is a user option and ignores the filter field, with no M2TPP, M8TPP or V2TPP.
   - Texel formats 3–7 fall back to ARGB1555, and there is no 8 bpp destination.
   - Z compare 000 and Z scaling differ.
   - 2D: 86Box applies the colour key to screen-to-screen blits and at 24 bpp, ignores FDO and DE, drops image bits at line ends, and patterns polygon fills instead of forcing PAT_FG_CLR.
   - Each disputed point is compared against the databook text, DOSBox-X, or a masked tolerance stated in the test.
4. **Trace replay.** An 86Box patch logs I/O and MMIO from DOS S3D programs, the S3 BIOS and Windows drivers. The testbench replays the trace into the RTL and the reference.
5. **Memory stress.** Every run uses a DDR3 model with random stalls, latency from idle up to 400 clocks, and competing traffic in the board arbiter's 16-line turns. Results must not change with latency. The tests report lines requested against bytes used for each client, and stall cycles for each pipeline stage.
6. **Mutation tests**, as for the DMA, MPU and SB suites.
7. **Synthesis.** Vivado 2026.2 out-of-context runs for the XC7K325T at 100 MHz, with utilisation and timing reports for each block as it lands.

## Phases

1. Skeleton: package, host port, PCI configuration, extended register files, FIFOs, MIU with a DDR3 model, interrupt status, reference harness build and register read-back comparison.
2. VGA hookup: existing VGA core with the S3 extended registers and banking, primary stream and RAMDAC modes. Compare text, planar and packed frames. (Running the S3 BIOS POST and mode sets needs an x86 core in the testbench and moves to board integration.)
3. S3d 2D unit.
4. S3d 3D unit: lines, Gouraud triangles, texture formats and filters, Z, MUX buffering, fog, alpha.
5. Board integration: PCI configuration emulation for the 486, DDR3 window, HDMI output path, VGA BIOS, interrupt routing. Built: `rtl/video/video_virge.sv` adapts the board's I/O, memory and forwarded configuration cycles to the host port, the chipset forwards 00:02.0's configuration space, SeaBIOS places BAR0 at E0000000 and routes INTA to IRQ 10, and the video memory is DDR3 F800000–FBFFFFF.

## Status

### Files

| File | Contents |
|---|---|
| `virge_pkg.sv` | Shared types: line addresses, host spaces, MIU clients and requests, FIFO entries, the configuration bundle, the S3d register file layout |
| `virge.sv` | Top level: host port, address decode (Table 15-1), command FIFO (8 entries) and S3d FIFO (`S3D_FIFO` entries), the host read paths, the expansion ROM port |
| `virge_regs.sv` | SR08–SR1F, CR19–CR9F with the unlock keys, the cursor's position latch and colour stacks, PCI configuration, streams, MPC (MM8200–MM8224) and LPB registers |
| `virge_status.sv` | MM8504 status and interrupt enables, MM850C, the video DMA registers, INTA# |
| `virge_cmd_dma.sv` | Command DMA: registers MM8590–MM859C, the sync with the system, ring reads, block headers |
| `virge_s3d_regs.sv` | The S3d register file (A000–B57C) and colour pattern RAM, autoexecute launch, the hand-off to the engine |
| `virge_s3d.sv` | The 3D unit: edge and line walker, span fetch through the Z and destination caches, front end (pixel stepping, Z test, MUX buffering), back end (alpha blending, destination formats), command slots |
| `virge_s3d_tex.sv` | The texture unit: perspective divider and multipliers, mip level and border, texel addresses, four texture caches with their fill runs, tap extraction, texel decode, filters, Blend4 generation, lighting, source alpha and fog |
| `virge_s3d_tags.sv` | Tags of one 3D line cache: in-order lookups, sets held by the spans or passes still in flight, fill runs |
| `virge_s3d_comb.sv` | One 3D line combiner (Z or colour): two lines being collected, a queue of finished lines for the MIU and the cache |
| `virge_s2d.sv` | The 2D unit: span walker, span fetch with read-after-write check, line buffers, image data unpacker, pixel pipeline (ROP, clip, transparency, line masks), line write combining |
| `virge_fifo.sv` | First-word-fall-through FIFO |
| `virge_queue.sv` | The deep S3d FIFO: block RAM behind a short `virge_fifo.sv` |
| `virge_cpu_port.sv` | The CPU's linear path: write-combining line, a one-line read buffer kept coherent with the CPU's writes and invalidated by other clients' writes |
| `virge_miu.sv` | Memory interface unit: priority grant with per-client timeouts (MM8208, MM820C), line runs, up to 64 lines outstanding, in-order tagged replies |
| `virge_vga_regs.sv` | VGA ports (attribute, sequencer, graphics, CRTC, DAC, status), the S3 locks, CRTC timing at the programmed dot clock, the retrace interrupt and start address latch (from `rtl/video/vga_registers.sv`) |
| `virge_vga_mem.sv` | The graphics controller on every CPU access to video memory: chain 4, odd/even, write modes 0–3, rotate, ALU, set/reset, bit mask, read modes, latches, the CPU bank (from `rtl/video/vga_memory.sv`) |
| `virge_display.sv` | Turns the registers into the settings of the display core: formats, row stepping, panning, primary stream, cursor |
| `virge_cdc.sv` | Two-flop synchroniser and four-phase handshake between the core and pixel clocks |
| `sim/virge_tb.cpp` | Verilator testbench, the DDR3 model and the databook models; its header lists every deviation from 86Box |
| `sim/virge_s3d_model.c`, `sim/virge_s3d_model.h` | The databook model of the 3D unit, the specification the RTL is tested against; its header lists every deviation from 86Box |
| `sim/virge_s3d_xcheck.c` | Cross-check of the 3D model against 86Box's renderer on what both should draw alike (`make s3d-xcheck`) |
| `sim/virge_ref_env.c`, `sim/virge_ref.h` | The stub environment 86Box's ViRGE runs in |
| `sim/virge_reference_patch.py`, `sim/reference.sha256` | Patches and checksums for the pinned 86Box sources |
| `sim/virge_queue_tb.cpp` | The deep FIFO on its own against a plain queue (`make test-queue`) |
| `dos/dmatest.c` | DOS program that compares the command DMA with direct register writes on the board and times both (`make dmatest`) |
| `sim/virge_mutate.py` | Mutation tests |
| `sim/virge_capture.py`, `sim/virge_capture_patch.py`, `sim/virge_capture.c`, `sim/virge_capture_mbr.asm` | Real-program capture on a patched 86Box: machine and disks, the patch, the bus capture with its snapshot, the game disk's boot sector |
| `sim/virge_replay_pictures.py` | Side-by-side pictures from a replay |
| `synth/virge_ooc.tcl` | Vivado out-of-context run for the XC7K325T at 100 MHz and 74.25 MHz |

### Behaviour decided in phase 1

Where the emulators and the databook part ways, the core follows the databook. The testbench header has the full list. The main points:
- **BIU ordering (Figure 15-1).**
  - The command FIFO carries VGA and extended register writes, streams/MPC/LPB writes and linear memory writes.
  - The S3d FIFO carries S3d register writes and image data.
  - MM8504, MM850C, the DMA registers and PCI configuration bypass both.
  - Reads of anything on the command path wait for that FIFO to drain. S3d register reads answer at once (undefined while the engine is busy, 15.3).
- **SR09 bit 7.** Here the core follows S3's software instead. The databook has the bit take SR08 and up and CR19 and up off the ports, but the Windows 95 driver sets it for the desktop and still programs them through ports, and so does the video BIOS's mode set when a DOS box goes full screen. The bit is stored and has no effect, as in 86Box.
- **Address decode.**
  - New MMIO sits at BAR0 + 16 MiB (CR59 bits 7–2).
  - For linear windows of 1 MiB and up, video memory sees host address bits 21–0; the window size only sets the comparator.
  - A 64 KiB window takes the CR6A bank when CR31 bit 0 is set.
  - The expansion ROM BAR decodes 64 KiB, the 32 KiB image twice. It is off at reset and needs PCI memory decode.
- **Registers keep their documented bits only.** This covers the S3d registers (including the 11-bit line endpoints), the streams registers, which read FFFFFFFFh where no register exists, and the MPC registers.
- **Engine reset.** MM8504 bits 15–14 = 10b, or CR66 bit 1, clears the S3d FIFO and restores MM8200–MM820C to their power-on values.
- **MM8504 bit 3** tracks the command FIFO running empty, and the free-slot fields come from the real FIFOs.

### Behaviour decided in phase 2

- **Video memory layout.** Plane p of plane group g is byte 4g + p. Chain 4 is compact (CPU byte A is group A/4, plane A mod 4), as in 86Box. Odd/even is compact too (group A/2 in word mode), where 86Box uses IBM's sparse layout. Pictures are the same either way; only the raw memory differs.
- **CPU bank.** CR6A bits 5–0 when non-zero, otherwise CR51 bits 3–2 with CR35 bits 3–0, enabled by CR31 bit 0, in 64 KiB steps. It moves the A0000h windows (and a 64 KiB linear window) but not the 32 KiB windows at B0000h and B8000h. CR31, CR35, CR51, CR69 and CR6A are separate registers. 86Box aliases them to two variables, so the reference is patched.
- **Display start bits 19–16.** CR69 bits 3–0 when non-zero, otherwise CR51 bits 1–0 with CR31 bits 5–4. The whole start address takes effect at vertical retrace.
- **VGA aperture.** Decoded only with misc bit 1 and 3C3h bit 0 set. GR6 bits 3–2 pick the window, or CR31 bit 3 fixes it at 64 KiB at A0000h. Priority: new MMIO, linear window, old MMIO, VGA, ROM.
- **Colour modes.** CR67 bits 7–4: 2h/3h 15 bpp, 4h/5h 16 bpp, 7h 24 bpp, Dh 32 bpp (as 86Box has it for the DX), anything else 8 bpp. At 15 and 16 bpp a character is 4 pixels; CR43 bit 7 doubles the horizontal counter. The CRTC offset counts 8-byte units in every mode; 86Box's 3/4 scaling at 24 bpp is patched out.
- **Panning.** Byte panning (CR08 bits 6–5) adds to the start address, so the split screen below line compare starts unpanned. Pixel panning resets there when AR10 bit 5 is set.
- **Locks (databook 16, 18-4, 18-6).** CR11 bit 7 protects CR00–CR07 except CR07 bit 4, and bits 1 and 6 too with CR33 bit 1. CR35 bit 4 locks the vertical timing and bit 5 the horizontal timing. CR33 bit 4 locks the DAC ports and bit 6 the palette and overscan registers. 86Box has only the CR11 protection, so the reference is patched.
- **Enhanced mapping.** CR31 bit 3 fixes the VGA window at 64 KiB at A0000h whatever GR6 says. 86Box applies this only on some register writes, and decodes by GR6 inside the window; the reference is patched for the first, and the test avoids the second.
- **Monitor sense.** Input status 0 bit 4 is set while DAC entry 0's three components sum to less than 4Eh, as 86Box's ViRGE has it.
- **Text cursor.** Drawn in the foreground colour on its scan lines (IBM VGA) and blinking every 16 frames; blinking characters every 32. 86Box swaps foreground and background instead, so the testbench models the cursor itself.
- **DAC.** 6-bit components expand as c·255/63 (5-bit ones as c·255/31), rounded down. The mask starts at FFh. 3C1h reads FFh above index 14h.
- **Display memory traffic.** A source row is fetched once per row change, sized to what the scan line shows.

### Behaviour decided in phase 3

The 2D unit follows databook 19.3; [2D unit](#2d-unit) has the details. The reference is patched where 86Box takes shortcuts:
- **Transparency.** Only for image transfers, colour only at 8 and 16 bpp, comparing the pixel (86Box: every source, 24 bpp too, the whole remaining dword).
- **FDO** skips leading bytes of the first image dword; **DE** clear draws nothing (86Box: both ignored).
- **ITA.** The next line starts with what is left after the alignment, even less than a pixel (86Box drops or garbles it).
- **Polygon** fills use PAT_FG_CLR (86Box: the pattern).
- **Image data is doublewords**: byte enables are ignored.

86Box behaviour the tests stay clear of, because the chip's is unknown or 86Box has no defined result:
- BitBLTs whose source overlaps the destination in the wrong scan direction, or whose rows are wider than the stride so a row runs into its own source (86Box reads pixel by pixel what it has just written; the core reads each span before writing it).
- Line X beyond 12 bits signed, and polygon edges outside X 1–2046 (86Box's span loop never ends at 0 or 2047 in the wrong direction).
- Rows that run past the end of video memory (86Box does not wrap a 24 bpp pixel there).
- Byte and word image writes, and the alternate image port at D000–EFFF, which 86Box does not decode.

### Behaviour decided in phase 4

**The model.** `sim/virge_s3d_model.c` is the 3D specification, written from the databook in the shape of the hardware: a walker producing one run of pixels per scan line, then each pixel through Z, texture, generation, lighting, fog and blending (figure 15-7). Structure and arithmetic follow 86Box's `tri()`, which has run a lot of real software, except where the databook says otherwise or 86Box leaves something out. The full list is at the top of the model. The points the built part depends on:
- Z is S16.15 in the start and both deltas, and the 16-bit Z is the integer part, 0 when negative (86Box doubles the start only).
- ZB COMP 000b with normal Z buffering disables Z buffering: no Z read or write, every pixel drawn (86Box draws nothing).
- MUX buffering (15.4.7) is built: the Z word is the destination's 16-bit word, bit 15 marking a Z value. 86Box treats it as no Z buffering.
- 8 bpp destinations take the blue channel (86Box draws nothing). A reserved destination format or command draws nothing.
- 3D lines walk like 2D lines, with colour, alpha and Z stepped once per pixel walked, the way Mesa's s3v driver computes the deltas.
- The sub-pixel prestep and clipping offset are exact products in 64 bits, kept to 32 (86Box wraps at 32 bits first). Colour starts are S8.7, sign extended.
- `make s3d-xcheck` draws random set-up triangles in the model and in 86Box's renderer, on everything both should draw alike, and they must match.

**Pipelining.** The 3D unit runs like the 2D unit: a walker producing spans, a fetch stage, a front end (stepping, Z) and a back end (colour, blending), one pixel per clock without a gap between spans. What the later stages need of a command is captured at launch into one of four slots, so the next commands are set up and walked while earlier ones still draw. Small triangles are bound by the walker's set-up and by memory latency rather than by pixels, so this overlap is what makes meshes fast.

**Z and destination caches.** Meshes and overlapping triangles touch the same lines again and again: the edge shared by two triangles, the next scan line of the same triangle, a blend over what was just drawn. Each kind gets a line cache:
- 1024 sets of one 16-byte line (16 KiB of block RAM each), direct mapped. The set is `line[9:0] + line[17:10] * 108`. The even multiplier keeps the destination's even/odd line banks apart, 769 consecutive lines never collide, and power-of-two strides (a vertical line through a 2048-byte Z buffer) spread over the sets instead of hitting one.
- Lookups run in span order, one line per clock in each cache. A set is held by the last span that used it until that span has drawn (sequence numbers, retired as the front and back ends finish a span), so a miss never evicts a line a pixel still needs. A span that only writes a line takes the set without reading it, and a later blend reads it after the writes land.
- Misses are read in runs of up to 16 lines that never cross a 2 KiB DDR3 row, the older of the two caches' runs first. A span starts drawing once all its fills are in.
- Finished Z and colour lines go to memory and into the cache together. Pixel reads take the newest bytes: the cache line, the line written in the previous clock, the line being written, and the combiner's lines in progress. A pixel whose Z word or destination bytes the pixel before it is still writing waits a few clocks.
- A miss waits while a write to its set is still queued for memory, so a fill never brings in a line older than what the cache had. Z reads that the colour path has written (MUX buffering puts Z in the destination) and blend reads that the Z path has written are checked across the caches; a span waits for such a write, and a line read in one cache flushes the other's copy.
- Both caches clear when the unit drains, so a 2D command (which runs only while the 3D unit is idle) never leaves a stale line behind, and whenever the CPU writes memory. The caches hold nothing the CPU could miss: every line they have is also on its way to memory.

**Texturing.** `virge_s3d_tex.sv` sits between the front end's Z test and the back end, and every pixel passes through it in order. Only the drawn pixels of textured commands (1, 2, 5, 6) read texels. While the unit is empty, the others skip it, so untextured triangles keep their speed. The points the model fixes and the unit follows:
- Perspective takes Q = floor(2^46 / W), 0 for W ≤ 0 and 2^31 − 1 for W ≤ 2^15, then U × Q >> (8 + s), plus the texture base. The unit divides exactly in a 16-stage restoring divider rather than with a reciprocal table, so it matches the model bit for bit.
- The level is s − D[30:27] (0 when negative), D[26:19] weighing the next smaller level. Trilinear and M8TPP filter between the two levels in two passes. V2TPP takes the texel and the one below it, 4TPP four, 1TPP one.
- Without wrap, a sample outside [0, 1) takes the border colour, decoded in the texel format and not filtered.
- Bilinear filtering is two horizontal lerps and a vertical one, each exact in integers, so it equals the model's weighted sum.
- Blend4 generates its colour after filtering. Lighting adds with saturation, modulates, or leaves decal; ABC 11b takes the source alpha. Fog divides by 255 exactly.

**Texture caches.** A bilinear pixel needs a 2×2 block: two rows, each one or two 16-byte lines. Rows alternate between two banks by texel row parity, and each bank splits again by line parity, so the four caches look up a block's lines in the same clock. Each cache:
- has 512 sets of one line (8 KiB of block RAM), using the same set function as the Z and destination caches;
- uses `virge_s3d_tags` for in-order lookups, a set staying held until the pass that looked it up has read it;
- counts fills per cache and waits for each group's fills before reading, as the Z and destination caches do.

A row whose two lines have the same parity (only where a row wraps) takes two lookups in one cache, read one clock after the other. Misses go to memory one line at a time, taking turns with the Z and destination runs. Where a row's even and odd caches both miss neighbouring lines, the two go out as one run. Every setting a pass needs is kept per command slot, so textured commands overlap like the rest of the unit.

The caches are flushed when the unit drains (so a 2D command, which runs only then, never leaves a stale line) and when the CPU writes video memory. A command that samples what the commands before it are still drawing reads memory as it stands when its fill goes out. Software that textures with what it drew waits for the engine to go idle first, and the flush at the drain covers that.

Ideas from [zSST](https://github.com/nand2mario/zSST), an FPGA Voodoo:
- a register at the span FIFO's head, so the hazard checks never start from FIFO RAM;
- counting fills per cache instead of tagging each request;
- for the texture unit, keeping each command's settings per slot and merging adjacent misses into one run.

zSST's texture cache copies its data four times and takes 1/W from a table. Neither carries over here: this unit splits the cache by parity instead and divides exactly.

### Behaviour decided for the hardware cursor

- **Position.** CR46–CR49 take effect together with the write to CR48 (databook 18-14), so a driver moving the pointer never shows half a move. 86Box takes each byte at once; the reference is patched to latch on CR48.
- **Colour stacks.** CR4A and CR4B are three-byte stacks, low byte first, behind one shared pointer. Every write to either one advances the pointer, and a read of CR45 resets it. A fourth write is lost, as 86Box does.
- **Modes.** The cursor shows only in the enhanced modes (8 bpp and up) and over the primary stream, never in a VGA-compatible mode (databook 18-13), even when enabled. 86Box draws it in VGA modes too; the reference is patched.
- **Pattern.** Each 16-byte line holds four groups of 16 pixels: an AND word, then an XOR word, high byte first, most significant bit leftmost. CR4E and CR4F start the pattern part way in, and a cursor hanging over the right or bottom edge is cut there.
- **Truth tables.** CR55 bit 4 selects between two truth tables. In MS-Windows mode, AND 0 shows the foreground colour when XOR is 1 and the background when XOR is 0; AND 1 with XOR 1 inverts the pixel; AND 1 with XOR 0 is transparent. In X11 mode, AND 1 shows a colour (by XOR) and AND 0 is transparent.
- **Colours.** At 8 bpp a cursor colour is a palette index and goes through the DAC and its mask. At 15/16/24/32 bpp it is a pixel value in the current format. Over the primary stream, the format comes from CR67's colour mode, as in 86Box; drivers set CR67 to match the stream.
- **Inversion.** An inverted pixel is the DAC's output with every bit flipped, so it inverts what the screen shows in every format.
- **Not built.** CR45 bit 4 (HWGC 1280 × 1024 right storage) is not built: the pattern is always the 1 KiB block at CR4C/CR4D.

### Tests

```
make -C rtl/video/virge test      # 12 tests x 4 seeds x 3 DDR3 latency modes
make -C rtl/video/virge mutate    # break the RTL 311 ways; every one must be caught
make -C rtl/video/virge synth     # Vivado out-of-context, XC7K325T at 100 and 74.25 MHz
make -C rtl/video/virge lint
```

`make test` fetches the 86Box sources at the pinned commit, checks their SHA-256 and patches them. It needs Verilator, gcc and curl, and the BIOS images in `bios/`. The `rom` test skips the ROM contents when they are missing.

| Test | What it checks |
|---|---|
| `regs` | Random traffic on SR/CR through ports and the MMIO VGA alias, including the unlock keys, SR09 bit 7, mono/colour port moves and I/O decode off. Also PCI configuration reads and writes, and streams registers against the databook model. A final sweep reads every register. |
| `mapping` | 150 random window configurations: CR53, CR58–CR5A, BAR0, MM850C, the ROM BAR and PCI memory decode. Each is probed at window edges and inside, across every MMIO region. Linear reads are compared with 86Box, 64 KiB windows with video memory. |
| `status` | MM8504 events, clears and enables, INTA# with CR32 bit 4, both engine resets (MPC restored, S3d writes dropped), MM850C, the DMA registers, the PCI mirror, and the CRTC's own vertical retrace rate at each colour depth. |
| `dma` | 40 random command DMA sessions against a driver model: both ring sizes, blocks of registers and image data that wrap and span updates, pauses, restarts, resets, direct writes in between and rings outside of memory. The CPU's ring writes reach the memory model only at a sync, and reads outside of the published part fail. The registers and pictures are compared with those of direct writes. |
| `s3d` | Dword writes to the 2D blocks compared with 86Box. Byte-enable writes to every block and the pattern RAM against the shared-register model, with an exact launch count. Commands stay NOP. |
| `blit` | 400 random 2D commands against 86Box: BitBLTs from the screen (including scrolls that overlap in the driver's scan direction, and rows wrapping at X 2048), mono and colour image transfers with every ITA and FDO and colour keys, rectangles, lines (driver-style and arbitrary DDA values) and chained polygons. Random ROPs, colour and mono patterns, 8/16/24 bpp (and reserved formats), clipping, DE and autoexecute. Up to four commands queue behind each other; then all of video memory, PYSTART and the MM8504 done bit are checked, and when MM8504 reads idle no memory request may still be outstanding. Now and then the engine is reset mid-command and must recover. |
| `memory` | 30,000 random CPU accesses (bytes, words, dwords, runs, read-modify-write) in a hot region and across all 4 MiB, interleaved with register and S3d traffic. Every read is compared with 86Box, then all of video memory. |
| `rom` | The expansion ROM through the PCI ROM BAR: the image compared with 86Box, the mirrored upper half, the enable bit. |
| `vga` | 20,000 random steps on the VGA ports and the VGA aperture against 86Box: every write mode, ALU function, rotation, set/reset, bit mask and read mode in chain 4 and planar, all four windows, the CPU bank (CR31, CR35, CR51, CR6A), enhanced mapping, the CR11/CR33/CR35 locks, DAC and monitor sense, latches (GRF8h–FBh), then all of video memory. Then odd/even at B8000h, comparing reads. 3C3h is checked on the core alone. |
| `perf` | Times fixed commands at 8/16/24 bpp from launch to idle and prints pixels per clock: fills, copies (640×480, rows as wide as the stride allows so the line buffers fill, a 16-pixel column, 64 small copies), lines (steep, shallow, a 3500-pixel scan line, and with a ROP that reads the destination), a polygon and image transfers. Every result is checked against 86Box. |
| `tri` | 300 random 3D commands against the databook model: triangles set up from vertices as a driver does, raw register values (any edges and attributes), and 3D lines, with every Z mode and compare, Z update, MUX buffering, alpha blending, 8/16/24 bpp (and reserved formats), clipping and autoexecute. About 40% of the triangles are textured (commands 1, 2, 5 and 6). Each takes a random texel format, filter, size, base, flat stride, wrap or border, lighting mode, fog, colours and texture base, with per-vertex U, V, W and D, now and then a W of 0 or one small enough to clamp Q. Up to four commands queue behind each other. Bursts of commands on one spot in the same buffers make each command read what the ones before it wrote: small triangles, triangles a few pixels wide, polylines (each 3D line starting on the pixel where the one before ended), and at 16 bpp MUX buffering's Z and draw passes taking turns, with blending. A burst mostly keeps one Z and blend state and writes only the registers that change, as a driver drawing a mesh does, so its commands follow each other closely. A burst shares one texture, so its triangles hit the texture caches. Within a burst, 2D rectangle fills clear parts of the Z buffer, the destination or the texture, queued behind the 3D commands. All of video memory is compared whenever the engine goes idle. Races the caches guard against rarely change what memory ends up holding, so the test also checks them where they happen: every Z word and destination pixel the unit reads must hold what the pixels before it, in drawing order, wrote there; every cache lookup must decide on the set's current entry; and no span may be taken while one of its Z reads meets a colour write still on its way (from an earlier span, or held or queued in the combiner), or a blend read meets a Z write. It counts the cache cases it met: pixels waiting for the one before, bytes forwarded from the combiners, sets in use, fills waiting for a queued write, write-only lines read later, cross-cache clears and spans waiting for the other cache's writes. Some perspective triangles take one W of 0 or at most 2^15 all over, so Q is 0 or clamped. During bursts the CPU rewrites texture dwords the caches took lately, with what memory holds, and no texture cache may hit on a line taken before such a write. For texturing it counts pixels that read texels or took the border, Q of 0 and clamped, second levels, second groups, lookups, hits and set waits, fill runs, flushes, and the CPU's writes. |
| `perf3d` | Times fixed 3D commands at 8/16/24 bpp from the first register write to idle: large triangles with each Z and blend mode, 256 triangles of 8×8 and 64 of 32×32, meshes of 8×8 and 16×16 quads, lines (steep, diagonal, shallow, 64 short ones), and register set-up alone. At 16 bpp it also times textured triangles from a 256×256 ARGB1555 texture: large ones nearest, bilinear, lit with perspective, trilinear, and with fog, Z and blending; 8×8 ones with Z; and a textured mesh. It prints pixels and triangles per clock, where the unit's clocks went (drawing, held back, waiting for reads, sets, the walker) and the cache hit rates. Every result is checked against the model. |
| `retrace` | One run with real HDMI frames: modes of 60, 70 and 43 Hz take their retrace at the start of HDMI's vertical blanking, and with `emulate_refresh` the 70 Hz one keeps its own rate while the others stay with HDMI. A mode whose retrace line lies past the end of its frame has none. A flip of the primary stream (MM81C0, MM81C4, MM81CC) right before the retrace shows in the next picture, one at any point of the blanking after it in the one after that. |
| `display` | 25 pictures compared pixel by pixel with 86Box's renderer, scaled to the video mode: text with cursor and blink in both phases, planar 640×480 and 320×200, split screen with start address and byte and pixel panning, rows wrapping at 256 KiB, CGA, VGA 256-colour with a DAC mask, enhanced 8/15/16/24/32 bpp up to 1600×1200, double scan, start address from CR69 and from CR31/CR51, CR43 bit 7, and the primary stream in every format with both frame buffers. Every enhanced and stream picture carries the hardware cursor at random: either truth table, colours from a random stack fill (now and then a lost fourth byte), random position and offsets, sometimes hanging over the right or bottom edge or moved without the CR48 write, with a pattern from whatever a random 1 KiB segment holds. The VGA 256-colour picture has the cursor enabled, and it must not show. The display must never run out of data. |

`display`, `pictures` and `retrace` run in a build of their own without the 3D unit, which is about 8 times as fast. `pictures` has random settings of every format. Both use video modes that are shortened to 180 to 240 lines. `make test-display-full` runs them in real modes from 640×480 to 1920×1200, which takes minutes.

The DDR3 model stalls at random, takes the bus away in another master's 16-line turns, and has a latency of up to 400 clocks in the slow mode. Results must be identical in all three modes.

`VIRGE_ONLY=<text>` limits the display test to the pictures whose names contain the text, and `VIRGE_DUMP=<file>` writes a failing picture and its reference as one PPM.

### Real-program replay

```
make -C rtl/video/virge capture   # run a real S3D program on a patched 86Box and record it
make -C rtl/video/virge replay    # play the recording into the core, picture by picture
```

The random tests cover what the databook allows. The replay shows what a real program does with it. `capture` runs the DOS version of Terminal Velocity 3D from S3's Game Pak (shareware, [archive.org](https://archive.org/details/S3GAMEPAK)) on 86Box's ViRGE/DX, through its attract mode, which draws perspective-textured, fogged 640×480×15 scenes through the primary stream:
- The machine is an ASUS P/I-P55T2P4 with a Pentium 133 and 16 MiB. The ViRGE/DX runs S3's generic BIOS (`bios/86c375_1.bin`). FreeDOS 1.3 boots from its official boot floppy, and the game sits on a FAT16 disk built with mtools. S3DRUN lets the game, written for the ViRGE 325, find the DX.
- 86Box builds from the pinned reference commit, with the capture patched in: `sim/virge_capture_patch.py` adds `sim/virge_capture.c`. It runs without a window, held under its automation socket. The script answers the BIOS and the game's setup with keystrokes, so every run captures the same thing.
- 86Box's option to dither 15 and 16 bpp 3D output is off: the databook has no dithering, and neither has the core.
- The patch wraps every bus handler of the card: PCI configuration, ports, the VGA window, the linear window and both MMIO windows. From the chosen frame on, every access goes into `trace.bin` in bus order, reads with their values. Every finished 86Box frame is marked, and every sixth one is saved in `frames.bin`.
- The trace starts from a snapshot taken with the engine idle: video memory goes into `vram.bin`, and register writes restore the card's state.
  - The VGA, sequencer, CRTC (with the S3 extensions) and DAC values come from 86Box's registers.
  - The MMIO registers and PCI configuration are what software last wrote there, recorded from power-on.
  - CMD_SET goes in as a NOP first, so restoring the other registers launches nothing.
  - The VGA enable (3C3h), which the BIOS sets at POST and 86Box does not keep, is set.
  - Everything before the snapshot is left out. The title and menu screens alone write the VGA window 180 million times.

The `replay` test loads `vram.bin` into the DDR3 model and plays the trace into the core in order:
- **Writes** go in as captured.
- **Reads** go in once (a driver's run of identical polls is one read), except reads of the DAC data port, which step its index.
- **Engine polls:** a read of MM8504 that found the S3d engine idle waits until the core's engine is idle too.
- **Pictures:** for every saved 86Box picture, the core's display shows one frame, which is compared with the picture as `compare_frame` scales it. The core's frame is taken where the trace reaches the frame record before the saved picture, because 86Box saves a picture after scanning it, with the frame buffer it took at the start of that frame.
- **Output:** `sim/virge_replay_pictures.py` writes each pair side by side, with the differing pixels in red, to `build/capture/replay/<frame>.png`, plus a contact sheet `sheet.png`.
- **Pass rule:** differences are reported, not failures. The test fails only on a hang or a broken check.
- **Narrowing it down:** `VIRGE_REPLAY_EVERY=<n>` takes every n-th saved picture, and `VIRGE_REPLAY_PICTURES=<n>` stops after n.

What the first capture showed (2026-12-05, 100 pictures from 86Box frames 5706–6300):
- **Every difference is a known deviation or a race in the game.** With V2TPP sampled the way 86Box does (in a throwaway build), the first pictures match bit for bit; what remains is listed below.
- **V2TPP:** about a quarter of the triangles use it, on the more distant ground. The core filters the texel and the one below it; 86Box takes the nearest texel. This accounts for nearly all differing pixels (up to 225,909 in one picture).
- **The border:** the game writes a 1-pixel border into the back buffer with the CPU right after its last triangles, without waiting for the engine to idle. 86Box's 3D, which runs in its own thread, then paints over the top row and the left column; the core has finished by then.
- **Stars:** they are Gouraud triangles with the fog bit set; 86Box fogs them.
- **Speed:** a game frame is a 2D clear of the 638×480 back buffer (about 306,000 clocks) and then the triangles. The replay feeds them faster than the engine draws, so here the engine sets the pace; on the board the 486 does (next point). Top-down scenes draw about 305,000 textured pixels at 0.98–0.99 pixels per clock, 6.15 ms a frame at 100 MHz. Flying scenes draw 630 triangles and about 140,000 pixels at 0.79–0.86 pixels per clock, 4.75 ms a frame. With the wide 2D path the clear takes about 53,000 clocks: 3.62 ms a frame top-down, 2.22 ms flying.
- **On the board** (2026-12-10, a 486DX4-100, the attract mode's flight): about 11 frames a second. Counted over 15 s, before the retrace ran at 60 Hz (10 frames a second), the 3D unit was busy 3.4% of the time and the 2D unit 0.4%, the 486 waited about 2% of it for the engine and 16% for vertical retrace. The rest is the 486: in 86Box with a 486DX4-100, half of the time goes to the game's own code and 43% to S3's S3D library, which sets every triangle up in floating point.

#### The video BIOS

```
make -C rtl/video/virge capture SCENARIO=bios BIOS=s3       # or BIOS=diamond
make -C rtl/video/virge replay SCENARIO=bios BIOS=s3
```

The `bios` scenario boots the same machine with the trace armed from the card's first access at power-on, so it starts from an empty card and no snapshot: the motherboard BIOS's probing, the video BIOS's POST, and FreeDOS. At the prompt it runs `MODES.COM` (`sim/virge_modes.asm`), which shows mode 03h with every character and attribute, mode 12h with 16-colour squares written through the map mask, mode 13h with ramps, and then every VESA mode the BIOS lists of 101h, 103h, 105h, 110h, 111h, 112h, 114h, 115h and 117h, filled through window A with bank switching (4F05h). Each picture is held for a few BIOS ticks, waited for with `hlt`, so no polling loop fills the trace. 86Box's automation reads of the text screen are left out of the trace. Every tenth picture is saved. The S3 capture is 284 MiB of trace, the Diamond one 510 MiB; each replays in about 75–85 minutes.

`capture` needs git, cmake, ninja and 86Box's build dependencies, plus 7z, mtools, sfdisk and nasm. It fetches FreeDOS 1.3 into `build/capture/dl` and reads user-supplied proprietary inputs (`0207_j2.bin`, plus `GAME_PAK_C.ISO` and `s3drundos.zip` for `SCENARIO=game`) from `--inputs` / `VIRGE_CAPTURE_INPUTS` (default `build/capture/dl`). A 10-second capture is about 170 MiB of trace and 117 MiB of pictures.

`VIRGE_TRACE=1` prints every register write of the blit test, and `VIRGE_WATCH=<line>` every write the memory model takes for one 16-byte line.

Phase 3 results (2026-12-04, Vivado 2026.2), with the 2D unit's ring buffers and gapless spans:
- All 120 test runs pass, as do 120 further blit runs (seeds 100–139), and all 149 mutations are caught.
- Out of context on the XC7K325T, routed: WNS +1.00 ns at 100 MHz and +1.01 ns at 74.25 MHz, WHS +0.02 ns. The worst 100 MHz path runs from the line walker's scan line through the span address to the register before the span queue.
- Size: 15,278 LUTs, 13,433 flip-flops, 29 block RAM tiles, 4 DSPs. The 2D unit is 3,900 LUTs, 2,078 flip-flops, 8 RAMB36 (its line buffers) and 2 DSPs. The S3d register file grew to about 3,900 LUTs now that the engine reads every register.

Phase 2 results (2026-12-03, Vivado 2026.2):
- All 96 test runs pass, and all 102 mutations are caught.
- Out of context on the XC7K325T, routed: WNS +1.23 ns at 100 MHz and +0.91 ns at 74.25 MHz, WHS +0.035 ns.
- Size: 8,693 LUTs, 11,228 flip-flops, 21 block RAM tiles, 2 DSPs. The block RAM is mostly the 64 KiB font mirror (16 tiles) and the two 8 KiB row buffers.
- Not covered: GR6 bit 1 (chain odd/even) with byte-mode CRTC addressing. It only changes where odd/even data sits in the core's compact layout, which 86Box does not share, and no tested display mode reads it.

Phase 1 results (2026-12-03, Vivado 2026.2):
- All 72 test runs pass, and all 58 mutations are caught.
- Out of context on the XC7K325T at 100 MHz, routed: WNS +1.72 ns, WHS +0.05 ns.
- Size: 5,372 LUTs, 8,335 flip-flops, no block RAM or DSP.
- Most of the flip-flops are register storage: the S3d register file with its pattern RAM, and the streams, LPB and DMA registers. Moving the pattern RAM and LPB into distributed RAM is an option if space gets tight.

Phase 4 results (2026-12-04, Vivado 2026.2): 3D lines and Gouraud and textured triangles with Z, MUX buffering, blending, lighting and fog, four commands in flight, and the Z, destination and texture caches.
- All 144 test runs pass (12 tests × 4 seeds × 3 latencies), and all 272 mutations of that phase are caught (`make mutate`, 24 at a time).
  - Each `tri` run checks 240,000 to 660,000 cache reads against the scoreboard.
  - Each `tri` run draws 39 to 159 textured commands bit for bit as the model does.
- Out of context on the XC7K325T, routed: WNS +0.20 ns at 100 MHz and +0.23 ns at 74.25 MHz, WHS +0.04 ns. The worst 100 MHz path runs from a texture cache's run counter into the fill route queue.
- Size: 39,519 LUTs, 30,700 flip-flops, 44 RAMB36 and 20 RAMB18, 76 DSPs.
  - The 3D unit is 23,820 LUTs, 17,385 flip-flops, 16 RAMB36, 18 RAMB18 and 72 DSPs.
  - Its texture unit is 11,783 LUTs, 6,885 flip-flops, 8 RAMB36 (the four caches' data), 12 RAMB18 (their tags) and 52 DSPs (the divider, the U and V products, the filters, lighting and fog).
- `perf3d`, clocks per triangle at 16 bpp (typical DDR3 latency), without the caches, when they went in, and now:

| Case | Without | With | Now |
|---|---|---|---|
| 256 triangles 8×8, Z | 108.5 | 49.0 | 50.2 |
| Mesh of 8×8 quads, Z | 105.1 | 46.5 | 46.4 |
| Mesh of 16×16 quads, Z | 198.5 | 138.9 | 138.7 |
| Mesh of 16×16 quads, Z and blending | 219.5 | 144.8 | 144.0 |
| 64 triangles 32×32, Z | 609.0 | 550.6 | 551.4 |
| 64 lines of 16 pixels, Z | 109.2 | 76.5 | 77.1 |
| 400×300 triangle, Z and blending | 63,903 | 64,152 | 63,660 |
| Vertical line of 480 pixels, Z | 2,142 | 2,319 | 2,304 |

Z hit rates in the meshes are 46-62%. A large triangle runs at about a pixel per clock. A vertical Z line touches a new line with every pixel, so the caches cannot help it; it is about 8% slower than without them, from the lookup in front of each fill. Register set-up alone takes 17 clocks per triangle.

- Textured `perf3d` at 16 bpp, from a 256×256 ARGB1555 texture:

| Case | Pixels per clock | Texture hits |
|---|---|---|
| 400×300, nearest | 0.992 | 88.9% |
| 400×300, bilinear | 0.994 | 95.0% |
| 400×300, bilinear, lit, perspective | 0.992 | 95.0% |
| 400×300, trilinear, lit, perspective | 0.470 | 98.3% |
| 400×300, bilinear, fog, Z and blending | 0.882 | 95.0% |
| 256 triangles 8×8, Z | 0.466 (77.3 clocks per triangle) | 88.9% |
| Mesh of 16×16 quads, Z | 0.871 (147.0 clocks per triangle) | 96.3% |

Untextured triangles skip the texture unit while it is empty, so they keep their speed. A bilinear pixel takes one clock: its up to four lines are looked up in the four caches at once. Trilinear takes two passes, one per level. Small textured triangles wait on memory latency; each brings new texels in.

Hardware cursor results (2026-12-04, Vivado 2026.2):
- All 144 test runs pass. Each `display` run enables the cursor in 17 pictures: 16 where it shows, and the VGA picture, where it must not. Every one matches 86Box (with its patches) pixel for pixel.
- All 19 cursor mutations are caught, as are the 54 other mutations of the display, register and top-level files.
- Out of context on the XC7K325T, routed: WNS +0.39 ns at 100 MHz and +0.26 ns at 74.25 MHz, WHS +0.05 ns.
- Size: 39,985 LUTs, 31,433 flip-flops, 44 RAMB36 and 20 RAMB18, 76 DSPs. The cursor adds about 470 LUTs and 730 flip-flops: its settings, the position latch and colour stacks, and the 64-row pattern RAM in distributed memory.
- The pattern costs at most 64 line reads a frame, in one run during vertical blanking.

2D wide path results (2026-12-05, Vivado 2026.2):
- All 144 test runs pass; the random `blit` runs compare every command with 86Box (with its patches) byte for byte.
- All 311 mutations are caught (`make mutate`, 24 at a time). The 2D source ring's room check lost its mutation: with writes ahead of reads and a line a clock, the fetch stays within about two spans of the pixel unit (511 of 1024 lines at most, even with 2048-pixel 24 bpp rows), so the check is a safety net no test reaches.
- Out of context on the XC7K325T, routed: WNS +0.28 ns at 100 MHz (the texture cache path as before) and +0.84 ns at 74.25 MHz, WHS +0.04 ns. The worst 2D path, +0.42 ns, is the walker's source address, not the wide path.
- Size: 42,726 LUTs, 32,628 flip-flops, 44 RAMB36 and 20 RAMB18, 76 DSPs. The 2D unit grows from 3,835 to 5,960 LUTs and from 2,078 to 3,292 flip-flops: the source byte shifter, the pattern turn, the 128-bit ROP and the stage registers.
