// What 86Box's Voodoo sources need of the rest of 86Box: all its headers except
// the Voodoo's own are links to this file.
// There are no threads: setting an event runs what the thread would have done
// (box86.cpp), so that every run gives the same result.
#ifndef SHIM_H
#define SHIM_H
#include <assert.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

#define UNUSED(x) x
#define ATOMIC_INT int
#define ATOMIC_UINT unsigned int
#define ATOMIC_INC(x) ((x)++)
#define MIN(a, b) ((a) < (b) ? (a) : (b))
#define MAX(a, b) ((a) > (b) ? (a) : (b))
#define ABS(x) ((x) > 0 ? (x) : -(x))
#define LIKELY(x) (x)
#define UNLIKELY(x) (x)
#define bswap32 __builtin_bswap32
#define fallthrough do {} while (0)

typedef struct { void (*callback)(void *); void *priv; } pc_timer_t;
typedef struct { int unused; } mem_mapping_t;
typedef void thread_t;
typedef void event_t;
typedef void mutex_t;
typedef struct { uint32_t line[2100][2100]; } bitmap_t;
typedef struct monitor_t {
    int mon_overscan_x, mon_overscan_y, mon_xsize, mon_ysize, mon_renderedframes;
    bitmap_t *target_buffer;
} monitor_t;
typedef struct svga_t { monitor_t *monitor; int override; } svga_t;
typedef struct { const char *description; int value; } device_config_selection_t;
typedef struct { int32_t min, max, step; } device_config_spinner_t;
typedef struct {
    const char *name, *internal_name;
    int bios_type, files_no;
    uint32_t local, size;
    uint64_t flags;
    const char *files[1];
} device_config_bios_t;
typedef struct {
    const char *name, *description;
    int type;
    const char *default_string;
    int default_int;
    const char *file_filter;
    device_config_spinner_t spinner;
    device_config_selection_t selection[16];
    device_config_bios_t bios[16];
} device_config_t;
typedef struct device_t {
    const char *name, *internal_name;
    uint32_t flags, local;
    void *(*init)(const struct device_t *);
    void (*close)(void *);
    void (*reset)(void *);
    int (*available)(void);
    void (*speed_changed)(void *);
    void (*force_redraw)(void *);
    const device_config_t *config;
} device_t;
enum { CONFIG_END, CONFIG_SELECTION, CONFIG_BINARY, CONFIG_BIOS, CONFIG_HEX16, CONFIG_SPINNER };
enum { DEVICE_PCI = 1, PCI_ADD_NORMAL = 0, MEM_MAPPING_EXTERNAL = 0, FLAG_VRAM = 0 };
#define TIMER_USEC 1ULL
enum { BIOS_NORMAL, BIOS_LIMIT_MAX_MEMORY, BIOS_LIMIT_MIN_MEMORY };

#ifdef __cplusplus
extern "C" {
#endif
extern int cycles, pci_nonburst_time, pci_burst_time;
extern uint64_t tsc;
extern double cpuclock;
extern monitor_t *video_monitor_pending;
void fatal(const char *, ...);
void pclog(const char *, ...);
void pclog_ex(const char *, va_list);
uint64_t plat_timer_read(void);
int device_get_config_int(const char *);
const char *device_get_config_bios(const char *);
uint32_t device_get_bios_local(const device_t *, const char *);
uint64_t device_get_bios_flags(const device_t *, const char *);
void video_clamp_vram(uint64_t, int *);
void pci_add_card(int, uint8_t (*)(int, int, int, void *), void (*)(int, int, int, uint8_t, void *), void *, uint8_t *);
void mem_mapping_add(mem_mapping_t *, uint32_t, uint32_t, void *, uint16_t (*)(uint32_t, void *), uint32_t (*)(uint32_t, void *),
                     void *, void (*)(uint32_t, uint16_t, void *), void (*)(uint32_t, uint32_t, void *), void *, int, void *);
void mem_mapping_disable(mem_mapping_t *);
void mem_mapping_set_addr(mem_mapping_t *, uint32_t, uint32_t);
uint32_t mem_readl_phys(uint32_t);
void timer_add(pc_timer_t *, void (*)(void *), void *, int);
void timer_disable(pc_timer_t *);
int timer_is_enabled(pc_timer_t *);
void timer_set_delay_u64(pc_timer_t *, uint64_t);
void timer_advance_u64(pc_timer_t *, uint64_t);
uint64_t timer_get_ts_int(pc_timer_t *);
event_t *thread_create_event(void);
void thread_destroy_event(event_t *);
void thread_set_event(event_t *);
void thread_reset_event(event_t *);
int thread_wait_event(event_t *, int);
mutex_t *thread_create_mutex(void);
void thread_close_mutex(mutex_t *);
int thread_wait_mutex(mutex_t *);
int thread_release_mutex(mutex_t *);
thread_t *thread_create(void (*)(void *), void *);
int thread_wait(thread_t *);
svga_t *svga_get_pri(void);
void svga_set_override(svga_t *, int);
void svga_recalctimings(svga_t *);
void svga_doblit(int, int, svga_t *);
void video_set_override(int);
void video_wait_for_buffer_monitor(monitor_t *);
void video_blit_memtoscreen_monitor(int, int, int, int, monitor_t *);
int video_force_resize_get_monitor(monitor_t *);
void video_force_resize_set_monitor(int, monitor_t *);
void set_screen_size_monitor(int, int, monitor_t *);
#ifdef __cplusplus
}
#endif
#endif
