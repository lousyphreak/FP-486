/* The 86Box ATAPI CD-ROM reference as a test bench sees it (see cd_86box.c):
 * one ATAPI CD-ROM drive, the master on the secondary channel of a PIIX3
 * (ports 170h-177h and 376h, IRQ 15) with the SFF-8038i bus master. */
#ifndef CD_REF_H
#define CD_REF_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Power the machine on with this image in the drive (.iso or .cue; NULL or
 * "" for an empty drive), as 86Box's hard reset does. Returns 0 on success,
 * nonzero if 86Box could not open the image (the drive is then empty). */
int ref_cd_init(const char *image_path);

/* Media change while running, through the same paths as 86Box's media menu:
 * eject, and mount (which ejects whatever is in the drive first). */
void ref_cd_eject(void);
int  ref_cd_insert(const char *image_path);

/* The vendor (INQUIRY bytes 8-15) and revision (INQUIRY bytes 32-35 and
 * IDENTIFY words 23-26) of the generic 86Box drive, which 86Box takes from
 * EMU_NAME and EMU_VERSION_EX; NULL keeps the current value. Takes effect
 * at once (86Box reads them on every INQUIRY and IDENTIFY). The model
 * ("86B_CD" plus the drive number, 00) is a literal in 86Box's drive table
 * and cannot be changed. Defaults: "86Box" and "3.50". */
void ref_cd_set_identity(const char *vendor, const char *revision);

/* Port I/O: 170h-177h and 376h (377h reads FFh and ignores writes, as 86Box). */
uint8_t  ref_cd_inb(uint16_t port);
uint16_t ref_cd_inw(uint16_t port);
uint32_t ref_cd_inl(uint16_t port);
void     ref_cd_outb(uint16_t port, uint8_t val);
void     ref_cd_outw(uint16_t port, uint16_t val);
void     ref_cd_outl(uint16_t port, uint32_t val);

/* 86Box's timers, fired by hand. The device timer (ide->timer) runs both
 * the ATA commands and every ATAPI phase: after the 12-byte packet, after
 * each DRQ block and for each DMA chunk, fire it until nothing is pending
 * (or until the host has something to do, such as a DRQ block to move).
 * The board timer finishes a software reset. The delay is what 86Box would
 * have waited, in microseconds. No other 86Box timer exists here: the drive
 * has no seek or audio timer (CD audio is pulled, see ref_cd_audio). */
int    ref_cd_device_pending(void);
double ref_cd_device_delay(void);
void   ref_cd_fire_device(void);
int    ref_cd_board_pending(void);
double ref_cd_board_delay(void);
void   ref_cd_fire_board(void);

/* The bus master: memory of the given size in KiB that it reads and writes
 * (bytes past the end read FFh), and its registers, 0-7 for the primary
 * channel and 8-15 for the secondary one (BMIBA+0..F). */
void    ref_cd_memory(uint8_t *mem, uint32_t kib);
uint8_t ref_cd_bm_inb(int port);
void    ref_cd_bm_outb(int port, uint8_t val);
int     ref_cd_bm_active(void); /* secondary channel's status bit 0 */

/* State, without side effects. */
int ref_cd_irq(void);           /* INTRQ: selected drive's interrupt unless nIEN */
int ref_cd_status(void);        /* what 376h would read now */
int ref_cd_error(void);         /* selected drive's error register */
int ref_cd_command(void);       /* the ATA command being run by the CD-ROM */
int ref_cd_phase(void);         /* interrupt reason / sector count (172h) */
int ref_cd_byte_count(void);    /* byte count (174h/175h) */
int ref_cd_selected(void);      /* 0 master, 1 slave */
/* 86Box's packet phase (scsi_device.h): 00 idle (wants the packet), 01
 * command, 02 data in, 03 data out, 04 data in DMA, 05 data out DMA,
 * 06 complete, 80 error, FF none. */
int ref_cd_packet_status(void);
int ref_cd_sense_key(void);
int ref_cd_asc(void);
int ref_cd_ascq(void);
int ref_cd_unit_attention(void); /* 86Box's state: 0 none, 1 pending, 2 reported */
int ref_cd_media_status(void);   /* cdrom_t.cd_status (CD_STATUS_*) */

/* CD audio as 86Box's sound thread pulls it from the drive while it plays:
 * 16-bit stereo at 44.1 kHz, before 86Box applies the drive's volume and
 * channel selection. Fills frames * 2 samples and returns 1 while playing;
 * when the drive is not playing, fills silence and returns 0. */
int ref_cd_audio(int16_t *out, int frames);

#ifdef __cplusplus
}
#endif

#endif
