/* The CD-ROM drive firmware's shared declarations.
 *
 * The firmware is a C transliteration of 86Box v6.0 (commit 4fef696a4eead1d55a28d6ac0e5bd2864e5454da):
 * src/disk/hdc_ide.c, src/disk/hdc_ide_sff8038i.c, src/scsi/scsi_cdrom.c,
 * src/cdrom/cdrom.c and src/cdrom/cdrom_image.c, by Sarah Walker, Miran Grca,
 * Fred N. van Kempen, TheCollector1995, Cacodemon345, RichardG and the other
 * 86Box authors, cut down to the one configuration this drive has: an ATAPI
 * CD-ROM (86Box drive type 0, "86cd", 8x) as the master on the secondary
 * channel of a PIIX3, whose SFF-8038i bus master is in legacy IRQ mode, with
 * no slave (86Box's ATAPI shadow answers for it).
 *
 * SPDX-License-Identifier: GPL-2.0-or-later
 */
#ifndef CD_FW_H
#define CD_FW_H

#include <stddef.h>
#include <stdint.h>

#include "hal.h"

/* ---- lib.c ---------------------------------------------------------------- */
void    *memset(void *d, int c, size_t n);
void    *memcpy(void *d, const void *s, size_t n);
void    *memmove(void *d, const void *s, size_t n);
int      memcmp(const void *a, const void *b, size_t n);
size_t   strlen(const char *s);
uint64_t u64_divmod(uint64_t n, uint32_t d, uint32_t *rem);
uint32_t edc_crc32(uint32_t crc, const uint8_t *p, uint32_t n);
void     ecc_block(uint8_t *parity, const uint8_t *data, uint32_t major_count,
                   uint32_t minor_count, uint32_t major_mult, uint32_t minor_inc, int m2f1);

#define MIN(a, b) ((a) < (b) ? (a) : (b))
#define ABS(x)    ((x) > 0 ? (x) : -(x))
#define MSFtoLBA(m, s, f) ((((m) * 60 + (s)) * 75) + (f))
static inline int bin2bcd(int x) { return (x % 10) | ((x / 10) << 4); }
static inline int bcd2bin(int x) { return (x >> 4) * 10 + (x & 0x0f); }
/* FRAMES_TO_MSF: the frame count is taken as a uint64_t, as 86Box does. */
void frames_to_msf(uint64_t value, int *m, int *s, int *f);

/* ---- Timers (main.c) ------------------------------------------------------ */
/* 86Box's timer periods are doubles in microseconds; here they are 64-bit
   nanoseconds, and the hardware timer waits the period rounded up to whole
   microseconds (at least one). */
typedef struct {
    uint8_t  armed;
    uint32_t deadline;  /* R_USEC */
    uint64_t period;    /* ns, for the test bench */
} fw_timer_t;
void timer_on(fw_timer_t *t, uint64_t ns);
void timer_stop(fw_timer_t *t);
#define US(x) ((uint64_t) (x) * 1000u)

/* ---- The IDE channel (ide.c) ---------------------------------------------- */
#define ERR_STAT  0x01
#define DRQ_STAT  0x08
#define DSC_STAT  0x10
#define DWF_STAT  0x20
#define DRDY_STAT 0x40
#define READY_STAT 0x40
#define BSY_STAT  0x80
#define BUSY_STAT 0x80
#define ABRT_ERR  0x04

#define IDE_NONE         0
#define IDE_ATAPI        2
#define IDE_SHADOW       4
#define IDE_ATAPI_SHADOW 6

typedef struct ide_tf_t {
    union { uint8_t cylprecomp; uint8_t features; };
    union { uint8_t secount; uint8_t phase; };
    union { uint16_t cylinder; uint16_t request_length; };
    union { uint8_t atastat; uint8_t status; };
    uint8_t  error;
    uint8_t  sector;
    uint8_t  drvsel;
    uint32_t pos;
} ide_tf_t;

typedef struct ide_t {
    uint8_t    selected;
    uint8_t    command;
    uint8_t    type;
    uint8_t    irqstat;
    uint8_t    service;
    uint8_t    reset;
    int        mdma_mode;
    ide_tf_t  *tf;
    fw_timer_t timer;
} ide_t;

typedef struct ide_board_t {
    uint8_t    devctl;
    uint8_t    diag;
    int        cur_dev;    /* 0 master, 1 slave */
    fw_timer_t timer;
} ide_board_t;

extern ide_t       ide_drives[2];
extern ide_board_t ide_board;
extern ide_tf_t    ide_tf;
extern uint16_t    ide_buffer[256];

void     ide_init(void);
void     sff_init(void);
void     ide_set_callback(ide_t *ide, uint64_t ns);
void     ide_callback(ide_t *ide);
void     ide_board_callback(void);
uint8_t  ide_readb(uint16_t addr);
uint16_t ide_readw(uint16_t addr);
uint32_t ide_readl(uint16_t addr);
void     ide_writeb(uint16_t addr, uint8_t val);
void     ide_writew(uint16_t addr, uint16_t val);
void     ide_writel(uint16_t addr, uint32_t val);
uint8_t  ide_read_alt_status(uint16_t addr);
void     ide_write_devctl(uint16_t addr, uint8_t val);
uint64_t ide_get_xfer_time(const ide_t *ide, uint32_t size);
void     ide_padstr(uint16_t *buf, int word, const char *src, int len);
void     ide_padstr8(uint32_t pos, int buf_size, const char *src);
int      ide_irq_line(void);
extern uint32_t ide_irq_raises;
void     ide_irq_lower_selected(void);
int      ide_pio_fast_ok(void);

/* ---- The bus master (sff.c) ----------------------------------------------- */
typedef struct sff8038i_t {
    uint8_t  command, status, ptr0, dma_mode;
    uint32_t ptr, ptr_cur, addr, count, eot;
    uint8_t  fetch; /* the first PRD is still to be read */
} sff8038i_t;
extern sff8038i_t sff;
uint8_t sff_bus_master_read(uint16_t port);
void    sff_bus_master_write(uint16_t port, uint8_t val);
int     sff_bus_master_dma(uint32_t vpos, int transfer_length, int total_length, int out);
void    sff_bus_master_set_irq(uint8_t status);

/* ---- The drive (cdrom.c, image.c) ---------------------------------------- */
#define CD_STATUS_EMPTY             0
#define CD_STATUS_DATA_ONLY         1
#define CD_STATUS_DVD               2
#define CD_STATUS_PAUSED            4
#define CD_STATUS_PLAYING           5
#define CD_STATUS_STOPPED           6
#define CD_STATUS_PLAYING_COMPLETED 7
#define CD_STATUS_HOLD              8
#define CD_STATUS_DVD_REJECTED      16
#define CD_STATUS_HAS_AUDIO         0xc
#define CD_STATUS_MASK              0x1f
#define CD_STATUS_TRANSITION        0x40

#define CD_TRACK_NORMAL    0x00
#define CD_TRACK_AUDIO     0x08
#define CD_TRACK_XA        0x20
#define CD_TRACK_MODE_MASK 0x30

#define RAW_SECTOR_SIZE 2352
#define CD_BUF_SIZE     (16 * RAW_SECTOR_SIZE)

typedef struct cdrom_t {
    uint8_t  cd_status;
    uint8_t  cur_speed;
    uint8_t  mode2;
    uint8_t  loaded;          /* ops != NULL */
    uint8_t  path_set;        /* image_path[0] != 0 */
    uint8_t  prev_path_set;   /* prev_image_path[0] != 0 */
    int32_t  real_speed;
    uint32_t sound_on;
    uint32_t cdrom_capacity;
    uint32_t leadout;         /* the lead-out's LBA, from the BIOS */
    uint32_t seek_pos;
    uint32_t seek_diff;
    uint32_t cd_end;
    uint32_t sector_size;
    int32_t  cached_sector;
    int32_t  cd_buflen;
    int32_t  cdrom_sector_size;
} cdrom_t;
extern cdrom_t cdrom;

typedef struct track_info_t {
    int     number;
    uint8_t attr, m, s, f;
} track_info_t;

typedef struct subchannel_t {
    uint8_t attr, track, index, abs_m, abs_s, abs_f, rel_m, rel_s, rel_f;
} subchannel_t;

/* image.c: 86Box's cd_image_t for the track list the BIOS sends. */
#define INDEX_NONE   -1
#define INDEX_ZERO   0
#define INDEX_NORMAL 1
typedef struct track_index_t {
    int8_t   type;
    uint32_t start, length;     /* absolute frames */
} track_index_t;
typedef struct track_t {
    uint8_t       session, attr, point, mode, form;
    uint8_t       hmode, hsub0, hsub1; /* the header of a raw data track */
    uint16_t      sector_size;
    track_index_t idx[3];
    uint32_t      file_sector;  /* card sector where the track's file starts */
    int32_t       data_lba;     /* the file's bytes ... */
    uint32_t      data_offset;  /* ... of this LBA begin here */
} track_t;
#define MAX_TRACKS 99
extern track_t  img_tracks[MAX_TRACKS + 3];
extern int      img_tracks_num, img_has_audio;
extern uint32_t img_sub_sector;

/* How image_read_sector makes a sector. */
typedef struct sector_info_t {
    int     track, index;
    uint8_t normal;             /* in the file */
    uint8_t cooked;             /* header made up, the file has user data */
    uint8_t hmode, hsub0, hsub1;
} sector_info_t;

int      image_get_track(uint32_t sector);
void     image_get_track_and_index(uint32_t sector, int *track, int *index);
uint32_t image_region_len(uint32_t sector);
int      image_get_track_info(uint32_t track, int end, track_info_t *ti);
void     image_raw_track(int i, uint8_t *b);
int      image_is_track_pre(uint32_t sector);
uint8_t  image_get_track_type(uint32_t sector);
uint32_t image_get_last_block(void);
int      image_sector_info(uint32_t sector, sector_info_t *si);
void     image_sector_q(uint32_t lba, const sector_info_t *si, uint8_t *q);
void     image_sector_subch(uint32_t lba, const sector_info_t *si, uint8_t *sub);
int      image_sector_data(uint32_t lba, const sector_info_t *si, uint8_t *buf, int ecc);
int      image_sector_file_bytes(uint32_t lba, const sector_info_t *si, uint64_t *addr);
int      image_sector_ready(uint32_t lba, const sector_info_t *si, int need_sub);
int      image_load(void);

/* The configuration ports' track list (main.c fills it). */
typedef struct pend_track_t { uint32_t d[7]; } pend_track_t;
extern pend_track_t pend_tracks[MAX_TRACKS];
extern int          pend_num;
extern uint32_t     pend_sub, pend_leadout;

/* How a READ command's sector is put in the buffer. */
typedef struct rs_how_t {
    uint8_t  audio, mode_id;
    uint16_t flags;
} rs_how_t;

void     cdrom_init(void);
void     cdrom_stop(void);
void     cdrom_seek(uint32_t pos, uint8_t vendor_type);
uint64_t cdrom_seek_time(void);
uint32_t cdrom_msf_to_lba(int sector, int ismsf, int type, uint8_t vendor_type);
int      cdrom_is_track_audio(int sector, int ismsf, int type, uint8_t vendor_type);
int      cdrom_readsector_raw(int sector, int ismsf, int type, int flags, int *len,
                              uint8_t vendor_type, rs_how_t *how, uint32_t *more, int effects);
void     cdrom_readsector_more(uint32_t first_lba, uint32_t n);
int      cdrom_fill_sector(uint32_t lba, const rs_how_t *how, uint32_t len, uint32_t vpos,
                           uint32_t from, uint32_t to);
int      cdrom_read_toc(uint32_t b, int type, uint8_t start_track, int msf, int max_len);
void     cdrom_read_disc_information(uint32_t b);
int      cdrom_read_track_information(const uint8_t *cdb, uint32_t b);
int      cdrom_read_dvd_structure(uint32_t b, uint8_t format);
uint8_t  cdrom_audio_play(uint32_t pos, uint32_t len, int ismsf);
uint8_t  cdrom_audio_scan(uint32_t pos);
void     cdrom_audio_pause_resume(uint8_t resume);
uint8_t  cdrom_get_current_status(void);
void     cdrom_get_current_subchannel(uint32_t b, int msf);
int      cdrom_audio_callback(int16_t *output, int len);
void     cdrom_eject(void);
void     cdrom_reload(void);
void     cdrom_insert_media(void);
int      cdrom_is_empty(void);
void     cdrom_interleave_subch(uint8_t *d, const uint8_t *s);

/* ---- The ATAPI command set (scsi_cdrom.c) --------------------------------- */
#define PHASE_IDLE         0x00
#define PHASE_COMMAND      0x01
#define PHASE_DATA_IN      0x02
#define PHASE_DATA_OUT     0x03
#define PHASE_DATA_IN_DMA  0x04
#define PHASE_DATA_OUT_DMA 0x05
#define PHASE_COMPLETE     0x06
#define PHASE_ERROR        0x80
#define PHASE_NONE         0xff

typedef struct scsi_cdrom_t {
    uint8_t  atapi_cdb[16];
    uint8_t  current_cdb[16];
    uint8_t  sense[256];
    uint8_t  cur_lun;
    uint8_t  sector_type;
    uint8_t  vendor_type;
    uint16_t max_transfer_len;
    uint16_t sector_flags;
    int      requested_blocks;
    int      packet_status;
    int      total_length;
    int      do_page_save;
    int      unit_attention;
    int      request_pos;
    uint32_t buffer_pos;
    uint32_t sector_pos;
    uint32_t sector_len;
    uint32_t packet_len;
    uint32_t block_len;
    uint64_t callback;      /* ns; 0 is 86Box's 0.0 */
    int      was_cached;
    int      toc_cached;
    int      sectors_num;
} scsi_cdrom_t;
extern scsi_cdrom_t scsi_cd;

void     scsi_cdrom_init(void);
void     scsi_cdrom_reset(void);
void     scsi_cdrom_command(const uint8_t *cdb);
void     scsi_cdrom_command_stop(void);
uint8_t  scsi_cdrom_phase_data_out(void);
void     scsi_cdrom_bus_master_error(void);
void     scsi_cdrom_circ_error(void);
void     scsi_cdrom_read(void);
void     scsi_cdrom_stop(void);
void     scsi_cdrom_insert(void);
void     scsi_cdrom_identify(void);
int      scsi_cdrom_get_max(int type);
int      scsi_cdrom_get_timings(int type);
uint32_t scsi_cdrom_get_volume(int channel);
uint32_t scsi_cdrom_get_channel(int channel);

/* ---- The data buffer (main.c) --------------------------------------------- */
/* scsi_cdrom_t's buffer: 86Box allocates it per command and it can be
   megabytes; here it is the 64 KiB ring the host reads at (position mod
   64 KiB). */
extern uint8_t  vb_present;
extern uint32_t vb_sz;
void    vb_alloc(uint32_t len);
void    vb_free(void);
void    vb_w8(uint32_t pos, uint8_t v);
uint8_t vb_r8(uint32_t pos);
void    vb_zero(uint32_t pos, uint32_t len);
void    vb_copy_in(uint32_t pos, const uint8_t *src, uint32_t len);
void    vb_dirty(uint32_t pos, uint32_t len);

/* The read stream: the sectors a READ command has read, in 86Box's terms,
   put in the ring as the host gets to them. */
typedef struct read_stream_t {
    uint8_t  active, ismsf, vendor_type, dma, err;
    int      type, flags;
    uint32_t sector;    /* the next sector (86Box's sector_pos) to put in the ring */
    uint32_t vpos;      /* where it goes */
    uint32_t off;       /* bytes of it already there */
    uint32_t left;      /* sectors from it on that read the same way */
    uint32_t len;       /* their length */
    rs_how_t how;
    uint32_t vend;      /* the buffer_pos 86Box's reads have reached */
} read_stream_t;
extern read_stream_t rs;
void rs_start(uint32_t sector, int ismsf, int type, int flags, uint8_t vendor_type, int dma);
void rs_extend(uint32_t vend);
void rs_stop(void);
int  rs_need(uint32_t end);

/* Card access through the sector cache (main.c). */
int card_read(uint64_t addr, uint8_t *dst, uint32_t len);
void host_wait(void);
int card_ready(uint64_t addr, uint32_t len);
int card_copy_to_ring(uint64_t addr, uint32_t vpos, uint32_t len);
int fw_poll(void);
void fw_init(void);
/* The audio output starts again at the play position (main.c). */
void audio_restart(void);

#endif
