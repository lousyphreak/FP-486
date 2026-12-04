// A minimal 86Box environment for vid_s3_virge.c and 86Box's generic SVGA
// core (vid_svga.c, vid_svga_render.c), the reference for the ViRGE/DX
// testbench. It uses 86Box's own headers at the pinned commit and provides
// just enough of the emulator around the card:
//   - memory mappings, I/O handlers and the PCI card hooks are recorded, and
//     the ref_* functions dispatch accesses through them as 86Box would. The
//     VGA aperture (svga->mapping) goes through svga_read*/svga_write*;
//     ref_mem_* report REF_VGA for it so the testbench can tell it apart;
//   - timers run only when the testbench calls ref_run_timers(), except the
//     CRTC's (svga_poll), which only ref_render_frame() drives;
//   - threads never run: the patched card drains its FIFO synchronously;
//   - the frame buffer (86Box's buffer32) is one 2048x2048 bitmap, as
//     video.c creates it; blits to the screen are dropped;
//   - 8514/A, XGA, the light pen and the memory viewer are absent.
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <stdlib.h>
#include <wchar.h>
#include <stdbool.h>
#include <stdatomic.h>

#include <86box/86box.h>
#include "cpu.h"
#include <86box/io.h>
#include <86box/timer.h>
#include <86box/dma.h>
#include <86box/mem.h>
#include <86box/pci.h>
#include <86box/rom.h>
#include <86box/device.h>
#include <86box/machine.h>
#include <86box/plat.h>
#include <86box/thread.h>
#include <86box/video.h>
#include <86box/i2c.h>
#include <86box/vid_ddc.h>
#include <86box/pit.h>
#include <86box/vid_xga.h>
#include <86box/vid_svga.h>
#include <86box/vid_svga_render.h>
#include <86box/vid_video_input.h>

#include "virge_ref.h"

double          cpuclock = 33333333.0;
cpu_state_t     cpu_state;
monitor_t       monitors[MONITORS_NUM];
int             monitor_index_global;
int             xga_active;
int             ibm8514_active;
uint32_t       *video_6to8;
uint32_t       *video_15to32;
uint32_t       *video_16to32;
dbcs_font_t    *fontdatksc5601;
dbcs_font_t    *fontdatksc5601_user;
// The 2-bit pair lookup of 86Box's EGA core; only the Headland and Tseng
// renderers use it, and the ViRGE selects neither.
uint8_t         edatlookup[4][4];
// 86Box's defaults: pixel and line doubling on, overscan not shown.
int             disable_doubling;
int             enable_overscan;
int             suppress_overscan;
double          isa_timing;
int             machine;
const machine_t machines[1];
uint64_t        TIMER_USEC;
uint64_t        VGACONST1;
uint64_t        VGACONST2;

extern const device_t s3_virge_dx_pci_device;

static void fail(const char *what)
{
    fprintf(stderr, "virge reference: %s\n", what);
    abort();
}

// ------------------------------------------------------------------ device
const char *device_get_config_bios(const char *name)
{
    (void) name;
    return "virge375_pci";
}

static const device_config_bios_t *find_bios(const device_t *dev, const char *internal_name)
{
    for (const device_config_t *c = dev->config; c && c->type != CONFIG_END; c++)
        for (const device_config_bios_t *b = c->bios; b->files_no; b++)
            if (!strcmp(b->internal_name, internal_name))
                return b;
    fail("BIOS entry not found");
    return NULL;
}

uint32_t device_get_bios_local(const device_t *dev, const char *internal_name)
{
    return find_bios(dev, internal_name)->local;
}

uint64_t device_get_bios_flags(const device_t *dev, const char *internal_name)
{
    return find_bios(dev, internal_name)->flags;
}

int device_get_config_int(const char *name)
{
    if (!strcmp(name, "memory"))
        return 4;
    if (!strcmp(name, "render_threads"))
        return 1;
    // 86Box's bilinear filtering, for the 3D cross-check.
    if (!strcmp(name, "bilinear"))
        return 1;
    return 0;
}

// ---------------------------------------------------------------- mappings
#define MAX_MAPPINGS 16
static mem_mapping_t *mappings[MAX_MAPPINGS];
static int            n_mappings;
static mem_mapping_t *vga_mapping;

void mem_mapping_add(mem_mapping_t *map, uint32_t base, uint32_t size,
                     uint8_t (*read_b)(uint32_t addr, void *priv),
                     uint16_t (*read_w)(uint32_t addr, void *priv),
                     uint32_t (*read_l)(uint32_t addr, void *priv),
                     void (*write_b)(uint32_t addr, uint8_t val, void *priv),
                     void (*write_w)(uint32_t addr, uint16_t val, void *priv),
                     void (*write_l)(uint32_t addr, uint32_t val, void *priv),
                     uint8_t *exec, uint32_t flags, void *priv)
{
    if (n_mappings == MAX_MAPPINGS)
        fail("too many mappings");
    map->base        = base;
    map->size        = size;
    map->read_b      = read_b;
    map->read_w      = read_w;
    map->read_l      = read_l;
    map->write_b     = write_b;
    map->write_w     = write_w;
    map->write_l     = write_l;
    map->write_l_run = NULL;
    map->exec        = exec;
    map->flags       = flags;
    map->priv        = priv;
    map->enable      = size != 0;
    mappings[n_mappings++] = map;
}

void mem_mapping_set_addr(mem_mapping_t *map, uint32_t base, uint32_t size)
{
    map->base   = base;
    map->size   = size;
    map->enable = 1;
}

void mem_mapping_disable(mem_mapping_t *map)
{
    map->enable = 0;
}

void mem_mapping_set_handler(mem_mapping_t *map,
                             uint8_t (*read_b)(uint32_t addr, void *priv),
                             uint16_t (*read_w)(uint32_t addr, void *priv),
                             uint32_t (*read_l)(uint32_t addr, void *priv),
                             void (*write_b)(uint32_t addr, uint8_t val, void *priv),
                             void (*write_w)(uint32_t addr, uint16_t val, void *priv),
                             void (*write_l)(uint32_t addr, uint32_t val, void *priv))
{
    map->read_b      = read_b;
    map->read_w      = read_w;
    map->read_l      = read_l;
    map->write_b     = write_b;
    map->write_w     = write_w;
    map->write_l     = write_l;
    map->write_l_run = NULL;
}

// The memory viewer is not part of the reference.
void mem_debug_add(uint8_t (*read_b)(uint32_t addr, void *priv),
                   void (*write_b)(uint32_t addr, uint8_t val, void *priv),
                   mem_debug_ptr_t debug_ptr)
{
    (void) read_b;
    (void) write_b;
    (void) debug_ptr;
}

void mem_mapping_set_write_l_run(mem_mapping_t *map,
                                 uint32_t (*write_l_run)(uint32_t addr, const uint32_t *src, uint32_t n, void *priv))
{
    map->write_l_run = write_l_run;
}

// The last enabled mapping added wins, as in 86Box's mapping table.
static mem_mapping_t *find_mapping(uint32_t addr)
{
    for (int i = n_mappings - 1; i >= 0; i--) {
        mem_mapping_t *m = mappings[i];
        if (m->enable && m->size && addr - m->base < m->size)
            return m;
    }
    return NULL;
}

int ref_mem_target(uint32_t addr)
{
    mem_mapping_t *m = find_mapping(addr);
    if (!m)
        return REF_UNMAPPED;
    return m == vga_mapping ? REF_VGA : REF_MAPPED;
}

int ref_mem_write(uint32_t addr, int size, uint32_t val)
{
    mem_mapping_t *m = find_mapping(addr);
    if (!m)
        return REF_UNMAPPED;
    if (size == 4 && m->write_l)
        m->write_l(addr, val, m->priv);
    else if (size == 2 && m->write_w)
        m->write_w(addr, (uint16_t) val, m->priv);
    else if (size == 1 && m->write_b)
        m->write_b(addr, (uint8_t) val, m->priv);
    else
        fail("write size without a handler");
    return m == vga_mapping ? REF_VGA : REF_MAPPED;
}

int ref_mem_read(uint32_t addr, int size, uint32_t *val)
{
    mem_mapping_t *m = find_mapping(addr);
    *val = size == 4 ? 0xffffffff : size == 2 ? 0xffff : 0xff;
    if (!m)
        return REF_UNMAPPED;
    if (size == 4 && m->read_l)
        *val = m->read_l(addr, m->priv);
    else if (size == 2 && m->read_w)
        *val = m->read_w(addr, m->priv);
    else if (size == 1 && m->read_b)
        *val = m->read_b(addr, m->priv);
    else
        fail("read size without a handler");
    return m == vga_mapping ? REF_VGA : REF_MAPPED;
}

// --------------------------------------------------------------------- ROM
static const char *rom_dir;

static uint8_t rom_read_b(uint32_t addr, void *priv)
{
    const rom_t *rom = (const rom_t *) priv;
    return rom->rom[addr & rom->mask];
}

static uint16_t rom_read_w(uint32_t addr, void *priv)
{
    return rom_read_b(addr, priv) | (rom_read_b(addr + 1, priv) << 8);
}

static uint32_t rom_read_l(uint32_t addr, void *priv)
{
    return rom_read_w(addr, priv) | ((uint32_t) rom_read_w(addr + 2, priv) << 16);
}

int rom_init(rom_t *rom, const char *fn, uint32_t address, int size, int mask, int off, uint32_t flags)
{
    char path[1024];
    rom->rom  = malloc(size);
    rom->sz   = size;
    rom->mask = mask;
    memset(rom->rom, 0xff, size);
    // 86Box names the image under roms/video/s3virge/; the testbench gives
    // the folder that holds it.
    const char *base = strrchr(fn, '/');
    snprintf(path, sizeof path, "%s/%s", rom_dir ? rom_dir : ".", base ? base + 1 : fn);
    FILE *f = fopen(path, "rb");
    if (f) {
        if (fseek(f, off, SEEK_SET) == 0 && fread(rom->rom, 1, size, f) == 0)
            fail("empty BIOS image");
        fclose(f);
    }
    mem_mapping_add(&rom->mapping, address, size, rom_read_b, rom_read_w, rom_read_l,
                    NULL, NULL, NULL, rom->rom, flags, rom);
    return f != NULL;
}

int rom_present(const char *fn)
{
    (void) fn;
    return 1;
}

void ref_set_rom_dir(const char *dir)
{
    rom_dir = dir;
}

// --------------------------------------------------------------------- I/O
static struct {
    uint8_t (*inb)(uint16_t port, void *priv);
    void (*outb)(uint16_t port, uint8_t val, void *priv);
    void *priv;
} io_table[0x10000];

void io_sethandler(uint16_t base, uint16_t size,
                   uint8_t (*inb)(uint16_t port, void *priv),
                   uint16_t (*inw)(uint16_t port, void *priv),
                   uint32_t (*inl)(uint16_t port, void *priv),
                   void (*outb)(uint16_t port, uint8_t val, void *priv),
                   void (*outw)(uint16_t port, uint16_t val, void *priv),
                   void (*outl)(uint16_t port, uint32_t val, void *priv),
                   void *priv)
{
    (void) inw;
    (void) inl;
    (void) outw;
    (void) outl;
    for (int p = base; p < base + size; p++) {
        io_table[p].inb  = inb;
        io_table[p].outb = outb;
        io_table[p].priv = priv;
    }
}

void io_removehandler(uint16_t base, uint16_t size,
                      uint8_t (*inb)(uint16_t port, void *priv),
                      uint16_t (*inw)(uint16_t port, void *priv),
                      uint32_t (*inl)(uint16_t port, void *priv),
                      void (*outb)(uint16_t port, uint8_t val, void *priv),
                      void (*outw)(uint16_t port, uint16_t val, void *priv),
                      void (*outl)(uint16_t port, uint32_t val, void *priv),
                      void *priv)
{
    (void) inw;
    (void) inl;
    (void) outw;
    (void) outl;
    for (int p = base; p < base + size; p++)
        if (io_table[p].priv == priv && io_table[p].inb == inb && io_table[p].outb == outb)
            memset(&io_table[p], 0, sizeof io_table[p]);
}

// Set while a port access runs, for the patched card's SR09 bit 7 check;
// MMIO register accesses reach the same handlers with it clear.
int tb_pio_access;

void ref_io_write(uint16_t port, uint8_t val)
{
    tb_pio_access = 1;
    if (io_table[port].outb)
        io_table[port].outb(port, val, io_table[port].priv);
    tb_pio_access = 0;
}

uint8_t ref_io_read(uint16_t port)
{
    tb_pio_access = 1;
    uint8_t ret = io_table[port].inb ? io_table[port].inb(port, io_table[port].priv) : 0xff;
    tb_pio_access = 0;
    return ret;
}

// --------------------------------------------------------------------- PCI
static uint8_t (*pci_read_fn)(int func, int addr, int len, void *priv);
static void (*pci_write_fn)(int func, int addr, int len, uint8_t val, void *priv);
static void *pci_priv;
static int   irq_level;

void pci_add_card(uint8_t add_type, uint8_t (*read)(int func, int addr, int len, void *priv),
                  void (*write)(int func, int addr, int len, uint8_t val, void *priv), void *priv, uint8_t *slot)
{
    (void) add_type;
    pci_read_fn  = read;
    pci_write_fn = write;
    pci_priv     = priv;
    *slot        = 0;
}

void pci_irq(uint8_t slot, uint8_t pci_int, int level, int set, uint8_t *irq_state)
{
    (void) slot;
    (void) pci_int;
    (void) level;
    irq_level = set;
    if (irq_state)
        *irq_state = set;
}

void ref_cfg_write(int addr, uint8_t val)
{
    pci_write_fn(0, addr, 1, val, pci_priv);
}

uint8_t ref_cfg_read(int addr)
{
    return pci_read_fn(0, addr, 1, pci_priv);
}

int ref_irq(void)
{
    return irq_level;
}

void dma_bm_read(uint32_t PhysAddress, uint8_t *DataRead, uint32_t TotalSize, int TransferSize)
{
    (void) PhysAddress;
    (void) TransferSize;
    memset(DataRead, 0xff, TotalSize);
}

// ------------------------------------------------------------------ timers
#define MAX_TIMERS 8
static pc_timer_t *timers[MAX_TIMERS];
static int         n_timers;

void timer_add(pc_timer_t *timer, void (*callback)(void *priv), void *priv, int start_timer)
{
    if (n_timers == MAX_TIMERS)
        fail("too many timers");
    timer->callback = callback;
    timer->priv     = priv;
    timer->flags    = start_timer ? TIMER_ENABLED : 0;
    timers[n_timers++] = timer;
}

void timer_disable(pc_timer_t *timer)
{
    timer->flags &= ~TIMER_ENABLED;
}

void timer_enable(pc_timer_t *timer)
{
    timer->flags |= TIMER_ENABLED;
}

void timer_on_auto(pc_timer_t *timer, double period)
{
    timer->period = period;
    timer->flags |= TIMER_ENABLED;
}

// Fire every enabled timer once, as if its period had passed. The CRTC
// (svga_poll) is left to ref_render_frame().
void ref_run_timers(void)
{
    int n = n_timers;
    for (int i = 0; i < n; i++)
        if ((timers[i]->flags & TIMER_ENABLED) && timers[i]->callback != svga_poll) {
            timers[i]->flags &= ~TIMER_ENABLED;
            timers[i]->callback(timers[i]->priv);
        }
}

// ----------------------------------------------------------------- machine
// No MCA bus: svga_in() adds its MCA wait states only there.
int machine_has_bus(int m, uintptr_t bus_flags)
{
    (void) m;
    (void) bus_flags;
    return 0;
}

// ----------------------------------------------------------------- threads
static int dummy_object;

thread_t *thread_create_named(void (*thread_func)(void *param), void *param, const char *name)
{
    (void) thread_func;
    (void) param;
    (void) name;
    return &dummy_object;
}

int thread_wait(thread_t *arg)
{
    (void) arg;
    return 0;
}

event_t *thread_create_event(void)
{
    return &dummy_object;
}

void thread_set_event(event_t *arg)
{
    (void) arg;
}

void thread_reset_event(event_t *arg)
{
    (void) arg;
}

int thread_wait_event(event_t *arg, int timeout)
{
    (void) arg;
    (void) timeout;
    return 0;
}

void thread_destroy_event(event_t *arg)
{
    (void) arg;
}

// ------------------------------------------------------------------- video
void video_inform_monitor(int type, const video_timings_t *ptr, int monitor_index)
{
    (void) type;
    (void) ptr;
    (void) monitor_index;
}

void video_force_resize_set_monitor(uint8_t res, int monitor_index)
{
    (void) res;
    (void) monitor_index;
}

uint8_t video_force_resize_get_monitor(int monitor_index)
{
    (void) monitor_index;
    return 0;
}

void set_screen_size_monitor(int x, int y, int monitor_index)
{
    (void) x;
    (void) y;
    (void) monitor_index;
}

// The blit thread: there is no screen; ref_render_frame() reads buffer32.
void video_wait_for_buffer_monitor(int monitor_index)
{
    (void) monitor_index;
}

void video_blit_memtoscreen_monitor(int x, int y, int w, int h, int monitor_index)
{
    (void) x;
    (void) y;
    (void) w;
    (void) h;
    (void) monitor_index;
}

void video_lightpen_hsync(void)
{
}

void video_lightpen_vsync(void)
{
}

void video_lightpen_check_trigger_strobe(int x_offset, int y, int x_offset_from_hsync, int firstline, double pix_clock,
                                         int monitor_used)
{
    (void) x_offset;
    (void) y;
    (void) x_offset_from_hsync;
    (void) firstline;
    (void) pix_clock;
    (void) monitor_used;
}

void video_clamp_vram(uint64_t bios_flags, int *vram)
{
    (void) bios_flags;
    (void) vram;
}

void *i2c_gpio_init(char *bus_name)
{
    (void) bus_name;
    return &dummy_object;
}

void i2c_gpio_close(void *dev_handle)
{
    (void) dev_handle;
}

void i2c_gpio_set(void *dev_handle, uint8_t scl, uint8_t sda)
{
    (void) dev_handle;
    (void) scl;
    (void) sda;
}

// Nothing on the bus pulls the lines low.
uint8_t i2c_gpio_get_scl(void *dev_handle)
{
    (void) dev_handle;
    return 1;
}

uint8_t i2c_gpio_get_sda(void *dev_handle)
{
    (void) dev_handle;
    return 1;
}

void *i2c_gpio_get_bus(void *dev_handle)
{
    (void) dev_handle;
    return NULL;
}

void *ddc_init(void *i2c)
{
    (void) i2c;
    return NULL;
}

void ddc_close(void *priv)
{
    (void) priv;
}

video_input_consumer_t *video_input_consumer_attach(video_input_notify_cb_t on_change, void *priv)
{
    (void) on_change;
    (void) priv;
    return NULL;
}

void video_input_consumer_detach(video_input_consumer_t *consumer)
{
    (void) consumer;
}

double video_input_field_period(bool pal)
{
    return pal ? 20000.0 : 16683.0;
}

void video_input_field_reset(video_input_field_t *field)
{
    (void) field;
}

bool video_input_field_next(video_input_field_t *field)
{
    (void) field;
    return false;
}

bool video_input_field_yuyv_line(const video_input_field_t *field, unsigned line, uint8_t *dst, unsigned width)
{
    (void) field;
    (void) line;
    (void) dst;
    (void) width;
    return false;
}

bool video_input_is_pal(void)
{
    return false;
}

// -------------------------------------------------------------------- SVGA
// The 16 bpp conversion the ViRGE installs (svga->conv_16to32). The TVP3026
// LUT mapping (svga->lut_map) is set only for the Trio3D/2X and later, so on
// the DX this is the plain conversion through video.c's tables.
uint32_t tvp3026_conv_16to32(svga_t *svga, uint16_t color, uint8_t bpp)
{
    if (svga->lut_map)
        fail("TVP3026 LUT mapping is not modelled");
    return bpp == 15 ? video_15to32[color] : video_16to32[color];
}

// 8514/A and XGA are absent: ibm8514_active and xga_active are 0 and the
// card leaves svga->dev8514 and svga->xga NULL, so vid_svga.c never calls
// these except for the XGA memory probes, which see nothing.
void ibm8514_set_poll(svga_t *svga)
{
    (void) svga;
    fail("8514/A poll");
}

void ibm8514_recalctimings(svga_t *svga)
{
    (void) svga;
    fail("8514/A timings");
}

void xga_set_poll(svga_t *svga)
{
    (void) svga;
    fail("XGA poll");
}

void xga_recalctimings(svga_t *svga)
{
    (void) svga;
    fail("XGA timings");
}

void xga_write_test(uint32_t addr, uint8_t val, void *priv)
{
    (void) addr;
    (void) val;
    (void) priv;
}

uint8_t xga_read_test(uint32_t addr, void *priv)
{
    (void) addr;
    (void) priv;
    return 0;
}

// The BT481 RAMDAC's renderers, which only svga_recalctimings() names.
void bt481_render_24bpp_lowres(svga_t *svga)
{
    (void) svga;
    fail("BT481 renderer");
}

void bt481_render_24bpp_highres(svga_t *svga)
{
    (void) svga;
    fail("BT481 renderer");
}

// --------------------------------------------------------------------- API
static void    *card;
static svga_t  *svga;
static bitmap_t frame;
static int      blink_phase = -1;

// video.c's calc_6to8, calc_15to32 and calc_16to32: a field of max + 1
// levels scaled to 0-255, truncated.
static uint32_t to8(int v, int max)
{
    return (uint32_t) (int) (((double) v / max) * 255.0);
}

// What 86Box's video and PIT set-up provide before a card is initialised.
static void env_video_init(void)
{
    static uint32_t t6to8[256], t15to32[65536], t16to32[65536];
    for (int c = 0; c < 256; c++)
        t6to8[c] = to8(c == 64 ? 63 : c & 0x3f, 63) & 0xff;
    for (int c = 0; c < 65536; c++) {
        int c15    = c & 0x7fff;
        t15to32[c] = to8(c15 & 31, 31) | to8((c15 >> 5) & 31, 31) << 8 | to8((c15 >> 10) & 31, 31) << 16 | 0xff000000;
        t16to32[c] = to8(c & 31, 31) | to8((c >> 5) & 63, 63) << 8 | to8((c >> 11) & 31, 31) << 16 | 0xff000000;
    }
    video_6to8   = t6to8;
    video_15to32 = t15to32;
    video_16to32 = t16to32;

    // pit.c: microseconds and the VGA's 25.175 and 28.322 MHz dot clocks in
    // 32.32 CPU cycles. They set the CRTC's timer periods, not the picture.
    TIMER_USEC = (uint64_t) ((cpuclock / 1000000.0) * (double) (1ULL << 32));
    VGACONST1  = (uint64_t) ((cpuclock / 25175000.0) * (double) (1ULL << 32));
    VGACONST2  = (uint64_t) ((cpuclock / 28322000.0) * (double) (1ULL << 32));

    // video_monitor_init(): the monitor's defaults and buffer32, 2048x2048.
    // The renderers write whole character clocks, so a line can overrun its
    // end by a few pixels; the last one has room for that.
    monitor_t *mon            = &monitors[monitor_index_global];
    mon->mon_xsize            = 640;
    mon->mon_ysize            = 480;
    mon->mon_changeframecount = 2;
    frame.w                   = 2048;
    frame.h                   = 2048;
    frame.dat                 = calloc((size_t) frame.w * frame.h + 4096, 4);
    for (int y = 0; y < frame.h; y++)
        frame.line[y] = &frame.dat[(size_t) y * frame.w];
    mon->target_buffer = &frame;
}

void ref_init(void)
{
    env_video_init();
    card = s3_virge_dx_pci_device.init(&s3_virge_dx_pci_device);
    if (!card)
        fail("init failed");
    svga        = svga_get_pri();
    vga_mapping = &svga->mapping;
}

uint8_t *ref_vram(void)
{
    return svga->vram;
}

void ref_set_blink_phase(int frames)
{
    blink_phase = frames < 0 ? -1 : frames;
}

// Steps svga_poll() until the vertical counter moves onto the value *target
// holds (read after each step: svga_poll may recalculate it). 86Box draws a
// line only if it thinks the video memory behind it changed; fullchange
// tells it everything did, which changes nothing else. *lines gets the
// displayed-line range as it stood before the last step, which is the step
// that ends the frame when the target is vertical sync start.
typedef struct {
    int first, last;
} lines_t;

static int poll_until(const int *target, lines_t *lines)
{
    for (int n = 0; n < (1 << 16); n++) {
        int vc = svga->vc;
        if (lines) {
            lines->first = svga->firstline;
            lines->last  = svga->lastline;
        }
        svga->fullchange = 2;
        svga_poll(svga);
        if (svga->vc != vc && svga->vc == *target)
            return 0;
    }
    return -1;
}

int ref_render_frame(uint32_t *rgb, int max_w, int max_h, int *w, int *h)
{
    lines_t seen = { 2000, 0 }, field;

    *w = *h = 0;
    svga_recalctimings(svga);

    // To the end of the displayed part of a frame, then on to its vertical
    // sync, where svga_poll reloads the start address and resets its line
    // bookkeeping. The blink counter steps at display end.
    if (poll_until(&svga->dispend, NULL))
        return 3;
    if (blink_phase >= 0) {
        svga->blink = (blink_phase - 1) & 0x7f;
        if (poll_until(&svga->dispend, NULL))
            return 3;
    }
    if (poll_until(&svga->vsyncstart, NULL))
        return 3;

    // One whole frame (both fields if interlaced), from the top to the next
    // vertical sync, drawn into buffer32.
    memset(frame.dat, 0, (size_t) frame.w * frame.h * 4);
    for (int f = 0; f < (svga->interlace ? 2 : 1); f++) {
        if (poll_until(&svga->vsyncstart, &field))
            return 3;
        if (field.first < seen.first)
            seen.first = field.first;
        if (field.last > seen.last)
            seen.last = field.last;
    }
    if (!(svga->crtc[0x17] & 0x80) || svga->dpms || seen.first == 2000 || seen.last < seen.first || svga->hdisp <= 0)
        return 2;

    // svga_do_render() draws displayed line n at buffer32 line n + y_add
    // (both doubled with vertical_linedbl), from column left_overscan less
    // the panning.
    int first = seen.first, rows = seen.last - seen.first + 1, y_add = svga->y_add;
    if (svga->vertical_linedbl) {
        first <<= 1;
        rows <<= 1;
        y_add <<= 1;
    }
    int x0 = svga->left_overscan, y0 = first + y_add;
    *w = svga->hdisp;
    *h = rows;
    if (*w > max_w || *h > max_h || x0 < 0 || y0 < 0 || x0 + *w > frame.w || y0 + *h > frame.h)
        return 1;
    for (int y = 0; y < *h; y++)
        for (int x = 0; x < *w; x++)
            rgb[(size_t) y * *w + x] = frame.line[y0 + y][x0 + x] & 0xffffff;
    return 0;
}
