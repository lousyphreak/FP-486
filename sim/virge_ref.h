// C interface to 86Box's S3 ViRGE/DX (vid_s3_virge.c) and its generic SVGA
// core (vid_svga.c, vid_svga_render.c), built with the stub environment in
// virge_ref_env.c. Accesses are dispatched through the I/O handlers, memory
// mappings and PCI callbacks the card registers, as in 86Box.
#pragma once
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// Where a memory access landed in the reference.
enum ref_target {
    REF_UNMAPPED = 0,   // no mapping: reads give all ones
    REF_MAPPED = 1,     // a mapping with handlers took it
    REF_VGA = 2,        // the VGA aperture (86Box's svga->mapping); the access
                        // went through 86Box's VGA memory logic
};

void ref_init(void);
void ref_set_rom_dir(const char *dir);
void ref_io_write(uint16_t port, uint8_t val);
uint8_t ref_io_read(uint16_t port);
int ref_mem_write(uint32_t addr, int size, uint32_t val);
int ref_mem_read(uint32_t addr, int size, uint32_t *val);
int ref_mem_target(uint32_t addr);
void ref_cfg_write(int addr, uint8_t val);
uint8_t ref_cfg_read(int addr);
uint8_t *ref_vram(void);
int ref_irq(void);
// Fires every enabled timer once, except the CRTC's (svga_poll), which runs
// only inside ref_render_frame().
void ref_run_timers(void);

// Renders one complete frame of the current mode with 86Box's svga_poll():
// timings are recalculated, the CRTC runs to the end of a displayed frame
// and the next frame is captured line by line, with everything 86Box draws
// into a line (the mode's renderer, the hardware cursor, the streams
// processor's overlay, panning, split screen, double scan).
//
// The picture is 86Box's active display area at its native size: hdisp
// pixels wide (after 86Box's own pixel doubling and halving rules, so mode
// 13h comes out 640 wide) by the number of displayed scan lines (vertical
// display end, so double-scanned 200-line modes come out 400 high).
// Pixels are 0x00RRGGBB, row-major, stride *w.
//
// Running the CRTC is real card activity: the vertical retrace interrupt
// and the vertical blank callbacks fire as on the card.
//
// Returns 0 on success, 1 if the picture is larger than max_w x max_h,
// 2 if nothing is displayed (no displayed lines, CR17 bit 7 clear, or
// DPMS), 3 if the CRTC never reached the end of a frame.
int ref_render_frame(uint32_t *rgb, int max_w, int max_h, int *w, int *h);

// Makes text blink and the text cursor deterministic. With frames >= 0
// every ref_render_frame() draws its frame with 86Box's blink counter
// (svga->blink, 7 bits, +1 per frame) equal to frames & 127, and the cursor
// as 86Box decided it at the end of the frame before (counter frames - 1).
// Attribute blink (and 4 bpp blink) shows the foreground when bit 4 of the
// counter is clear; with CR0B bits 6-5 = 00b the cursor shows when bit 4 of
// the counter before is set. A negative value (the default) lets the counter
// run on.
void ref_set_blink_phase(int frames);

#ifdef __cplusplus
}
#endif
