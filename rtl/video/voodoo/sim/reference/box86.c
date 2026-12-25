// What is around 86Box's Voodoo: see box86.h
#include <stdlib.h>
#include <86box/vid_voodoo_common.h>
#include <86box/vid_voodoo_display.h>
#include "box86.h"
// Its queue, to run it without its thread
#include "vid_voodoo_fifo.c"

extern const device_t voodoo_device;
void voodoo_triangle(voodoo_t *, voodoo_params_t *, int);
static voodoo_t *card;
static int frame_mb, texture_mb, texture_units;
static uint8_t (*pci_read)(int, int, int, void *);
static void (*pci_write)(int, int, int, uint8_t, void *);
static uint16_t (*read16)(uint32_t, void *);
static uint32_t (*read32)(uint32_t, void *);
static void (*write16)(uint32_t, uint16_t, void *);
static void (*write32)(uint32_t, uint32_t, void *);
static monitor_t monitor;

int cycles, pci_nonburst_time = 1, pci_burst_time = 1;
uint64_t tsc;
double cpuclock = 100e6;
monitor_t *video_monitor_pending;

void fatal(const char *format, ...) {
    va_list list;
    va_start(list, format);
    vfprintf(stderr, format, list);
    exit(1);
}
void pclog_ex(const char *format, va_list list) { vfprintf(stderr, format, list); }
void pclog(const char *format, ...) {}
uint64_t plat_timer_read(void) { return 0; }

int device_get_config_int(const char *name) {
    if (!strcmp(name, "framebuffer_memory")) return frame_mb;
    if (!strcmp(name, "texture_memory")) return texture_mb;
    if (!strcmp(name, "bilinear") || !strcmp(name, "dithersub") || !strcmp(name, "render_threads")) return 1;
    return 0;                              // no SLI, no filter at the video output
}
const char *device_get_config_bios(const char *name) { return name; }
uint32_t device_get_bios_local(const device_t *device, const char *name) { return texture_units == 2 ? VOODOO_SB50 : VOODOO_1; }
uint64_t device_get_bios_flags(const device_t *device, const char *name) { return 0; }
void video_clamp_vram(uint64_t flags, int *size) {}
void pci_add_card(int type, uint8_t (*read)(int, int, int, void *), void (*write)(int, int, int, uint8_t, void *), void *priv, uint8_t *slot) {
    pci_read = read;
    pci_write = write;
}
void mem_mapping_add(mem_mapping_t *mapping, uint32_t base, uint32_t size, void *rb, uint16_t (*rw)(uint32_t, void *), uint32_t (*rl)(uint32_t, void *),
                     void *wb, void (*ww)(uint32_t, uint16_t, void *), void (*wl)(uint32_t, uint32_t, void *), void *exec, int flags, void *priv) {
    if (read32) return;                    // the second one is for two cards
    read16 = rw;
    read32 = rl;
    write16 = ww;
    write32 = wl;
}
void mem_mapping_disable(mem_mapping_t *mapping) {}
void mem_mapping_set_addr(mem_mapping_t *mapping, uint32_t base, uint32_t size) {}
uint32_t mem_readl_phys(uint32_t address) { return 0; }

// Time passes only while somebody waits: see line()
void timer_add(pc_timer_t *timer, void (*callback)(void *), void *priv, int start) {}
void timer_disable(pc_timer_t *timer) {}
int timer_is_enabled(pc_timer_t *timer) { return 0; }
void timer_set_delay_u64(pc_timer_t *timer, uint64_t delay) {}
void timer_advance_u64(pc_timer_t *timer, uint64_t delay) {}
uint64_t timer_get_ts_int(pc_timer_t *timer) { return 0; }

// The video output goes on by one line.
static void line(void) { voodoo_callback(card); }

event_t *thread_create_event(void) { return malloc(1); }
void thread_destroy_event(event_t *event) { free(event); }
void thread_set_event(event_t *event) {
    static int busy;
    if (!card || event != card->wake_render_thread[0] || busy) return;
    busy = 1;                              // the renderer draws all it has got
    while (card->params_read_idx[0] != card->params_write_idx) {
        voodoo_triangle(card, &card->params_buffer[card->params_read_idx[0] & PARAM_MASK], 0);
        card->params_read_idx[0]++;
    }
    busy = 0;
}
void thread_reset_event(event_t *event) {}
int thread_wait_event(event_t *event, int timeout) {
    if (card && event == card->wake_fifo_thread) line();        // for a swap
    return 0;
}
mutex_t *thread_create_mutex(void) { return malloc(1); }
void thread_close_mutex(mutex_t *mutex) { free(mutex); }
int thread_wait_mutex(mutex_t *mutex) { return 1; }
int thread_release_mutex(mutex_t *mutex) { return 1; }
thread_t *thread_create(void (*thread)(void *), void *param) { return NULL; }
int thread_wait(thread_t *thread) { return 0; }

svga_t *svga_get_pri(void) { return NULL; }
void svga_set_override(svga_t *svga, int value) {}
void svga_recalctimings(svga_t *svga) {}
void svga_doblit(int width, int height, svga_t *svga) {}
void video_set_override(int value) {}
void video_wait_for_buffer_monitor(monitor_t *which) {}
void video_blit_memtoscreen_monitor(int x, int y, int width, int height, monitor_t *which) {}
int video_force_resize_get_monitor(monitor_t *which) { return 0; }
void video_force_resize_set_monitor(int value, monitor_t *which) {}
void set_screen_size_monitor(int width, int height, monitor_t *which) {}
void voodoo_generate_vb_filters(voodoo_t *voodoo, int r, int g) {}
// The later chips are not here.
void voodoo_2d_reg_writel(voodoo_t *voodoo, uint32_t address, uint32_t data) {}
void banshee_set_overlay_addr(void *priv, uint32_t address) {}
void banshee_cmd_write(void *priv, uint32_t address, uint32_t data) {}

void box_open(int frame, int texture, int units) {
    frame_mb = frame;
    texture_mb = texture;
    texture_units = units;
    monitor.target_buffer = calloc(1, sizeof(bitmap_t));
    video_monitor_pending = &monitor;
    voodoo_lod_table_init();
    card = ((voodoo_set_t *) voodoo_device.init(&voodoo_device))->voodoos[0];
}
// All that is queued. A swap at the retrace waits for it.
static void run(void) { voodoo_fifo_run(card); }
void box_write32(uint32_t address, uint32_t data) { write32(address, data, card); run(); }
void box_write16(uint32_t address, uint16_t data) { write16(address, data, card); run(); }
uint32_t box_read32(uint32_t address) {
    uint32_t reg = address & 0xc003fc;
    if (reg == SST_status || reg == SST_vRetrace || reg == SST_hvRetrace) line();         // somebody may be waiting for the retrace
    return read32(address, card);
}
uint16_t box_read16(uint32_t address) { return read16(address, card); }
void box_config(uint32_t data) {
    for (int i = 0; i < 4; i++) pci_write(0, 0x40 + i, 1, data >> (8 * i), card);
}
uint32_t box_config_read(uint32_t address) {
    uint32_t data = 0;
    for (int i = 0; i < 4; i++) data |= (uint32_t) pci_read(0, (address & ~3) + i, 1, card) << (8 * i);
    return data;
}
void box_retrace(void) {
    int before;
    do {
        before = card->v_retrace;
        line();
    } while (before || !card->v_retrace);
}
const uint16_t *box_buffer(int which, uint32_t *width, uint32_t *height) {
    static uint16_t out[2048 * 2048];
    uint32_t w = card->h_disp > 0 ? card->h_disp : 640, h = card->v_disp > 0 ? card->v_disp : 480;
    uint32_t base = which == 0 ? card->params.front_offset : which == 1 ? card->back_offset : card->params.aux_offset;
    for (uint32_t y = 0; y < h; y++)
        for (uint32_t x = 0; x < w; x++)
            out[y * w + x] = *(uint16_t *) &card->fb_mem[(base + y * card->row_width + x * 2) & card->fb_mask];
    *width = w;
    *height = h;
    return out;
}
const uint32_t *box_screen(uint32_t *width, uint32_t *height) {
    box_retrace();
    box_retrace();
    *width = card->h_disp;
    *height = card->v_disp;
    return monitor.target_buffer->line[0];
}
