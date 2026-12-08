/* 86Box's IDE controller (src/disk/hdc_ide.c, GPL-2.0-or-later) with its
 * SFF-8038i bus master (src/disk/hdc_ide_sff8038i.c) as on the PIIX3's
 * primary channel, fetched at release v6.0 and checked by the Makefile, as
 * the reference for ide_tb.cpp.
 *
 * The controller's headers come from the same release; everything else it
 * includes is an empty stub, and this file supplies what the controller uses
 * from the rest of the emulator: timers that the test bench fires by hand, a
 * disk image in memory and the I/O handler registration. The source is used
 * as fetched. 86Box sets IDENTIFY word 49's LBA bit only for large disks or
 * a JR-IDE adapter; the test bench marks the drive as being on a JR-IDE
 * adapter, which changes nothing else, because the FPGA drive always offers
 * LBA.
 */
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define UNUSED(arg)  __attribute__((unused)) arg
#define fallthrough  __attribute__((fallthrough))
#define EMU_VERSION_EX "FP486"
#define SB_HDD       0x2000
#define MEM_MAPPING_EXTERNAL 1
#define ISAPNP_IO_DISABLED   0
#define ISAPNP_IRQ_DISABLED  0
#define PIC_IRQ_EDGE         0

typedef struct mem_mapping_t {
    int unused;
} mem_mapping_t;
typedef struct rom_t {
    mem_mapping_t mapping;
} rom_t;
typedef struct isapnp_device_config_t {
    uint8_t activate;
    struct {
        uint16_t base;
    } io[8];
    struct {
        uint8_t irq;
    } irq[2];
} isapnp_device_config_t;

struct pc_timer_t;
void io_handler(int set, uint16_t base, int size, uint8_t (*inb)(uint16_t, void *),
                uint16_t (*inw)(uint16_t, void *), uint32_t (*inl)(uint16_t, void *),
                void (*outb)(uint16_t, uint8_t, void *), void (*outw)(uint16_t, uint16_t, void *),
                void (*outl)(uint16_t, uint32_t, void *), void *priv);
void picint_common(uint16_t mask, int edge, int set, uint8_t *irq_state);
void ui_sb_update_icon(int tag, int active);
void ui_sb_update_icon_write(int tag, int active);
void isapnp_add_card(uint8_t *rom, uint16_t rom_size,
                     void (*config_changed)(uint8_t ld, isapnp_device_config_t *config, void *priv),
                     void *csn_changed, void *read_vendor_reg, void *write_vendor_reg, void *priv);
void mca_add(uint8_t (*read)(uint16_t, void *), void (*write)(uint16_t, uint8_t, void *), uint8_t (*feedb)(void *),
             void (*reset)(void *), void *priv);
void mem_mapping_disable(mem_mapping_t *map);
void mem_mapping_set_addr(mem_mapping_t *map, uint32_t base, uint32_t size);
int  rom_init(rom_t *rom, const char *fn, uint32_t address, int size, int mask, int file_offset, uint32_t flags);
int  rom_present(const char *fn);
void fatal(const char *fmt, ...);

#include "hdc_ide.c"

/* What the bus master uses besides the controller: removable drive tables
 * (all empty), interrupt routing (only the legacy IRQ 14 path is taken), the
 * memory it moves data to and from, and the I/O handler registration. */
#define CDROM_NUM       1
#define RDISK_NUM       1
#define MO_NUM          1
#define CDROM_BUS_ATAPI 4
#define RDISK_BUS_ATAPI 4
#define MO_BUS_ATAPI    4
#define PCI_INTA        1
typedef struct ref_removable_t {
    uint8_t bus_type;
    uint8_t ide_channel;
    void   *priv;
} ref_removable_t;
ref_removable_t cdrom[CDROM_NUM];
ref_removable_t rdisk_drives[RDISK_NUM];
ref_removable_t mo_drives[MO_NUM];
uint32_t mem_size;
void scsi_disk_reset(UNUSED(scsi_common_t *sc)) { }
void scsi_cdrom_reset(UNUSED(scsi_common_t *sc)) { }
void rdisk_reset(UNUSED(scsi_common_t *sc)) { }
void mo_reset(UNUSED(scsi_common_t *sc)) { }
static void picint(UNUSED(uint16_t mask)) { }
static void picintc(UNUSED(uint16_t mask)) { }
void pci_set_irq(UNUSED(uint8_t slot), UNUSED(uint8_t pin), UNUSED(uint8_t *state)) { }
void pci_clear_irq(UNUSED(uint8_t slot), UNUSED(uint8_t pin), UNUSED(uint8_t *state)) { }
void pci_set_mirq(UNUSED(uint8_t mirq), UNUSED(int level), UNUSED(uint8_t *state)) { }
void pci_clear_mirq(UNUSED(uint8_t mirq), UNUSED(int level), UNUSED(uint8_t *state)) { }
void pci_set_dirq(UNUSED(uint8_t irq), UNUSED(uint8_t *state)) { }
void pci_clear_dirq(UNUSED(uint8_t irq), UNUSED(uint8_t *state)) { }
int pci_get_mirq_level(UNUSED(int mirq)) { return 0; }
void *device_add(UNUSED(const device_t *dev)) { return NULL; }
void io_sethandler(UNUSED(uint16_t base), UNUSED(int size), UNUSED(uint8_t (*inb)(uint16_t, void *)),
                   UNUSED(uint16_t (*inw)(uint16_t, void *)), UNUSED(uint32_t (*inl)(uint16_t, void *)),
                   UNUSED(void (*outb)(uint16_t, uint8_t, void *)), UNUSED(void (*outw)(uint16_t, uint16_t, void *)),
                   UNUSED(void (*outl)(uint16_t, uint32_t, void *)), UNUSED(void *priv)) { }
void io_removehandler(UNUSED(uint16_t base), UNUSED(int size), UNUSED(uint8_t (*inb)(uint16_t, void *)),
                      UNUSED(uint16_t (*inw)(uint16_t, void *)), UNUSED(uint32_t (*inl)(uint16_t, void *)),
                      UNUSED(void (*outb)(uint16_t, uint8_t, void *)),
                      UNUSED(void (*outw)(uint16_t, uint16_t, void *)),
                      UNUSED(void (*outl)(uint16_t, uint32_t, void *)), UNUSED(void *priv)) { }

/* Memory: bytes past its end read as FFh and ignore writes. */
static uint8_t *memory;
void dma_bm_read(uint32_t address, uint8_t *data, uint32_t size, UNUSED(int unit))
{
    for (uint32_t i = 0; i < size; i++)
        data[i] = address + i < mem_size * 1024 ? memory[address + i] : 0xff;
}
void dma_bm_write(uint32_t address, const uint8_t *data, uint32_t size, UNUSED(int unit))
{
    for (uint32_t i = 0; i < size; i++)
        if (address + i < mem_size * 1024)
            memory[address + i] = data[i];
}

#include "hdc_ide_sff8038i.c"

#include "ide_ref.h"

static sff8038i_t bus_master[2];

/* ---- What the controller needs from the emulator ---- */

hard_disk_t hdd[HDD_NUM];
uint64_t    tsc;
uint64_t    TIMER_USEC = 1;

/* Sparse disk images: chunks of 256 sectors, allocated on first write; an
 * unwritten sector holds a pattern derived from its number. */
struct ref_image {
    uint32_t  sectors;
    uint32_t  chunks;
    uint8_t **chunk;
};

static ref_image_t *image;
static uint8_t (*port_readb)(uint16_t, void *);
static uint16_t (*port_readw)(uint16_t, void *);
static uint32_t (*port_readl)(uint16_t, void *);
static void (*port_writeb)(uint16_t, uint8_t, void *);
static void (*port_writew)(uint16_t, uint16_t, void *);
static void (*port_writel)(uint16_t, uint32_t, void *);
static uint8_t (*alt_readb)(uint16_t, void *);
static void (*devctl_writeb)(uint16_t, uint8_t, void *);
static void *port_priv;

void
io_handler(int set, uint16_t base, UNUSED(int size), uint8_t (*inb)(uint16_t, void *),
           uint16_t (*inw)(uint16_t, void *), uint32_t (*inl)(uint16_t, void *),
           void (*outb)(uint16_t, uint8_t, void *), void (*outw)(uint16_t, uint16_t, void *),
           void (*outl)(uint16_t, uint32_t, void *), void *priv)
{
    if (!set)
        return;
    if (base == 0x1f0) {
        port_readb  = inb;
        port_readw  = inw;
        port_readl  = inl;
        port_writeb = outb;
        port_writew = outw;
        port_writel = outl;
        port_priv   = priv;
    } else if (base == 0x3f6) {
        alt_readb     = inb;
        devctl_writeb = outb;
    }
}

void timer_add(pc_timer_t *timer, void (*callback)(void *priv), void *priv, UNUSED(int start_timer))
{
    memset(timer, 0, sizeof(*timer));
    timer->callback = callback;
    timer->priv     = priv;
}

void timer_on_auto(pc_timer_t *timer, double period)
{
    timer->period = period;
    timer->flags |= TIMER_ENABLED;
}

void timer_stop(pc_timer_t *timer)
{
    timer->flags &= ~TIMER_ENABLED;
}

static uint8_t pattern(uint32_t sector, unsigned byte)
{
    uint32_t x = (sector + 1) * 2654435761u ^ (byte >> 2) * 40503u;
    x ^= x >> 15;
    x *= 2246822519u;
    return (uint8_t) (x >> ((byte & 3) * 8));
}

ref_image_t *image_new(uint32_t sectors)
{
    ref_image_t *img = calloc(1, sizeof(*img));
    img->sectors = sectors;
    img->chunks  = (uint32_t) (((uint64_t) sectors + 255) / 256);
    img->chunk   = calloc(img->chunks ? img->chunks : 1, sizeof(uint8_t *));
    return img;
}

void image_free(ref_image_t *img)
{
    if (img == NULL)
        return;
    for (uint32_t c = 0; c < img->chunks; c++)
        free(img->chunk[c]);
    free(img->chunk);
    free(img);
}

uint32_t image_sectors(const ref_image_t *img)
{
    return img->sectors;
}

void image_read(const ref_image_t *img, uint32_t sector, uint8_t *buffer)
{
    const uint8_t *chunk = img->chunk[sector / 256];
    if (sector >= img->sectors)
        fatal("image read past the end: %u\n", sector);
    if (chunk != NULL)
        memcpy(buffer, chunk + (sector % 256) * 512, 512);
    else
        for (unsigned b = 0; b < 512; b++)
            buffer[b] = pattern(sector, b);
}

void image_write(ref_image_t *img, uint32_t sector, const uint8_t *buffer)
{
    uint8_t **chunk = &img->chunk[sector / 256];
    if (sector >= img->sectors)
        fatal("image write past the end: %u\n", sector);
    if (*chunk == NULL) {
        *chunk = malloc(256 * 512);
        for (uint32_t s = 0; s < 256; s++)
            for (unsigned b = 0; b < 512; b++)
                (*chunk)[s * 512 + b] = pattern(sector / 256 * 256 + s, b);
    }
    memcpy(*chunk + (sector % 256) * 512, buffer, 512);
}

int64_t image_difference(const ref_image_t *a, const ref_image_t *b)
{
    uint8_t x[512];
    uint8_t y[512];
    if (a->sectors != b->sectors)
        return 0;
    for (uint32_t c = 0; c < a->chunks; c++) {
        if (a->chunk[c] == NULL && b->chunk[c] == NULL)
            continue;
        for (uint32_t s = c * 256; s < (c + 1) * 256 && s < a->sectors; s++) {
            image_read(a, s, x);
            image_read(b, s, y);
            if (memcmp(x, y, 512) != 0)
                return s;
        }
    }
    return -1;
}

int hdd_image_load(UNUSED(int id))
{
    return image != NULL;
}

void hdd_preset_apply(UNUSED(int id)) { }
void hdd_image_close(UNUSED(uint8_t id)) { }

uint32_t hdd_image_get_last_sector(UNUSED(uint8_t id))
{
    return image->sectors - 1;
}

int hdd_image_read(UNUSED(uint8_t id), uint32_t sector, uint32_t count, uint8_t *buffer)
{
    for (uint32_t i = 0; i < count; i++)
        image_read(image, sector + i, buffer + (size_t) i * 512);
    return 0;
}

int hdd_image_write(UNUSED(uint8_t id), uint32_t sector, uint32_t count, uint8_t *buffer)
{
    for (uint32_t i = 0; i < count; i++)
        image_write(image, sector + i, buffer + (size_t) i * 512);
    return 0;
}

/* Zeroes the part of the range that lies in the image. */
int hdd_image_zero(UNUSED(uint8_t id), uint32_t sector, uint32_t count)
{
    static const uint8_t zero[512];
    for (uint64_t s = sector; s < (uint64_t) sector + count && s < image->sectors; s++)
        image_write(image, (uint32_t) s, zero);
    return 0;
}

double hdd_timing_read(UNUSED(hard_disk_t *hdd), UNUSED(uint32_t addr), UNUSED(uint32_t len)) { return 10.0; }
double hdd_timing_write(UNUSED(hard_disk_t *hdd), UNUSED(uint32_t addr), UNUSED(uint32_t len)) { return 10.0; }
double hdd_seek_get_time(UNUSED(hard_disk_t *hdd), UNUSED(uint32_t dst_addr), UNUSED(uint8_t operation),
                         UNUSED(uint8_t continuous), UNUSED(double max_seek_time)) { return 10.0; }

void picint_common(UNUSED(uint16_t mask), UNUSED(int edge), UNUSED(int set), UNUSED(uint8_t *irq_state)) { }
void ui_sb_update_icon(UNUSED(int tag), UNUSED(int active)) { }
void ui_sb_update_icon_write(UNUSED(int tag), UNUSED(int active)) { }
int device_get_config_int(UNUSED(const char *name)) { return 0; }
void isapnp_add_card(UNUSED(uint8_t *rom), UNUSED(uint16_t rom_size),
                     UNUSED(void (*config_changed)(uint8_t ld, isapnp_device_config_t *config, void *priv)),
                     UNUSED(void *csn_changed), UNUSED(void *read_vendor_reg), UNUSED(void *write_vendor_reg),
                     UNUSED(void *priv)) { }
void mca_add(UNUSED(uint8_t (*read)(uint16_t, void *)), UNUSED(void (*write)(uint16_t, uint8_t, void *)),
             UNUSED(uint8_t (*feedb)(void *)), UNUSED(void (*reset)(void *)), UNUSED(void *priv)) { }
void mem_mapping_disable(UNUSED(mem_mapping_t *map)) { }
void mem_mapping_set_addr(UNUSED(mem_mapping_t *map), UNUSED(uint32_t base), UNUSED(uint32_t size)) { }
int rom_init(UNUSED(rom_t *rom), UNUSED(const char *fn), UNUSED(uint32_t address), UNUSED(int size),
             UNUSED(int mask), UNUSED(int file_offset), UNUSED(uint32_t flags)) { return 0; }
int rom_present(UNUSED(const char *fn)) { return 0; }

void fatal(const char *fmt, ...)
{
    va_list ap;
    va_start(ap, fmt);
    fprintf(stderr, "86Box fatal: ");
    vfprintf(stderr, fmt, ap);
    va_end(ap);
    abort();
}

/* ---- The test bench's view ---- */

void ref_init(ref_image_t *img)
{
    uint32_t sectors = img != NULL ? img->sectors : 0;

    image = sectors >= 1008 ? img : NULL;

    memset(hdd, 0, sizeof(hdd));
    hdd[0].bus_type           = HDD_BUS_IDE;
    hdd[0].ide_channel        = 0;
    hdd[0].tracks             = sectors / 1008 > 65535 ? 65535 : sectors / 1008;
    hdd[0].hpc                = 16;
    hdd[0].spt                = 63;
    hdd[0].max_multiple_block = 16;
    hdd[0].model              = "FP-486 SD HDD.IMG";
    hdd[0].version            = "FP486";
    hdd[0].cache.num_segments = 1;
    hdd[0].cache.segment_size = 32;
    for (int d = 1; d < HDD_NUM; d++)
        hdd[d].bus_type = HDD_BUS_DISABLED;

    ide_hard_reset();
    ide_vlb_device.init(&ide_vlb_device);
    ide_vlb_device.reset(NULL);
    ide_xtide_set_is_jride(1);

    /* The PIIX3's bus masters as sff_init() sets them up: the primary
     * channel's on IRQ 14; the secondary channel has no drive. */
    memset(bus_master, 0, sizeof(bus_master));
    for (int c = 0; c < 2; c++) {
        bus_master[c].irq_mode = IRQ_MODE_LEGACY;
        bus_master[c].irq_line = 14 + c;
        bus_master[c].channel  = c;
    }
    ide_set_bus_master(0, sff_bus_master_dma, sff_bus_master_set_irq, &bus_master[0]);
}

void ref_memory(uint8_t *mem, uint32_t kib)
{
    memory   = mem;
    mem_size = kib;
}

uint8_t ref_bm_inb(int port) { return sff_bus_master_read(port & 7, &bus_master[(port >> 3) & 1]); }
void ref_bm_outb(int port, uint8_t val) { sff_bus_master_write(port & 7, val, &bus_master[(port >> 3) & 1]); }
int ref_bm_active(void) { return bus_master[0].status & 1; }

uint8_t ref_inb(uint16_t port)
{
    return port == 0x3f6 ? alt_readb(port, port_priv) : port_readb(port, port_priv);
}

uint16_t ref_inw(uint16_t port) { return port_readw(port, port_priv); }
uint32_t ref_inl(uint16_t port) { return port_readl(port, port_priv); }

void ref_outb(uint16_t port, uint8_t val)
{
    if (port == 0x3f6)
        devctl_writeb(port, val, port_priv);
    else
        port_writeb(port, val, port_priv);
}

void ref_outw(uint16_t port, uint16_t val) { port_writew(port, val, port_priv); }
void ref_outl(uint16_t port, uint32_t val) { port_writel(port, val, port_priv); }

int ref_device_pending(void)
{
    return (ide_drives[0]->timer.flags & TIMER_ENABLED) || (ide_drives[1]->timer.flags & TIMER_ENABLED);
}

int ref_board_pending(void)
{
    return (ide_boards[0]->timer.flags & TIMER_ENABLED) != 0;
}

static void fire(pc_timer_t *timer)
{
    timer->flags &= ~TIMER_ENABLED;
    timer->callback(timer->priv);
}

void ref_fire_device(void)
{
    for (int d = 0; d < 2; d++)
        if (ide_drives[d]->timer.flags & TIMER_ENABLED) {
            fire(&ide_drives[d]->timer);
            return;
        }
}

void ref_fire_board(void)
{
    if (ide_boards[0]->timer.flags & TIMER_ENABLED)
        fire(&ide_boards[0]->timer);
}

/* INTRQ: the selected drive's interrupt, unless nIEN is set. */
int ref_irq(void)
{
    const ide_board_t *board = ide_boards[0];
    return !(board->devctl & 2) && ide_drives[board->cur_dev]->irqstat;
}

int ref_status(void) { return ide_drives[0]->tf->atastat; }
int ref_command(void) { return ide_drives[0]->command; }
int ref_error(void) { return ide_drives[0]->tf->error; }
int ref_pos(void) { return (int) ide_drives[0]->tf->pos; }
int ref_selected(void) { return ide_boards[0]->cur_dev; }
