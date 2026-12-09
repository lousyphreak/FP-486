// Packed framebuffer modes for the QMTECH 486 board.
// SPDX-License-Identifier: LGPL-3.0-or-later

#include "biosvar.h"
#include "fw/qmtech486.h"
#include "qmtechvga.h"
#include "stdvga.h"
#include "string.h"
#include "vgabios.h"
#include "vgautil.h"
#include "x86.h"

#define FB_CONTROL 0x540
#define FB_SIZE    0x544
#define FB_PITCH   0x548
#define FB_START   0x54c
#define FB_BANK    0x550
#define FB_BLANK   4
#define BANK_SIZE  (64 * 1024)

struct qmtech_mode {
    u16 number;
    struct vgamode_s info;
};

#define MODE(id, w, h, bpp) \
    { id, { bpp == 8 ? MM_PACKED : MM_DIRECT, w, h, bpp, 8, 16, SEG_GRAPH } }

static struct qmtech_mode modes[] VAR16 = {
    MODE(0x100,  640, 400,  8),
    MODE(0x101,  640, 480,  8),
    MODE(0x103,  800, 600,  8),
    MODE(0x111,  640, 480, 16),
    MODE(0x114,  800, 600, 16),
    MODE(0x160,  960, 720,  8),
    MODE(0x161, 1280, 720,  8),
    MODE(0x162,  640, 400, 16),
    MODE(0x163,  960, 720, 16),
    MODE(0x164, 1280, 720, 16),
    MODE(0x165,  640, 400, 32),
    MODE(0x166,  640, 480, 32),
    MODE(0x167,  800, 600, 32),
    MODE(0x168,  960, 720, 32),
    MODE(0x169, 1280, 720, 32),
};

int
qmtech_vga_is_mode(struct vgamode_s *mode)
{
    for (int i = 0; i < ARRAY_SIZE(modes); i++)
        if (mode == &modes[i].info)
            return 1;
    return 0;
}

struct vgamode_s *
qmtech_vga_find_mode(int mode)
{
    for (int i = 0; i < ARRAY_SIZE(modes); i++)
        if (GET_GLOBAL(modes[i].number) == mode)
            return &modes[i].info;
    return stdvga_find_mode(mode);
}

// Only the VESA and OEM modes: the standard VGA modes stay out of the list,
// as on other VESA BIOSes. Warcraft II copies the list into a fixed buffer
// that a long list overruns.
void
qmtech_vga_list_modes(u16 seg, u16 *dest, u16 *last)
{
    for (int i = 0; i < ARRAY_SIZE(modes) && dest < last; i++, dest++)
        SET_FARVAR(seg, *dest, GET_GLOBAL(modes[i].number));
    SET_FARVAR(seg, *dest, 0xffff);
}

int
qmtech_vga_setup(void)
{
    int ret = stdvga_setup();
    if (ret)
        return ret;
    outl(0, FB_CONTROL);
    SET_VGA(VBE_total_memory, QMTECH_VBE_FB_SIZE);
    SET_VGA(VBE_framebuffer, QMTECH_VBE_FB_BASE);
    SET_VGA(VBE_win_granularity, BANK_SIZE / 1024);
    return 0;
}

int
qmtech_vga_set_mode(struct vgamode_s *mode, int flags)
{
    if (!qmtech_vga_is_mode(mode)) {
        if (flags & MF_LINEARFB)
            return 1;
        outl(0, FB_CONTROL);
        return stdvga_set_mode(mode, flags);
    }

    // Start from color VGA so the palette and Input Status 1 ports are live.
    stdvga_set_mode(stdvga_find_mode(0x13), MF_NOPALETTE | MF_NOCLEARMEM);
    int bytes = GET_GLOBAL(mode->depth) / 8;
    int format = bytes == 4 ? 3 : bytes;
    u16 width = GET_GLOBAL(mode->width);
    u16 height = GET_GLOBAL(mode->height);
    outl(format | FB_BLANK, FB_CONTROL);
    outl((u32)height << 16 | width, FB_SIZE);
    outl(width * bytes, FB_PITCH);
    outl(0, FB_START);
    if (!(flags & MF_NOCLEARMEM)) {
        for (int bank = 0; bank < QMTECH_VBE_FB_SIZE / BANK_SIZE; bank++) {
            outl(bank, FB_BANK);
            memset16_far(SEG_GRAPH, 0, 0, BANK_SIZE);
        }
    }
    outl(0, FB_BANK);
    if (bytes == 1 && !(flags & MF_NOPALETTE))
        stdvga_set_packed_palette();
    outl(format, FB_CONTROL);
    return 0;
}

int
qmtech_vga_get_window(int window)
{
    return window == 0 ? (int)inl(FB_BANK) : -1;
}

int
qmtech_vga_set_window(int window, int bank)
{
    if (window || (u32)bank >= QMTECH_VBE_FB_SIZE / BANK_SIZE)
        return -1;
    outl(bank, FB_BANK);
    return 0;
}

int
qmtech_vga_get_pitch(void)
{
    return inl(FB_PITCH);
}

int
qmtech_vga_max_pitch(struct vgamode_s *mode)
{
    int bytes = GET_GLOBAL(mode->depth) / 8;
    return ALIGN_DOWN(QMTECH_VBE_FB_SIZE / GET_GLOBAL(mode->height), bytes);
}

static int
viewport_fits(struct vgamode_s *mode, int pitch, u32 start)
{
    int bytes = GET_GLOBAL(mode->depth) / 8;
    int row = GET_GLOBAL(mode->width) * bytes;
    int rows = GET_GLOBAL(mode->height);
    return start % bytes == 0 && start % pitch + row <= pitch &&
           start <= QMTECH_VBE_FB_SIZE - ((rows - 1) * pitch + row);
}

int
qmtech_vga_set_pitch(struct vgamode_s *mode, int pitch)
{
    int bytes = GET_GLOBAL(mode->depth) / 8;
    pitch = ALIGN(pitch, bytes);
    if (pitch < stdvga_minimum_linelength(mode) || pitch > qmtech_vga_max_pitch(mode)
        || !viewport_fits(mode, pitch, inl(FB_START)))
        return -1;
    outl(pitch, FB_PITCH);
    return 0;
}

int
qmtech_vga_get_start(void)
{
    return inl(FB_START);
}

int
qmtech_vga_set_start(struct vgamode_s *mode, int start)
{
    if (!viewport_fits(mode, inl(FB_PITCH), start))
        return -1;
    outl(start, FB_START);
    return 0;
}

int
qmtech_vga_save_restore(int cmd, u16 seg, void *data)
{
    int size = stdvga_save_restore(cmd, seg, data);
    if (!(cmd & SR_REGISTERS))
        return size;
    u32 *state = data + size;
    if (cmd & SR_SAVE)
        for (u16 port = FB_CONTROL; port <= FB_BANK; port += 4)
            SET_FARVAR(seg, state[(port - FB_CONTROL) / 4], inl(port));
    if (cmd & SR_RESTORE) {
        for (u16 port = FB_SIZE; port <= FB_BANK; port += 4)
            outl(GET_FARVAR(seg, state[(port - FB_CONTROL) / 4]), port);
        outl(GET_FARVAR(seg, *state), FB_CONTROL);
    }
    return size + (FB_BANK - FB_CONTROL) + sizeof(u32);
}
