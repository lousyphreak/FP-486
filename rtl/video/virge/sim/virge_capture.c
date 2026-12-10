// Bus capture for 86Box's S3 ViRGE (included into vid_s3_virge.c by
// sim/virge_capture_patch.py, just before s3_virge_init()).
//
// From a chosen frame on, every access the card answers on the bus goes
// into a trace, in bus order: PCI configuration, I/O ports, the VGA window,
// the linear window and both MMIO windows, writes and reads (with the value
// read). A frame record marks each picture 86Box finishes, and chosen
// pictures are saved alongside. sim/virge_tb.cpp's replay test plays the
// trace into the core.
//
// The trace starts from a snapshot taken with the engine idle: video memory
// as it is, and register writes that put the card in its state. The VGA,
// sequencer, CRTC (with the S3 extensions) and DAC values come from 86Box's
// registers. The MMIO registers (streams, MPC, status, S3d) and PCI
// configuration are what software last wrote there, kept from power-on:
// that is what the core holds, except the 2D coordinates and counts a
// command leaves behind, which software sets again before each command.
// CMD_SET goes in as a NOP first, so no register write launches anything,
// and its last value only when that has AE set (with AE clear, writing it
// would launch the command).
//
// Environment:
//   VIRGE_CAPTURE        trace file (no capture without it)
//   VIRGE_CAPTURE_VRAM   video memory at the snapshot
//   VIRGE_CAPTURE_FRAMES pictures file: per picture, a 16-byte header
//                        (magic "VCF1", frame, width, height) and
//                        width x height pixels of 0x00RRGGBB
//   VIRGE_CAPTURE_CTL    control file, read at every picture: "from every
//                        to". The snapshot is taken at frame from (or the
//                        first frame after it with the engine idle), the
//                        pictures from there to to-1 that are a multiple of
//                        every past it are saved, and the trace closes at
//                        frame to.
//   VIRGE_CAPTURE_POWER_ON  when set, the trace starts at the card's first
//                        bus access after power-on instead, with no
//                        snapshot writes: the card is in its reset state,
//                        as the core is after reset (from is ignored).
//
// Trace records are 12 bytes, little endian: type (memory, I/O,
// configuration or MMIO, write or read; or frame), size (1, 2 or 4),
// count (the same access repeated, as when a driver polls a register),
// address, data. A frame record has the frame number as address, width and
// height as data, and size 1 when its picture was saved.

#define VCAP_MEM_W  1
#define VCAP_MEM_R  2
#define VCAP_IO_W   3
#define VCAP_IO_R   4
#define VCAP_CFG_W  5
#define VCAP_CFG_R  6
#define VCAP_FRAME  7
#define VCAP_MMIO_W 8
#define VCAP_MMIO_R 9

typedef struct {
    uint8_t  type, size;
    uint16_t count;
    uint32_t addr, data;
} vcap_rec_t;

static FILE      *vcap_file, *vcap_frames;
static int        vcap_armed, vcap_done;
static vcap_rec_t vcap_last;
static uint64_t   vcap_frame, vcap_snap_frame;
static virge_t   *vcap_virge;
// What software last wrote: MMIO offsets 0-FFFFh by byte, PCI
// configuration, and CMD_SET at any of its five addresses.
static uint8_t  vcap_mmio[0x10000], vcap_mmio_set[0x10000];
static uint8_t  vcap_cfg[256], vcap_cfg_set[256];
static uint32_t vcap_cmd_set;

static void
vcap_flush_last(void)
{
    if (vcap_last.count) {
        fwrite(&vcap_last, sizeof(vcap_last), 1, vcap_file);
        vcap_last.count = 0;
    }
}

static void
vcap_close(void)
{
    if (!vcap_file)
        return;
    vcap_flush_last();
    fclose(vcap_file);
    vcap_file = NULL;
    if (vcap_frames)
        fclose(vcap_frames);
    vcap_frames = NULL;
    vcap_done   = 1;
}

static void vcap_power_on(void);

// Set while 86Box's automation reads the screen for itself (wait text).
int virge_capture_paused;

static void
vcap(int type, int size, uint32_t addr, uint32_t data)
{
    if (virge_capture_paused)
        return;
    if (!vcap_file)
        vcap_power_on();
    if (!vcap_file)
        return;
    if (vcap_last.count && vcap_last.type == type && vcap_last.size == size && vcap_last.addr == addr &&
        vcap_last.data == data && vcap_last.count < 0xffff) {
        vcap_last.count++;
        return;
    }
    vcap_flush_last();
    vcap_last.type  = type;
    vcap_last.size  = size;
    vcap_last.count = 1;
    vcap_last.addr  = addr;
    vcap_last.data  = data;
}

static void
vcap_shadow_mmio(uint32_t addr, int size, uint32_t val)
{
    for (int i = 0; i < size; i++) {
        uint16_t off      = (uint16_t) (addr + i);
        vcap_mmio[off]     = (uint8_t) (val >> (8 * i));
        vcap_mmio_set[off] = 1;
    }
    uint16_t off = addr & 0xfffc;
    if (off == 0xa500 || off == 0xa900 || off == 0xad00 || off == 0xb100 || off == 0xb500)
        vcap_cmd_set = vcap_mmio[off] | vcap_mmio[off + 1] << 8 | vcap_mmio[off + 2] << 16 |
                       (uint32_t) vcap_mmio[off + 3] << 24;
}

static void
vcap_out(uint16_t port, uint8_t val)
{
    vcap(VCAP_IO_W, 1, port, val);
}

// The snapshot: video memory, and the writes that restore the registers.
static void
vcap_snapshot(void)
{
    virge_t *v = vcap_virge;
    svga_t  *svga = &v->svga;
    const char *fn;

    // Let the engine finish what is queued.
    do
        s3_virge_wait_fifo_idle(v);
    while (s3d_engine_busy(v));

    if ((fn = getenv("VIRGE_CAPTURE_VRAM"))) {
        FILE *f = fopen(fn, "wb");
        if (f) {
            fwrite(svga->vram, 1, (size_t) v->memory_size << 20, f);
            fclose(f);
        }
    }
    vcap_file = fopen(getenv("VIRGE_CAPTURE"), "wb");
    if (!vcap_file)
        return;
    setvbuf(vcap_file, NULL, _IOFBF, 1 << 22);
    if ((fn = getenv("VIRGE_CAPTURE_FRAMES")))
        vcap_frames = fopen(fn, "wb");

    // PCI configuration, the command register last.
    for (int r = 0; r < 256; r++)
        if (vcap_cfg_set[r] && r != 4 && r != 5)
            vcap(VCAP_CFG_W, 1, r, vcap_cfg[r]);
    for (int r = 4; r < 6; r++)
        if (vcap_cfg_set[r])
            vcap(VCAP_CFG_W, 1, r, vcap_cfg[r]);

    uint16_t crtc = (svga->miscout & 1) ? 0x3d4 : 0x3b4;
    // The VGA subsystem enable (3C3h bit 0), which the BIOS sets at POST
    // and 86Box does not keep.
    vcap_out(0x3c3, 0x01);
    vcap_out(0x3c2, svga->miscout);
    // Unlocked while the registers go in.
    vcap_out(0x3c4, 0x08), vcap_out(0x3c5, 0x06);
    vcap_out(crtc, 0x38), vcap_out(crtc + 1, 0x48);
    vcap_out(crtc, 0x39), vcap_out(crtc + 1, 0xa5);
    vcap_out(crtc, 0x11), vcap_out(crtc + 1, svga->crtc[0x11] & 0x7f);
    vcap_out(crtc, 0x33), vcap_out(crtc + 1, 0x00);
    vcap_out(crtc, 0x35), vcap_out(crtc + 1, svga->crtc[0x35] & 0x0f);
    for (int r = 0; r <= 0x1c; r++)
        if (r <= 4 || (r >= 9 && r != 0x08))
            vcap_out(0x3c4, r), vcap_out(0x3c5, svga->seqregs[r]);
    for (int r = 0; r <= 0xff; r++) {
        if (r == 0x11 || r == 0x33 || r == 0x35 || r == 0x38 || r == 0x39 || r == 0x45 || r == 0x4a ||
            r == 0x4b || (r >= 0x2d && r <= 0x30))
            continue;
        vcap_out(crtc, r), vcap_out(crtc + 1, svga->crtc[r]);
    }
    for (int r = 0; r <= 8; r++)
        vcap_out(0x3ce, r), vcap_out(0x3cf, svga->gdcreg[r]);
    vcap(VCAP_IO_R, 1, crtc + 6, 0);
    for (int r = 0; r <= 0x14; r++)
        vcap_out(0x3c0, r), vcap_out(0x3c0, svga->attrregs[r]);
    vcap_out(0x3c0, 0x20);
    vcap_out(0x3c6, svga->dac_mask);
    vcap_out(0x3c8, 0);
    for (int i = 0; i < 256; i++) {
        vcap_out(0x3c9, svga->vgapal[i].r);
        vcap_out(0x3c9, svga->vgapal[i].g);
        vcap_out(0x3c9, svga->vgapal[i].b);
    }

    // MMIO registers, through the new MMIO window (enabled meanwhile).
    uint32_t base = (vcap_cfg[0x13] << 24 & 0xfc000000) + 0x1000000;
    vcap_out(crtc, 0x53), vcap_out(crtc + 1, svga->crtc[0x53] | 0x08);
    vcap(VCAP_MMIO_W, 4, base + 0xa500, 0x78000000);
    for (uint32_t off = 0x8000; off < 0x10000; off += 4) {
        int any = vcap_mmio_set[off] | vcap_mmio_set[off + 1] | vcap_mmio_set[off + 2] | vcap_mmio_set[off + 3];
        if (!any || (off >= 0x8000 && off < 0x8100) || (off >= 0x83b0 && off < 0x83e0) || off >= 0xff00)
            continue;
        if (off == 0xa500 || off == 0xa900 || off == 0xad00 || off == 0xb100 || off == 0xb500)
            continue;
        vcap(VCAP_MMIO_W, 4, base + off,
             vcap_mmio[off] | vcap_mmio[off + 1] << 8 | vcap_mmio[off + 2] << 16 | (uint32_t) vcap_mmio[off + 3] << 24);
    }
    if (vcap_cmd_set & 1)
        vcap(VCAP_MMIO_W, 4, base + 0xa500, vcap_cmd_set);
    vcap_out(crtc, 0x53), vcap_out(crtc + 1, svga->crtc[0x53]);

    // The locks as software left them.
    vcap_out(crtc, 0x35), vcap_out(crtc + 1, svga->crtc[0x35]);
    vcap_out(crtc, 0x33), vcap_out(crtc + 1, svga->crtc[0x33]);
    vcap_out(crtc, 0x11), vcap_out(crtc + 1, svga->crtc[0x11]);
    vcap_out(crtc, 0x39), vcap_out(crtc + 1, svga->crtc[0x39]);
    vcap_out(crtc, 0x38), vcap_out(crtc + 1, svga->crtc[0x38]);
    vcap_out(0x3c4, 0x08), vcap_out(0x3c5, svga->seqregs[0x08]);
    vcap_out(crtc, svga->crtcreg);
    vcap_out(0x3c4, svga->seqaddr);
    vcap_out(0x3ce, svga->gdcaddr);
    vcap_armed      = 1;
    vcap_snap_frame = vcap_frame;
}

// The power-on start: video memory as it is, and no register writes.
static void
vcap_power_on(void)
{
    const char *fn;

    if (vcap_armed || vcap_done || !vcap_virge || !getenv("VIRGE_CAPTURE_POWER_ON") || !getenv("VIRGE_CAPTURE"))
        return;
    vcap_armed      = 1;
    vcap_snap_frame = vcap_frame;
    if ((fn = getenv("VIRGE_CAPTURE_VRAM"))) {
        FILE *f = fopen(fn, "wb");
        if (f) {
            fwrite(vcap_virge->svga.vram, 1, (size_t) vcap_virge->memory_size << 20, f);
            fclose(f);
        }
    }
    vcap_file = fopen(getenv("VIRGE_CAPTURE"), "wb");
    if (!vcap_file)
        return;
    setvbuf(vcap_file, NULL, _IOFBF, 1 << 22);
    if ((fn = getenv("VIRGE_CAPTURE_FRAMES")))
        vcap_frames = fopen(fn, "wb");
}

// A picture 86Box finished, from video_blit_memtoscreen_monitor().
void
virge_capture_frame(int x, int y, int w, int h, int monitor_index)
{
    uint64_t from = 0, every = 0, to = 0;
    int      save = 0;

    if (monitor_index != 0 || w <= 0 || h <= 0 || !getenv("VIRGE_CAPTURE") || vcap_done || !vcap_virge)
        return;
    const char *ctl = getenv("VIRGE_CAPTURE_CTL");
    if (ctl) {
        FILE *f = fopen(ctl, "r");
        if (f) {
            unsigned long long a, b, c;
            if (fscanf(f, "%llu %llu %llu", &a, &b, &c) == 3) {
                from  = a;
                every = b;
                to    = c;
            }
            fclose(f);
        }
    }
    if (!vcap_armed && to && vcap_frame >= from)
        vcap_snapshot();
    if (!vcap_armed) {
        vcap_frame++;
        return;
    }
    bitmap_t *target = monitors[0].target_buffer;
    save = vcap_frames && target && every && (vcap_frame - vcap_snap_frame) % every == 0 && x >= 0 && y >= 0 &&
           x + w <= target->w && y + h <= target->h;
    vcap(VCAP_FRAME, save, (uint32_t) vcap_frame, (uint32_t) w | (uint32_t) h << 16);
    if (save) {
        uint32_t hdr[4] = { 0x31464356, (uint32_t) vcap_frame, (uint32_t) w, (uint32_t) h };
        fwrite(hdr, sizeof(hdr), 1, vcap_frames);
        for (int row = 0; row < h; row++)
            fwrite(&target->line[y + row][x], sizeof(uint32_t), w, vcap_frames);
    }
    vcap_frame++;
    if (to && vcap_frame >= to)
        vcap_close();
}

// The VGA window (A0000-BFFFF), through svga's handlers.
static uint8_t
vcap_vga_read(uint32_t addr, void *priv)
{
    uint8_t v = svga_read(addr, priv);
    vcap(VCAP_MEM_R, 1, addr, v);
    return v;
}
static uint16_t
vcap_vga_readw(uint32_t addr, void *priv)
{
    uint16_t v = svga_readw(addr, priv);
    vcap(VCAP_MEM_R, 2, addr, v);
    return v;
}
static uint32_t
vcap_vga_readl(uint32_t addr, void *priv)
{
    uint32_t v = svga_readl(addr, priv);
    vcap(VCAP_MEM_R, 4, addr, v);
    return v;
}
static void
vcap_vga_write(uint32_t addr, uint8_t val, void *priv)
{
    vcap(VCAP_MEM_W, 1, addr, val);
    svga_write(addr, val, priv);
}
static void
vcap_vga_writew(uint32_t addr, uint16_t val, void *priv)
{
    vcap(VCAP_MEM_W, 2, addr, val);
    svga_writew(addr, val, priv);
}
static void
vcap_vga_writel(uint32_t addr, uint32_t val, void *priv)
{
    vcap(VCAP_MEM_W, 4, addr, val);
    svga_writel(addr, val, priv);
}

// The linear window.
static uint8_t
vcap_lin_read(uint32_t addr, void *priv)
{
    uint8_t v = svga_read_linear(addr, priv);
    vcap(VCAP_MEM_R, 1, addr, v);
    return v;
}
static uint16_t
vcap_lin_readw(uint32_t addr, void *priv)
{
    uint16_t v = svga_readw_linear(addr, priv);
    vcap(VCAP_MEM_R, 2, addr, v);
    return v;
}
static uint32_t
vcap_lin_readl(uint32_t addr, void *priv)
{
    uint32_t v = svga_readl_linear(addr, priv);
    vcap(VCAP_MEM_R, 4, addr, v);
    return v;
}
static void
vcap_lin_write(uint32_t addr, uint8_t val, void *priv)
{
    vcap(VCAP_MEM_W, 1, addr, val);
    svga_write_linear(addr, val, priv);
}
static void
vcap_lin_writew(uint32_t addr, uint16_t val, void *priv)
{
    vcap(VCAP_MEM_W, 2, addr, val);
    svga_writew_linear(addr, val, priv);
}
static void
vcap_lin_writel(uint32_t addr, uint32_t val, void *priv)
{
    vcap(VCAP_MEM_W, 4, addr, val);
    svga_writel_linear(addr, val, priv);
}

// The MMIO windows (A0000 and BAR0 + 16 MiB).
static uint8_t
vcap_mmio_read(uint32_t addr, void *priv)
{
    uint8_t v = s3_virge_mmio_read(addr, priv);
    vcap(VCAP_MMIO_R, 1, addr, v);
    return v;
}
static uint16_t
vcap_mmio_readw(uint32_t addr, void *priv)
{
    uint16_t v = s3_virge_mmio_read_w(addr, priv);
    vcap(VCAP_MMIO_R, 2, addr, v);
    return v;
}
static uint32_t
vcap_mmio_readl(uint32_t addr, void *priv)
{
    uint32_t v = s3_virge_mmio_read_l(addr, priv);
    vcap(VCAP_MMIO_R, 4, addr, v);
    return v;
}
static void
vcap_mmio_write(uint32_t addr, uint8_t val, void *priv)
{
    vcap_shadow_mmio(addr, 1, val);
    vcap(VCAP_MMIO_W, 1, addr, val);
    s3_virge_mmio_write(addr, val, priv);
}
static void
vcap_mmio_writew(uint32_t addr, uint16_t val, void *priv)
{
    vcap_shadow_mmio(addr, 2, val);
    vcap(VCAP_MMIO_W, 2, addr, val);
    s3_virge_mmio_write_w(addr, val, priv);
}
static void
vcap_mmio_writel(uint32_t addr, uint32_t val, void *priv)
{
    vcap_shadow_mmio(addr, 4, val);
    vcap(VCAP_MMIO_W, 4, addr, val);
    s3_virge_mmio_write_l(addr, val, priv);
}
// (It takes a prefix of the run, the caller writes the rest one by one.)
static uint32_t
vcap_mmio_write_l_run(uint32_t addr, const uint32_t *src, uint32_t n, void *priv)
{
    uint32_t done = s3_virge_mmio_write_l_run(addr, src, n, priv);
    for (uint32_t i = 0; i < done; i++) {
        vcap_shadow_mmio(addr + 4 * i, 4, src[i]);
        vcap(VCAP_MMIO_W, 4, addr + 4 * i, src[i]);
    }
    return done;
}

// I/O ports.
static uint8_t
vcap_io_in(uint16_t addr, void *priv)
{
    uint8_t v = s3_virge_in(addr, priv);
    vcap(VCAP_IO_R, 1, addr, v);
    return v;
}
static void
vcap_io_out(uint16_t addr, uint8_t val, void *priv)
{
    vcap(VCAP_IO_W, 1, addr, val);
    s3_virge_out(addr, val, priv);
}

// PCI configuration.
static uint8_t
vcap_pci_read(int func, int addr, int len, void *priv)
{
    uint8_t v = s3_virge_pci_read(func, addr, len, priv);
    vcap(VCAP_CFG_R, 1, (uint32_t) addr, v);
    return v;
}
static void
vcap_pci_write(int func, int addr, int len, uint8_t val, void *priv)
{
    vcap_cfg[addr & 0xff]     = val;
    vcap_cfg_set[addr & 0xff] = 1;
    vcap(VCAP_CFG_W, 1, (uint32_t) addr, val);
    s3_virge_pci_write(func, addr, len, val, priv);
}
