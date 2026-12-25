# Voodoo Graphics

A 3dfx Voodoo Graphics (SST-1) for DOS and Windows programs that bring their own Glide. The registers, the frame buffer and the texture memory are those of the card. Behind them the [G3D core](../g3d/README.md) draws: this directory turns the card's register writes into the core's commands. The core has the Voodoo's own features for that, such as triangles given by gradients, the 16-bit depth formats, the fog table, its texture layout and formats, and its dither.

It is part of the default build (`VOODOO=0` leaves it out), with only the part of the G3D core that it needs. Flash the BIOS of the same tree, which places the card. On the board, the 30 test programs of 3dfx's Glide, Tomb Raider (3dfx version) and Descent II (3dfx version 1.2) run and look right.

| | |
| --- | --- |
| PCI | `00:05.0`, `121A:0001`, revision 2; 16 MiB at `E5000000h`; no interrupt |
| Frame buffer | 4 MB: three colour buffers of up to 1024×768 and a depth buffer, 16 bits each |
| Texture unit | one, with 4 MB (`VOODOO_TMUS=2` for two, tested only in simulation) |
| FIFO | 65,536 writes: 512 in block RAM, the others in DDR3 |
| Picture | through the ViRGE's display and scaler while the card is on, with the gamma table |

| File | |
| --- | --- |
| `voodoo.sv` | takes the writes in order: triangles, frame buffer, textures, fills, swaps |
| `voodoo_host.sv` | the CPU's side: posted writes, status, initialization, video and DAC registers |
| `voodoo_fifo.sv` | the FIFO with its part in DDR3 |
| `voodoo_state.sv` | the core's registers for the Voodoo's modes; only those that changed are sent |
| `voodoo_lfb.sv`, `voodoo_texture.sv`, `voodoo_ncc.sv`, `voodoo_float.sv` | pixel formats, texel addresses, NCC tables, number conversion |

In builds with the whole core (`G3D=1`), the Voodoo and the core's own interface ([`g3d_device.sv`](../g3d/g3d_device.sv)) share the core by turns. It is reset in between, so a program that uses the core directly has to set its registers again after the Voodoo has drawn.

## What differs from the card

- Not there: the alpha planes and dither subtraction, the blend factor "colour before fog" together with fog, multi-base textures, big-endian register access, and table fog on pixels written by the CPU. The statistics registers read 0.
- Approximate: rotating stipple is a fixed pattern, and level-of-detail dither is its average.
- The level of detail is worked out for each 2×2 pixels.
- Colours can be a step off, as the core multiplies a little differently. The texture filter has 8 bits of fraction.

## Speed

Measured on the board at 640×480 with [`tools/g3dstat.py`](../../../tools/g3dstat.py), which reads the core's [counters](../g3d/README.md#counters) while a game runs:

| | Pictures/s | Core busy | The card has nothing to do | Waits for the retrace |
| --- | ---: | ---: | ---: | ---: |
| Descent II, flying through level 1 | 60 | 6-8 % | 0-5 % | 87-94 % |
| Descent II, its demo (a fight with a boss) | 8-12 | 5-6 % | 83-85 % | 7-10 % |
| Tomb Raider, running through the first level (700 triangles a picture) | 30 | 37 % | 38 % | 23 % |
| Tomb Raider, its demo (900-1,100 triangles a picture) | 19-24 | 29-33 % | 47-51 % | 18-19 % |

The first is limited by the display and the third by the game itself, which does not go beyond 30. In the two demos the 486 is the slower one: it spends about 80 % of the time on work in its own cache. Its writes to the card never had to wait.

## Tests

`make -C sim test` plays generated traces through all of `g3d_device` and through `voodoo.sv` with the core's model. The pictures and what the CPU reads back must be the same, byte for byte, also while the core is shared and while the CPU pauses.

`make -C sim compare` compares with 86Box, whose Voodoo code runs as a program of its own ([`sim/reference`](sim/reference/Makefile)). That program also records traces from 3dfx's Glide, including its detection of the card. The makefile takes the path to Glide's source, which is not part of this repository. In the pictures of these programs, 0 to 1.3 % of the pixels are more than two steps of colour off, nearly all of them on the lines where one mipmap level changes to the next.
