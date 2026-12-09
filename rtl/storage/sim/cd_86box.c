/* 86Box's ATAPI CD-ROM drive (GPL-2.0-or-later), fetched at release v6.0
 * and checked by the Makefile, as the reference for an FPGA CD-ROM drive:
 *
 *   src/disk/hdc_ide.c            the IDE channel and its ATAPI glue
 *   src/disk/hdc_ide_sff8038i.c   the PIIX3's SFF-8038i bus master
 *   src/cdrom/cdrom.c             the drive: TOC, sector reading, audio play
 *   src/cdrom/cdrom_image.c       .iso and .cue/.bin image parsing and file I/O
 *   src/scsi/scsi_cdrom.c         the MMC command set and the ATAPI phases
 *   src/utils/crc32.c             the EDC (CRC-32) that checks raw sectors
 *
 * all #included below as fetched, with the 86Box headers they need from the
 * same release; every other header they include is an empty stub, and this
 * file supplies what they use from the rest of the emulator.
 *
 * The machine: 86Box's "ide_pci_2ch" controller with a bus master on each
 * channel, as the PIIX3 sets them up (legacy IRQs 14 and 15), and one ATAPI
 * CD-ROM, cdrom[0], the master on the secondary channel (IDE channel 2),
 * of type 0 ("86cd", the generic 86Box drive: PIO 4, MWDMA 2, UDMA 5) at the
 * default speed from 86Box's configuration (8x) with audio unmuted. No hard
 * disks. ref_cd_init() follows 86Box's pc_reset_hard_init(): ide_hard_reset,
 * the controller and bus masters, cdrom_hard_reset (which attaches the drive
 * with scsi_cdrom_drive_reset and loads the image), then the PCI device
 * resets (the controller's, the bus masters' sff_reset, the PIIX3's
 * sff_bus_master_reset) and ide_drives_set_shadow. The PIIX3's own reset is
 * applied last, so the bus master starts idle; in 86Box the order follows
 * device registration. Media changes follow 86Box's media menu
 * (MediaMenu::cdromMount and cdromEject, which are Qt code and reproduced
 * here).
 *
 * Stubbed: the platform layer (files are opened with fopen; paths resolved
 * as on Linux), logging, the NVR directory (the drive's saved mode page
 * file is never found and never written, so mode pages start at 86Box's
 * defaults), the UI, host CD-ROM passthrough (ioctl://), virtual ISOs made
 * from a directory, cue sheets whose FILE is WAVE/AIFF/MP3 (libsndfile is
 * not used: such files fail to open, as when 86Box cannot open them),
 * Alcohol .mds/.mdx images (their decryption library is "not found"), and
 * the sound thread (ref_cd_audio pulls from cdrom_audio_callback the way
 * it does).
 *
 * The timers are not run by a clock: arming one only marks it pending with
 * its delay, and the test bench fires it (see cd_ref.h).
 *
 * Every 86Box symbol is linked under its own name; the Makefile localises
 * everything but the ref_cd_ functions so that this object and ide_86box.o
 * can live in one program.
 */
#include <libgen.h>
#include <stdarg.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/stat.h>

#define UNUSED(arg) __attribute__((unused)) arg

/* version.h: the generic drive reports EMU_NAME as its vendor and
 * EMU_VERSION_EX as its revision; buffers rather than literals so that
 * ref_cd_set_identity() can change them. */
static char ref_cd_vendor[64]   = "86Box";
static char ref_cd_revision[64] = "3.50";
#define EMU_NAME       ref_cd_vendor
#define EMU_VERSION_EX ref_cd_revision

/* ui.h, rom.h, mem.h, isapnp.h, pic.h */
#define SB_CDROM             0x30
#define SB_HDD               0x70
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
void io_sethandler(uint16_t base, int size, uint8_t (*inb)(uint16_t, void *), uint16_t (*inw)(uint16_t, void *),
                   uint32_t (*inl)(uint16_t, void *), void (*outb)(uint16_t, uint8_t, void *),
                   void (*outw)(uint16_t, uint16_t, void *), void (*outl)(uint16_t, uint32_t, void *), void *priv);
void io_removehandler(uint16_t base, int size, uint8_t (*inb)(uint16_t, void *), uint16_t (*inw)(uint16_t, void *),
                      uint32_t (*inl)(uint16_t, void *), void (*outb)(uint16_t, uint8_t, void *),
                      void (*outw)(uint16_t, uint16_t, void *), void (*outl)(uint16_t, uint32_t, void *), void *priv);
void mca_add(uint8_t (*read)(uint16_t, void *), void (*write)(uint16_t, uint8_t, void *), uint8_t (*feedb)(void *),
             void (*reset)(void *), void *priv);
void mem_mapping_disable(mem_mapping_t *map);
void mem_mapping_set_addr(mem_mapping_t *map, uint32_t base, uint32_t size);
int  rom_init(rom_t *rom, const char *fn, uint32_t address, int size, int mask, int file_offset, uint32_t flags);
int  rom_present(const char *fn);

/* config.h, sound.h, nvr.h */
void  config_save(void);
void  sound_cd_thread_reset(void);
char *nvr_path(const char *str);

/* sndfile.h: libsndfile is not used; every audio file fails to open. */
typedef struct SNDFILE_tag SNDFILE;
typedef int64_t            sf_count_t;
typedef struct SF_INFO {
    sf_count_t frames;
    int        samplerate;
    int        channels;
    int        format;
    int        sections;
    int        seekable;
} SF_INFO;
#define SFM_READ 0x10
static SNDFILE *sf_open(UNUSED(const char *path), UNUSED(int mode), UNUSED(SF_INFO *info)) { return NULL; }
static int sf_close(UNUSED(SNDFILE *file)) { return 0; }
static sf_count_t sf_seek(UNUSED(SNDFILE *file), UNUSED(sf_count_t frames), UNUSED(int whence)) { return -1; }
static sf_count_t sf_readf_short(UNUSED(SNDFILE *file), UNUSED(short *ptr), UNUSED(sf_count_t frames)) { return 0; }
static const char *sf_strerror(UNUSED(SNDFILE *file)) { return "libsndfile is not used"; }

/* zlib.h: only the .mdx decryption inflates, and it never gets that far. */
typedef struct z_stream {
    const uint8_t *next_in;
    unsigned       avail_in;
    uint8_t       *next_out;
    unsigned       avail_out;
    void          *zalloc;
    void          *zfree;
    void          *opaque;
} z_stream;
#define Z_NULL     NULL
#define Z_NO_FLUSH 0
static int inflateInit(UNUSED(z_stream *strm)) { return -1; }
static int inflate(UNUSED(z_stream *strm), UNUSED(int flush)) { return -1; }
static int inflateEnd(UNUSED(z_stream *strm)) { return -1; }

#include "hdc_ide.c"

/* What the bus master uses besides the controller: the other removable
 * drive tables (all empty) and the memory it moves data to and from. */
#define RDISK_NUM       1
#define MO_NUM          1
#define RDISK_BUS_ATAPI 4
#define MO_BUS_ATAPI    4
#define PCI_INTA        1
typedef struct ref_removable_t {
    uint8_t bus_type;
    uint8_t ide_channel;
    void   *priv;
} ref_removable_t;
static ref_removable_t rdisk_drives[RDISK_NUM];
static ref_removable_t mo_drives[MO_NUM];
uint32_t               mem_size;
static void scsi_disk_reset(UNUSED(scsi_common_t *sc)) { }
static void rdisk_reset(UNUSED(scsi_common_t *sc)) { }
static void mo_reset(UNUSED(scsi_common_t *sc)) { }
void        scsi_cdrom_reset(scsi_common_t *sc);

/* The legacy IRQ lines; INTRQ is read from the drive (ref_cd_irq). */
static void picint(UNUSED(uint16_t mask)) { }
static void picintc(UNUSED(uint16_t mask)) { }
static void pci_set_irq(UNUSED(uint8_t slot), UNUSED(uint8_t pin), UNUSED(uint8_t *state)) { }
static void pci_clear_irq(UNUSED(uint8_t slot), UNUSED(uint8_t pin), UNUSED(uint8_t *state)) { }
static void pci_set_mirq(UNUSED(uint8_t mirq), UNUSED(int level), UNUSED(uint8_t *state)) { }
static void pci_clear_mirq(UNUSED(uint8_t mirq), UNUSED(int level), UNUSED(uint8_t *state)) { }
static void pci_set_dirq(UNUSED(uint8_t irq), UNUSED(uint8_t *state)) { }
static void pci_clear_dirq(UNUSED(uint8_t irq), UNUSED(uint8_t *state)) { }
static int  pci_get_mirq_level(UNUSED(int mirq)) { return 0; }

/* Memory: bytes past its end read as FFh and ignore writes. */
static uint8_t *memory;
static void dma_bm_read(uint32_t address, uint8_t *data, uint32_t size, UNUSED(int unit))
{
    for (uint32_t i = 0; i < size; i++)
        data[i] = (uint64_t) address + i < (uint64_t) mem_size * 1024 ? memory[address + i] : 0xff;
}
static void dma_bm_write(uint32_t address, const uint8_t *data, uint32_t size, UNUSED(int unit))
{
    for (uint32_t i = 0; i < size; i++)
        if ((uint64_t) address + i < (uint64_t) mem_size * 1024)
            memory[address + i] = data[i];
}

#include "hdc_ide_sff8038i.c"

#include <86box/scsi.h>
extern scsi_device_t scsi_devices[SCSI_BUS_MAX][SCSI_ID_MAX];

#include "cdrom.c"
#include "cdrom_image.c"
#include "scsi_cdrom.c"
#include "crc32.c"

#include "cd_ref.h"

/* ---- What the drive needs from the emulator ---- */

hard_disk_t   hdd[HDD_NUM];
scsi_device_t scsi_devices[SCSI_BUS_MAX][SCSI_ID_MAX];
uint64_t      tsc;
uint64_t      TIMER_USEC = 1;

/* The CD-ROM interface cards of cdrom.c's list (never added). */
const device_t mke_cdrom_device             = { .name = "MKE", .internal_name = "mke" };
const device_t mke_cdrom_noncreative_device = { .name = "MKE", .internal_name = "mke_noncreative" };

/* Alcohol 120% .mds/.mdx: 86Box loads a decryption library at run time;
 * here it is never found. */
void (*DecryptBlock)(u8 *buf, TC_LARGEST_COMPILER_UINT len, u32 secSz, u64 secN, u8 flags, PCRYPTO_INFO cryptoInfo);
int (*decode1)(u8 *data, const char *pass, PCRYPTO_INFO *ci);
void (*decryptMdxData)(Decoder *ctx, u8 *buffer, u32 length, u64 blockSize, u64 blockIndex);
int (*Gf128Tab64Init)(uint8_t *a, GfCtx *ctx);
AES_RETURN (*aes_encrypt_key)(const unsigned char *key, int key_len, aes_encrypt_ctx cx[1]);
AES_RETURN (*aes_decrypt_key)(const unsigned char *key, int key_len, aes_decrypt_ctx cx[1]);
int  mdsx_init(void) { return 0; }
void mdsx_close(void) { }

/* Virtual ISOs (a directory as a CD) are not supported. */
track_file_t *viso_init(UNUSED(const uint8_t id), UNUSED(const char *dirname), int *error)
{
    *error = 1;
    return NULL;
}

/* Host drives are not supported. */
void *ioctl_open(UNUSED(cdrom_t *dev), UNUSED(const char *drv)) { return NULL; }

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
    if (base == HDC_SECONDARY_BASE) {
        port_readb  = inb;
        port_readw  = inw;
        port_readl  = inl;
        port_writeb = outb;
        port_writew = outw;
        port_writel = outl;
        port_priv   = priv;
    } else if (base == HDC_SECONDARY_SIDE) {
        alt_readb     = inb;
        devctl_writeb = outb;
    }
}

void io_sethandler(UNUSED(uint16_t base), UNUSED(int size), UNUSED(uint8_t (*inb)(uint16_t, void *)),
                   UNUSED(uint16_t (*inw)(uint16_t, void *)), UNUSED(uint32_t (*inl)(uint16_t, void *)),
                   UNUSED(void (*outb)(uint16_t, uint8_t, void *)), UNUSED(void (*outw)(uint16_t, uint16_t, void *)),
                   UNUSED(void (*outl)(uint16_t, uint32_t, void *)), UNUSED(void *priv)) { }
void io_removehandler(UNUSED(uint16_t base), UNUSED(int size), UNUSED(uint8_t (*inb)(uint16_t, void *)),
                      UNUSED(uint16_t (*inw)(uint16_t, void *)), UNUSED(uint32_t (*inl)(uint16_t, void *)),
                      UNUSED(void (*outb)(uint16_t, uint8_t, void *)),
                      UNUSED(void (*outw)(uint16_t, uint16_t, void *)),
                      UNUSED(void (*outl)(uint16_t, uint32_t, void *)), UNUSED(void *priv)) { }

void timer_add(pc_timer_t *timer, void (*callback)(void *priv), void *priv, UNUSED(int start_timer))
{
    memset(timer, 0, sizeof(*timer));
    timer->callback = callback;
    timer->priv     = priv;
}

void timer_on_auto(pc_timer_t *timer, double period)
{
    if (period <= 0.0) {
        timer->flags &= ~TIMER_ENABLED;
        return;
    }
    timer->period = period;
    timer->flags |= TIMER_ENABLED;
}

void timer_stop(pc_timer_t *timer)
{
    timer->flags &= ~TIMER_ENABLED;
}

void timer_enable(pc_timer_t *timer) { timer->flags |= TIMER_ENABLED; }
void timer_disable(pc_timer_t *timer) { timer->flags &= ~TIMER_ENABLED; }

int hdd_image_load(UNUSED(int id)) { return 0; }
void hdd_preset_apply(UNUSED(int id)) { }
void hdd_image_close(UNUSED(uint8_t id)) { }
uint32_t hdd_image_get_last_sector(UNUSED(uint8_t id)) { return 0; }
int hdd_image_read(UNUSED(uint8_t id), UNUSED(uint32_t sector), UNUSED(uint32_t count), UNUSED(uint8_t *buffer)) { return 0; }
int hdd_image_write(UNUSED(uint8_t id), UNUSED(uint32_t sector), UNUSED(uint32_t count), UNUSED(uint8_t *buffer)) { return 0; }
int hdd_image_zero(UNUSED(uint8_t id), UNUSED(uint32_t sector), UNUSED(uint32_t count)) { return 0; }
double hdd_timing_read(UNUSED(hard_disk_t *hdd), UNUSED(uint32_t addr), UNUSED(uint32_t len)) { return 10.0; }
double hdd_timing_write(UNUSED(hard_disk_t *hdd), UNUSED(uint32_t addr), UNUSED(uint32_t len)) { return 10.0; }
double hdd_seek_get_time(UNUSED(hard_disk_t *hdd), UNUSED(uint32_t dst_addr), UNUSED(uint8_t operation),
                         UNUSED(uint8_t continuous), UNUSED(double max_seek_time)) { return 10.0; }

void picint_common(UNUSED(uint16_t mask), UNUSED(int edge), UNUSED(int set), UNUSED(uint8_t *irq_state)) { }
void ui_sb_update_icon(UNUSED(int tag), UNUSED(int active)) { }
void ui_sb_update_icon_write(UNUSED(int tag), UNUSED(int active)) { }
int device_get_config_int(UNUSED(const char *name)) { return 0; }
void *device_add(UNUSED(const device_t *dev)) { return NULL; }
int device_available(UNUSED(const device_t *dev)) { return 1; }
int device_has_config(UNUSED(const device_t *dev)) { return 0; }
const char *device_get_internal_name(const device_t *dev) { return dev != NULL ? dev->internal_name : ""; }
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

void config_save(void) { }
void sound_cd_thread_reset(void) { }
void plat_cdrom_ui_update(UNUSED(uint8_t id), UNUSED(uint8_t reload)) { }

/* The NVR directory does not exist, so the saved mode pages are never
 * found and never written. */
char *nvr_path(const char *str)
{
    static char path[1024];
    snprintf(path, sizeof(path), "/nonexistent-86box-nvr/%s", str);
    return path;
}

/* The platform layer as 86Box's Qt build has it on Linux, with relative
 * paths taken from the current directory. */
FILE *plat_fopen(const char *path, const char *mode) { return fopen(path, mode); }
FILE *plat_fopen64(const char *path, const char *mode) { return fopen(path, mode); }
void plat_tempfile(char *bufp, char *prefix, char *suffix) { sprintf(bufp, "%s-ref%s", prefix, suffix); }
int stricmp(const char *s1, const char *s2) { return strcasecmp(s1, s2); }
int path_abs(char *path) { return path[0] == '/'; }

/* QFileInfo(path).dir().path(): the directory part, or "." for none. */
void path_get_dirname(char *dest, const char *path)
{
    const char *slash = strrchr(path, '/');
    if (slash == NULL)
        strcpy(dest, ".");
    else if (slash == path)
        strcpy(dest, "/");
    else {
        memcpy(dest, path, slash - path);
        dest[slash - path] = 0;
    }
}

void path_append_filename(char *dest, const char *s1, const char *s2)
{
    size_t dest_size = 260;
    size_t len;

    if (!dest || !s1 || !s2)
        return;
    if (dest != s1)
        snprintf(dest, dest_size, "%s", s1);
    len = strlen(dest);
    if (len > 0 && dest[len - 1] != '/' && dest[len - 1] != '\\') {
        if (len + 1 < dest_size) {
            dest[len++] = '/';
            dest[len]   = '\0';
        }
    }
    if (len < dest_size - 1)
        strncat(dest, s2, dest_size - len - 1);
}

char *plat_get_string(int id)
{
    switch (id) {
        case STRING_CDROM_OPEN_ISO_ERROR:
            return "86Box: unable to open the CD-ROM image or folder \"%s\"";
        case STRING_CDROM_OPEN_CUE_ERROR:
            return "86Box: unable to open the cue sheet \"%s\"";
        case STRING_CDROM_LOAD_IMAGE_ERROR:
            return "86Box: unable to load the CD-ROM image \"%s\"";
        default:
            return "86Box: %s";
    }
}

void *log_open(UNUSED(const char *dev_name)) { return NULL; }
void log_close(UNUSED(void *priv)) { }

void log_warning(UNUSED(void *priv), const char *fmt, ...)
{
    va_list ap;
    va_start(ap, fmt);
    vfprintf(stderr, fmt, ap);
    va_end(ap);
}

void warning(const char *fmt, ...)
{
    va_list ap;
    va_start(ap, fmt);
    vfprintf(stderr, fmt, ap);
    va_end(ap);
    fputc('\n', stderr);
}

void fatal(const char *fmt, ...)
{
    va_list ap;
    va_start(ap, fmt);
    fprintf(stderr, "86Box fatal: ");
    vfprintf(stderr, fmt, ap);
    va_end(ap);
    abort();
}

void log_fatal(UNUSED(void *priv), const char *fmt, ...)
{
    va_list ap;
    va_start(ap, fmt);
    fprintf(stderr, "86Box fatal: ");
    vfprintf(stderr, fmt, ap);
    va_end(ap);
    abort();
}

/* ---- The test bench's view ---- */

#define REF_CD_CHANNEL 2 /* secondary master */
#define REF_CD_BOARD   1

static sff8038i_t bus_master[2];
static int        powered;

static ide_t *selected_drive(void)
{
    return ide_drives[ide_boards[REF_CD_BOARD]->cur_dev];
}

static scsi_cdrom_t *cd(void)
{
    return (scsi_cdrom_t *) cdrom[0].priv;
}

/* The PIIX3's reset of its bus masters (piix_reset), and what sff_init
 * leaves in the fields it does not set. */
static void piix_bus_master_reset(void)
{
    for (int c = 0; c < 2; c++) {
        sff_bus_master_reset(&bus_master[c]);
        sff_set_slot(&bus_master[c], 7);
        sff_set_irq_pin(&bus_master[c], PCI_INTA);
        sff_set_irq_line(&bus_master[c], 14 + c);
        sff_set_irq_mode(&bus_master[c], IRQ_MODE_LEGACY);
    }
}

int ref_cd_init(const char *image_path)
{
    if (powered) {
        ide_pci_2ch_device.close(NULL);
        cdrom_close();
    }
    powered = 1;

    memset(hdd, 0, sizeof(hdd));
    memset(scsi_devices, 0, sizeof(scsi_devices));

    /* config.c's defaults for the first drive, on the secondary master. */
    cdrom_global_init();
    cdrom[0].bus_type    = CDROM_BUS_ATAPI;
    cdrom[0].ide_channel = REF_CD_CHANNEL;
    cdrom[0].type        = 0;
    cdrom[0].speed       = 8;
    cdrom[0].sound_on    = 1;
    if (image_path != NULL)
        snprintf(cdrom[0].image_path, sizeof(cdrom[0].image_path), "%s", image_path);

    /* pc_reset_hard_init(). */
    ide_hard_reset();
    memset(bus_master, 0, sizeof(bus_master));
    ide_pci_2ch_device.init(&ide_pci_2ch_device);
    for (int c = 0; c < 2; c++) {
        bus_master[c].channel      = c;
        bus_master[c].slot         = 7;
        bus_master[c].irq_pin      = PCI_INTA;
        bus_master[c].irq_line     = 14 + c;
        bus_master[c].pci_irq_line = 14;
        bus_master[c].mirq         = 2;
        bus_master[c].irq_mode     = IRQ_MODE_LEGACY;
        ide_set_bus_master(c, sff_bus_master_dma, sff_bus_master_set_irq, &bus_master[c]);
    }
    cdrom_hard_reset();
    ide_pci_2ch_device.reset(NULL);
    for (int c = 0; c < 2; c++)
        sff_reset(&bus_master[c]);
    piix_bus_master_reset();
    ide_drives_set_shadow();

    return (image_path != NULL && image_path[0] != 0 && cdrom[0].ops == NULL) ? -1 : 0;
}

void ref_cd_eject(void)
{
    cdrom_eject(0);
}

/* MediaMenu::cdromMount. */
int ref_cd_insert(const char *image_path)
{
    char fn[MAX_IMAGE_PATH_LEN];
    int  was_empty = cdrom_is_empty(0);

    snprintf(fn, sizeof(fn), "%s", image_path != NULL ? image_path : "");
    cdrom_exit(0);
    memset(cdrom[0].image_path, 0, sizeof(cdrom[0].image_path));
    if (strlen(fn) >= 1 && fn[strlen(fn) - 1] == '\\')
        fn[strlen(fn) - 1] = '/';
    cdrom_load(&cdrom[0], fn, 1);
    if (cdrom[0].insert) {
        cdrom[0].insert(cdrom[0].priv);
        if (was_empty)
            cdrom[0].insert(cdrom[0].priv);
    }
    config_save();

    return (fn[0] != 0 && cdrom[0].ops == NULL) ? -1 : 0;
}

void ref_cd_set_identity(const char *vendor, const char *revision)
{
    if (vendor != NULL)
        snprintf(ref_cd_vendor, sizeof(ref_cd_vendor), "%s", vendor);
    if (revision != NULL)
        snprintf(ref_cd_revision, sizeof(ref_cd_revision), "%s", revision);
}

uint8_t ref_cd_inb(uint16_t port)
{
    return (port & 0x3fe) == HDC_SECONDARY_SIDE ? alt_readb(port, port_priv) : port_readb(port, port_priv);
}

uint16_t ref_cd_inw(uint16_t port) { return port_readw(port, port_priv); }
uint32_t ref_cd_inl(uint16_t port) { return port_readl(port, port_priv); }

void ref_cd_outb(uint16_t port, uint8_t val)
{
    if ((port & 0x3fe) == HDC_SECONDARY_SIDE)
        devctl_writeb(port, val, port_priv);
    else
        port_writeb(port, val, port_priv);
}

void ref_cd_outw(uint16_t port, uint16_t val) { port_writew(port, val, port_priv); }
void ref_cd_outl(uint16_t port, uint32_t val) { port_writel(port, val, port_priv); }

static pc_timer_t *device_timer(void)
{
    for (int d = REF_CD_CHANNEL; d < REF_CD_CHANNEL + 2; d++)
        if (ide_drives[d]->timer.flags & TIMER_ENABLED)
            return &ide_drives[d]->timer;
    return NULL;
}

int ref_cd_device_pending(void) { return device_timer() != NULL; }
double ref_cd_device_delay(void) { return device_timer() != NULL ? device_timer()->period : 0.0; }
int ref_cd_board_pending(void) { return (ide_boards[REF_CD_BOARD]->timer.flags & TIMER_ENABLED) != 0; }
double ref_cd_board_delay(void) { return ref_cd_board_pending() ? ide_boards[REF_CD_BOARD]->timer.period : 0.0; }

static void fire(pc_timer_t *timer)
{
    timer->flags &= ~TIMER_ENABLED;
    timer->callback(timer->priv);
}

void ref_cd_fire_device(void)
{
    pc_timer_t *timer = device_timer();
    if (timer != NULL)
        fire(timer);
}

void ref_cd_fire_board(void)
{
    if (ref_cd_board_pending())
        fire(&ide_boards[REF_CD_BOARD]->timer);
}

void ref_cd_memory(uint8_t *mem, uint32_t kib)
{
    memory   = mem;
    mem_size = kib;
}

uint8_t ref_cd_bm_inb(int port) { return sff_bus_master_read(port & 7, &bus_master[(port >> 3) & 1]); }
void ref_cd_bm_outb(int port, uint8_t val) { sff_bus_master_write(port & 7, val, &bus_master[(port >> 3) & 1]); }
int ref_cd_bm_active(void) { return bus_master[1].status & 1; }

int ref_cd_irq(void)
{
    const ide_board_t *board = ide_boards[REF_CD_BOARD];
    return !(board->devctl & 2) && ide_drives[board->cur_dev]->irqstat;
}

int ref_cd_status(void)
{
    const ide_board_t *board = ide_boards[REF_CD_BOARD];
    return ide_status(ide_drives[board->cur_dev], ide_drives[board->cur_dev ^ 1], board->cur_dev);
}

int ref_cd_error(void)
{
    const ide_t *ide = selected_drive();
    return ide->type == IDE_NONE ? 0x7f : ide->tf->error;
}

int ref_cd_command(void) { return ide_drives[REF_CD_CHANNEL]->command; }
int ref_cd_phase(void) { return selected_drive()->tf->secount; }
int ref_cd_byte_count(void) { return selected_drive()->tf->cylinder; }
int ref_cd_selected(void) { return ide_boards[REF_CD_BOARD]->cur_dev & 1; }
int ref_cd_packet_status(void) { return cd()->packet_status; }
int ref_cd_sense_key(void) { return cd()->sense[2] & 0x0f; }
int ref_cd_asc(void) { return cd()->sense[12]; }
int ref_cd_ascq(void) { return cd()->sense[13]; }
int ref_cd_unit_attention(void) { return cd()->unit_attention; }
int ref_cd_media_status(void) { return cdrom[0].cd_status; }

/* sound_cd_thread(): it asks only a playing drive, CD_BUFLEN * 2 samples at
 * a time; here the caller picks the amount, in pieces the drive's buffer
 * holds. */
int ref_cd_audio(int16_t *out, int frames)
{
    int playing = 1;

    while (frames > 0) {
        const int n = frames > 1176 ? 1176 : frames;

        if (cdrom[0].cd_status != CD_STATUS_PLAYING ||
            !cdrom_audio_callback(&cdrom[0], out, n * 2)) {
            if (cdrom[0].cd_status != CD_STATUS_PLAYING)
                memset(out, 0, (size_t) n * 4);
            playing = 0;
        }
        out += n * 2;
        frames -= n;
    }
    return playing;
}
