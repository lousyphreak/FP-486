# DECELERATOR

A DOS demo for the FP-486. A real 100 MHz 486DX4 drives an S3 ViRGE/DX and a Roland MT-32, both rebuilt in one FPGA. It lasts 2 minutes 35 seconds, at 640×480 in 24-bit colour. It aims at 60 frames a second, and at 30 in the city.

The ViRGE was nicknamed the "3D decelerator", and the original is slow. This one takes the same commands, but its 3D engine is a new design, built to be fast. Now the 486 is the slow part: setting up triangles alone can keep the card waiting. The demo does as little of that as it can, down to four register writes for a particle.

| Bar | Scene | How it is drawn |
|---:|---|---|
| 0 | Opening | full-screen clouds, filtered and blended |
| 8 | Title | a chrome logo; for the rays, each frame enlarges a small copy of the previous picture and draws half the letters into it |
| 16 | Tunnel | perspective, trilinear filtering, lighting, fog; each neon hoop is a blended rectangle, with a second one for its bright core as it comes closer, and one hoop leaves the screen on every beat |
| 24 | Knot | drawn twice, with the floor blended over the reflection |
| 32 | Particles | up to 4,000 blended sprites |
| 40 | Landscape | a Z-buffered 64×64 height map, coarser with distance; fog, cloud and water planes; near the camera a second, blended layer of water reaches a little way up the shore |
| 52 | Triangle storm | up to 72 Z-buffered copies of a knot, forming three rings; then up to 128 that rain down and wind into two intertwined ropes, about 20,000 triangles a frame |
| 60 | City | eight kinds of city block, copied in two sets of colours and at different heights; up to 16,000 triangles a frame, trilinear filtering |
| 72 | Cube | a large cube orbited by twelve small ones; two 256×256 textures take turns being drawn into each other, and the result covers the cubes and the background |
| 80 | Credits | the gold logo and fireworks share the title's feedback effect; the logo blows up on the last chord |

## Running it

It needs an FP-486 build with the ViRGE's 3D unit (`make bitstream VIRGE_3D=1`). For the music, load an MT-32 pack with `FP486 SYNTH SD:name.PAK`. Copy `build/DECEL.EXE` to the DOS drive and run `DECEL` from plain DOS, not from a Windows DOS box. `dos/DECEL.BAT` does the setting up: it loads `MT32.PAK` from the SD card, sets the mixer with `C:\SBPRO\SBP-SET` and starts `C:\DECEL\DECEL.EXE` with the same options.

| Option | |
|---|---|
| `/P:330` | MPU-401 port in hexadecimal; 330 is the default |
| `/Q` | no music |
| `/N` | hides the live statistics and skips some pixel counts, so the totals on exit are too low |
| `/R` | prints scene timings on exit |
| `/V` | does not wait for the vertical retrace: each retrace shows the newest finished frame, and a frame replaced before that is never shown. Animation and music keep their speed |
| `/B:first[,last]` | starts at bar `first` (0 to 95) and stops before `last`: `/B:32,40` plays the particles |

Esc quits.

The demo also accepts original ViRGE/DX and GX cards with 4 MB, but has never been tried on one. It relies on the card stalling writes when its FIFO is full, as the FP-486's core does. If the command DMA does not work, the storm ends with the 72 copies.

The animation follows the music's timer, even with `/Q`. Each frame is drawn a few frames ahead of the music, for the moment it will reach the screen. Flashes and pulses follow the drums of the song. A late frame makes the next step longer. After late frames, the particle and storm scenes draw fewer objects. Once the storm's ropes are wound and its counter has passed a million triangles a second, a larger counter replaces the caption and the other numbers from the next beat until the scene ends.

## The numbers on the screen

A triangle is one 3D command, so a rectangle counts as one too. Pixels are the visible area of every command before the Z test, so overlapping ones count each time. Drawing into textures counts too. 2D clears do not count. To save time, triangles that are partly off the screen are measured on every eighth frame only. The pixel count reads up to 5% higher than the core's reference model in the city and up to 12% higher in some particle frames.

`/R` lists each scene by its first bar. `CPU ms` is the average time the CPU spends on a frame, including bus stalls but not the wait for a free buffer, and `max ms` is the longest. `miss` counts the retraces by which frames were late; the budget is one retrace a frame, or two in the city. With `/V` it stays at zero. `min %` is the lowest level, down to 50, to which late frames reduced the number of objects; only the particles and the storm do that.

## How the 486 feeds the ViRGE

- **No FIFO polling.** The core stalls writes when its FIFO is full, so the demo never asks for room.
- **Autoexecute.** Writing a triangle's last register starts it. Particles share their gradients and colour, which leaves four writes each.
- **Integer set-up.** Meshes are transformed and set up with integer multiplications and tables of reciprocals, without divisions.
- **One command for a rectangle.** A ViRGE triangle with two vertical edges is a rectangle. Particles, full-screen layers and text are drawn this way.
- **Copies.** The card keeps its registers from one triangle to the next. The storm's first part sets up two knots a frame and the city about 1,000 triangles. A copy differs only in where it lies, so it takes six register writes and five additions. To make a tower shorter, the demo lowers its whole block, and the Z buffer hides what is below the street. The second set of colours costs two more register writes per triangle that is set up, not per copy.
- **No reading back.** Open Watcom may turn `register = -x` into a write and a negation in place, which reads the register before the card has taken the write from its queue. `whole()` in `src/virge.h` prevents that.
- **Overlapping frames.** After a frame's last command comes a one-pixel fill outside the picture. When that pixel reaches video memory, the frame is finished, and the demo queues it for a retrace, mostly from the timer interrupt. Meanwhile the CPU is already working on the next frame. With three buffers, the CPU and the card can each spend nearly a whole retrace on every frame.
- **Reusing drawing commands.** The card's command DMA reads register writes from a 64 KiB ring in main memory. In the storm's second part, the CPU writes four finished knots into the ring for each frame, and the card reads them over and over. Another copy of some 160 triangles costs the CPU seven writes. They move the start of the frame and Z buffers, which works only in steps of 8 pixels sideways and single lines up and down. The remaining 0 to 7 pixels are built into the knot, so all its copies drift sideways together, but each column falls at its own speed.
- **A clock without interrupts.** A write to a full FIFO can hold the bus for several milliseconds, long enough to lose timer interrupts. The time therefore comes from the timer's channel 2.

## Building

The board's bitstream needs the ViRGE's 3D engine, which the default build leaves out: `make bitstream VIRGE_3D=1`.

`make` builds `build/DECEL.EXE`. It needs a C compiler for the host, Open Watcom, NASM and Python with Pillow. If Open Watcom is not in `/opt/watcom`, use `make WATCOM=/path/to/watcom`. Programs compute all textures, shapes and letters. The textures and letters are made during the build and stored in the EXE, the other shapes when the demo starts. `tools/song.py` writes the music and the list of drum hits that the pictures follow.

`make host` builds an offline renderer that sends the same register writes to the core's reference model:

```sh
build/decel-host 1600 1600 1 frame%05d.ppm           # frame 1600; a bar is 96 frames
WARM=90 build/decel-host 900 900 1 frame%05d.ppm     # feedback scenes need the frames before
build/decel-host 0 9215 96 =                         # commands, writes and pixels, every 96th frame
```

It does not measure time: the frame rate on the screen always shows the scene's target.

`make song.wav MUNT=path/to/munt/build ROMS=path/to/roms` writes `build/song.wav` with [Munt](https://github.com/munt/munt). It expects `pcm_mt32.rom` and `ctrl_mt32_1_07.rom`, or another control ROM named with `CONTROL=`.
