# G3D: a GeForce-class 3D core

G3D takes vertices and draws pixels. It does what the first GeForce cards took over from the CPU (transform, lighting, clipping, triangle setup) and has their pixel features. The registers are its own, not NVIDIA's. It sits beside the ViRGE as PCI function `00:04.0` and draws into the ViRGE's memory, which shows the picture.

The whole core is experimental and off by default. On the board it passes `G3DTEST` (below). `make bitstream G3D=1` builds the board with it in `build/qmtech_486-g3d/`.

The default build has the part of it that the [Voodoo Graphics](../voodoo/README.md) draws with (`FULL=0` in [`g3d.sv`](g3d.sv)), and no function `00:04.0`. That leaves triangles given by gradients and pixels, 16 bits of colour and depth, one texture unit with the Voodoo's formats, and the combiner modes that the Voodoo's settings need. There are no vertices, display lists, clears, Hi-Z, stencil, cube maps, trilinear filter, compressed or 32-bit textures. With the Voodoo's own logic they take (the whole core from a routed board build, the part synthesized by itself):

| | LUTs | Flip-flops | Block RAM (36 Kb) | DSP slices |
| --- | ---: | ---: | ---: | ---: |
| Whole core, two texture units | 66,411 | 60,093 | 92.5 | 447 |
| The Voodoo's part, one texture unit | 39,405 | 36,310 | 39 | 229 |

## Features

| | |
| --- | --- |
| Vertices | Programmable engine: 512 instructions, 256 constants, 64 threads; a fixed-function layer with directional and point lights, specular, reflection vectors and fog comes with [`lib/g3d.c`](lib/g3d.c) |
| Primitives | Lists, strips and fans; arrays, 16-bit indices, or vertices in the command stream; a cache of 54 transformed vertices |
| Clipping | Near plane and guard band, in hardware |
| Triangles | 4 bits of subpixel precision, top-left rule, culling, flat or perspective-correct attributes, depth offset, scissor |
| Depth | 24 bits and 8 of stencil, always tested before texturing; Hi-Z, compression and clears of a tile a clock for surfaces up to 1024×1024 |
| Textures | Two a pixel, up to 2048×2048, mipmaps, bilinear and trilinear, repeat, clamp, mirror, cube maps, projection; 8888, 565, 1555, 4444, L8, A8, I8, AL88, P8, DXT1, DXT3, DXT5 |
| Combiners | Up to three general stages and a final one, in the manner of NVIDIA's register combiners: signed values, dot products, multiplexer, a fifth input; colour key and alpha mask |
| Pixels | 565, 555 or 8888; all blend factors, alpha test, write masks, dithering |

## Speed

At 100 MHz the core can fill 4 pixels a clock with two textures each (400 Mpixel/s, 800 Mtexel/s), set up a triangle every 4 clocks (25 million a second) and run one 4-lane vertex instruction a clock. Measured on the board with `G3DTEST` at 640×480, 16 bits a pixel, while the display is on; the simulation with the board's DDR3 controller (`make -C sim perf`) is within a few percent:

| | |
| --- | ---: |
| Flat, no depth | 384 Mpixel/s |
| Flat, depth test passes | 295 Mpixel/s |
| Hidden behind something (Hi-Z) | 2,900 Mpixel/s |
| Textured, no depth / with depth | 334 / 214 Mpixel/s |
| DXT1 texture and depth | 248 Mpixel/s |
| Trilinear and depth | 119 Mpixel/s |
| Two textures and depth | 181 Mpixel/s |
| Alpha blending | 307 Mpixel/s |
| Tiny triangles, transformed / and lit | 15.6 / 14.2 million/s |
| Tiny triangles, two lights with specular | 4.7 million/s |
| Triangles of about 21 pixels, textured, depth (the test `50 pixels`) | 6.7 million/s |

What limits it is memory in nearly all fill tests: the port has 1.6 GB/s, and about 80% of that is usable. Small triangles are limited by the vertex engine. The 486 writes a command dword in 10 clocks (40 MB/s), which limits scenes of many small objects: boxes with their own matrix reach 3.7 million triangles/s, where the core alone could draw 8.2.

## Bus interface

[`g3d_device.sv`](g3d_device.sv), vendor and device ID `10EE:4733`.

| BAR0 (64 KiB) | | |
| --- | --- | --- |
| `0000h` | R | `47334431h` |
| `0004h` | R | Bits 11-0: free dwords in the command FIFO, bit 16: idle and everything is in memory |
| | W | Bit 0: reset the core |
| `0008h` | R | The last fence |
| `000Ch`, `0010h` | R | Address and size of the core's memory |
| `0014h`, `0018h` | R | Busy units, a counter of clocks |
| `001Ch` | R | Bit 0: a snapshot of the counters is being taken, bits 15-8: how many counters there are |
| | W | Take a snapshot of the counters |
| `0400h`-`0767h` | R | The snapshot, 48 bits every 8 bytes |
| `8000h`-`FFFFh` | W | The command FIFO (2048 dwords), at every address. The bus waits while it is full |

BAR1 (32 MiB) is DDR3 from `E000000h` on. A BIOS that does not know the core leaves both BARs at 0, then a program has to place them, like `G3DTEST` at `E4000000h` and `E6000000h`. The commands take DDR3 addresses: address & `1FFFFFFh` is the offset in the BAR. The core has `E400000h`-`F7BFFFFh` (19.75 MiB) and the ViRGE's 4 MiB at `F800000h`; it writes nothing else, and CPU writes through BAR1 only reach the first of the two. Commands written after an upload see it.

The caches of the CPU and the board do not know of the core. Vertices, indices, textures and command lists therefore have to be written through BAR1, not left in ordinary memory.

## Commands

The first dword has the command in bits 31-28.

| | | |
| --- | --- | --- |
| 1 | Registers | 27-16 count, 7-0 the first; then the values |
| 2 | Draw vertices from the stream | 25-24 list, strip, fan; 15-0 count; then the vertices |
| 3 | Draw an array | The same; then the first vertex |
| 4 | Draw indexed | 25-24 as above, 23-0 count; then the address of the indices (16-byte aligned) |
| 5 | Draw with indices from the stream | 15-0 count; then two indices in a dword |
| 6 | Clear | 24 colour, 25 depth, 26 it is the whole depth surface, 27 write the depth out uncompressed instead; then y0:x0 and y1:x1 |
| 7 | Fence | Then the value: it appears in the register when everything before is in memory |
| 8 | Run a list | 23-0 dwords; then its address (16-byte aligned). Lists do not nest |
| 9 | Constants | 27-16 vectors, 7-0 the first; four floats each |
| 10 | Vertex program | 27-16 instructions, 8-0 the first; three dwords each |
| 11 | Palette | 27-16 entries, 7-0 the first; ARGB. With 2 in bits 15-12 the 64 entries of the fog table: 7-0 alpha, 15-8 the change to the next one times 4 |
| 12 | Triangle with gradients | 0 texture 0, 1 texture 1, 2 primary colour, 3 secondary colour and fog, 8 rectangle; then three corners y:x in 1/16 pixels; then groups of floats, each at the first corner, per pixel along x, along y: z w, r g b a, sr sg sb f, s t q, s t q |
| 13 | One or two pixels | 0 two, 1 with colours, 2 with depths; then y:x; ARGB colours; z1:z0, 16 bits each |

Triangles with gradients are not clipped, culled or shaded flat, and what the state uses has to be in one of their groups. A rectangle goes from the first corner to the second along x and to the third along y. Pixels have a primary colour and a depth, no texture coordinates; 1/w is 1.

## Registers

| | |
| --- | --- |
| `00`, `01` | Colour surface: address (16-byte aligned), pitch in bytes (15-0), 32 bits (16), 555 (17) |
| `02`, `03` | Depth surface: address (128-byte aligned), pitch in tiles of 8×4 pixels |
| `04`, `05` | Scissor: y0:x0, y1:x1 (exclusive) |
| `06` | 0 cull clockwise, 1 cull counterclockwise, 2 flat, 3 its colour from the last vertex, 4 no clipping, 5 Hi-Z and compression, 6 stipple |
| `07` | 0 depth test, 3-1 function, 4 write, 5 depth of 16 bits (in bits 23-8). With 16 bits also: 6 the depth is 1/w as a float of 4 and 12 bits, 7 bias, 8 compare with a constant |
| `08`, `09` | Stencil: 0 on, 3-1 function, 6-4 fail, 9-7 depth fail, 12-10 pass, 23-16 reference; 7-0 mask, 15-8 write mask |
| `0A` | 0 blend, 1 drop what `2D` says, 7-4 source, 11-8 destination, 12 dither (2: the Voodoo's 4×4 matrix, 3: its 2×2), 19-16 write mask (ARGB), 20 alpha test, 23-21 function, 31-24 reference |
| `0B` | Depth offset, 24 bits signed. With 16 bits of depth: 15-0 bias, 31-16 constant |
| `0C` | Stipple: a bit for each pixel of a tile, (y & 3) × 8 + (x & 7) |
| `10`-`12`, `14`-`16` | Textures: address, mode (`G3D_TEX_MODE` and the flags after it in [`lib/g3d.h`](lib/g3d.h)), level bias (s4.4) |
| `20`-`23`, `24`-`27`, `18`-`1B` | Combiner stages: colour inputs, alpha inputs, colour outputs, alpha outputs. Bits 31-24 of the outputs are an input that is added to AB + CD, unless the multiplexer is on |
| `28`, `29` | Final combiner: A B C D, then E F G; 25-24 general stages less one (0 to 2), 26 the texture units' factors are the alphas of the secondary colour (unit 0) and spare 1 (unit 1), 27 from the last general stage on, the primary colour is constant 0 where texture 0's alpha is 128 or more |
| `2A`-`2C` | Combiner constants, fog colour; bit 24 of `2C`: the fog's alpha comes from the table and the pixel's 1/w |
| `2D` | Colour key: 23-0 a colour, 24 drop pixels of this colour, 25 drop pixels with an even alpha, 27-26 and 29-28 whose colour and alpha: 0 primary, 1 texture 0, 2 constant 1, as the last general stage finds them |
| `30`, `31` | Clear colour (16-bit colours twice), clear depth and stencil |
| `40`-`43` | Vertex address, format and stride, program, clipper's program |

`32`-`3F` are the core's own: do not write them. [`lib/g3d.h`](lib/g3d.h) has names for everything, builders for all commands, an assembler for vertex programs, the fixed-function layer and the texture layout. It is C89 and builds with Open Watcom.

## Rules for programs

- An instruction can read one input register and one constant. Combiner stages can write registers 4, 5, 8, 9, 12 and 13.
- Vertex outputs that a program does not write are undefined, and so is what the combiners make of them.
- Textures are stored in blocks of 4×4 texels (`g3d_tile_level`), all levels one after the other; their address is aligned to a block.
- A depth surface is either always or never used with bit 5 of register `06`. With it, `g3d_expand_depth` and a fence come before the CPU or a texture reads it.
- After changing vertices, indices or textures that the core has already used, or before texturing from a surface it has drawn, send a fence. Before the CPU overwrites them, wait for it.
- Each general stage beyond the first takes a pass through the combiners: with two, the core fills at most 2 pixels a clock, with three 1.33.
- [`sim/g3d_voodoo_combine.h`](sim/g3d_voodoo_combine.h) has the settings for every combine, fog, blend and key mode of the Voodoo Graphics.
- Reset leaves constants, palette and programs as they were.

## Counters

109 counters show where the time goes: how long each unit is busy, what moves and what waits between the units, lookups and misses of every cache, pixels tested, passed and drawn, memory lines for each client, what the 486 does on its bus, and what the Voodoo's side is doing. [`g3d_pkg.sv`](g3d_pkg.sv) lists them (`EV_...`), [`g3d_counters.sv`](g3d_counters.sv) counts. They always run and are never cleared: take a snapshot, wait, take another and subtract.

`tools/g3dstat.py` reads them over JTAG through the Pico, while a game runs, and prints a report. `-s 10` measures for 10 seconds, `-w` repeats.

A unit is busy while it holds work, also when it cannot go on. The unit to look at is therefore the last one that is busy nearly all the time while the units behind it are not, and the waits at its output tell whether it is the slow one.

## Tests

| | |
| --- | --- |
| `make -C sim test` | Scenes and random state on the core and through the board's bus interface, compared with the model ([`sim/g3d_model.cpp`](sim/g3d_model.cpp)) in every byte |
| `make -C sim perf` | The figures above; the picture has to be the model's as well |
| `make -C sim pictures` | The scenes, drawn by the model |
| `make -C sim board` | `G3DTEST.EXE` and `G3DTEST.DAT` for the board |

`G3DTEST` replays recorded scenes, random state and the benchmarks on the board from DOS, compares checksums of what they leave in memory with the model's, and writes the results to `G3DTEST.TXT`. `G3DTEST /D 30` draws 30 textured and lit rings until a key is pressed, and reports the frame rate; `/B` does not wait for the display.
