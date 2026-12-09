/* A model of the FP-486 ports FP486.EXE uses, for tests on Linux.
 *
 * The SD engine (rtl/storage/sd_disk.sv) works on the card image named by
 * FP486_CARD; its slots, locks and boot word persist in FP486_STATE between
 * runs, as they do on the board between programs. The CD drive's
 * configuration stream goes to FP486_CD_LOG. The Sound Blaster
 * configuration register keeps its value in the state file too.
 */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "../hw.h"

static FILE *card;
static u32 card_sectors_;
static struct {
    u32 base[3], count[3], read_only[3], locked[3], boot, sb_config;
} state = { .sb_config = 0x5156 };
static u32 reg_lba, reg_count, status;
static u32 command, pending, pointer;
static u8 buffer[32 * 512];
static FILE *cd_log;

static void save_state(void)
{
    const char *path = getenv("FP486_STATE");
    FILE *f = path ? fopen(path, "wb") : NULL;
    if (f) {
        fwrite(&state, sizeof(state), 1, f);
        fclose(f);
    }
}

static void host_init(void)
{
    const char *path;
    FILE *f;
    if (card)
        return;
    path = getenv("FP486_CARD");
    card = path ? fopen(path, "r+b") : NULL;
    if (!card) {
        fprintf(stderr, "host: FP486_CARD must name a card image\n");
        exit(99);
    }
    fseek(card, 0, SEEK_END);
    card_sectors_ = (u32)(ftell(card) / 512);
    path = getenv("FP486_STATE");
    f = path ? fopen(path, "rb") : NULL;
    if (f) {
        if (fread(&state, sizeof(state), 1, f) != 1)
            fprintf(stderr, "host: short state file\n");
        fclose(f);
    }
    path = getenv("FP486_CD_LOG");
    cd_log = path ? fopen(path, "a") : NULL;
    atexit(save_state);
    status = SD_READY;
}

static void finish(u32 error)
{
    status = (status & SD_READY) | error << 8;
}

static void run(u32 control)
{
    u32 cmd = control & 7, slot = control >> 3 & 3, s, end = reg_lba + reg_count;
    command = cmd;
    switch (cmd) {
    case SD_READ_CARD:
    case SD_WRITE_CARD:
        if (!reg_count || reg_count > 32 || end > card_sectors_ || end < reg_lba) {
            finish(SD_E_INVALID);
            return;
        }
        if (cmd == SD_WRITE_CARD)
            for (s = 0; s < 3; s++)
                if (state.count[s] && reg_lba < state.base[s] + state.count[s] && state.base[s] < end) {
                    if (getenv("FP486_TRACE"))
                        fprintf(stderr, "host: refused %u+%u, slot %u at %u+%u\n", reg_lba, reg_count, s,
                                state.base[s], state.count[s]);
                    finish(SD_E_PROTECTED);
                    return;
                }
        pending = reg_count * 512;
        pointer = 0;
        if (cmd == SD_READ_CARD) {
            fseek(card, (long)reg_lba * 512, SEEK_SET);
            if (fread(buffer, 1, pending, card) != pending)
                memset(buffer, 0, pending);
            status = SD_READY | SD_READ_DATA;
        } else
            status = SD_READY | SD_WRITE_DATA;
        return;
    case SD_MOUNT_IMAGE:
        if (slot == 3) {
            finish(SD_E_INVALID);
            return;
        }
        if (state.locked[slot]) {
            finish(SD_E_LOCKED);
            return;
        }
        state.base[slot] = reg_count ? reg_lba : 0;
        state.count[slot] = reg_count;
        state.read_only[slot] = (control & SD_READ_ONLY) != 0;
        finish(0);
        if (reg_count)
            status |= SD_MOUNTED;
        return;
    case SD_QUERY_SLOT:
        reg_lba = state.base[slot];
        reg_count = state.count[slot];
        finish(0);
        status |= (state.count[slot] ? SD_MOUNTED : 0) | (state.read_only[slot] ? SD_IS_READ_ONLY : 0) |
                  (state.locked[slot] ? SD_LOCKED : 0);
        return;
    case SD_LOCK_SLOT:
        state.locked[slot] = 1;
        finish(0);
        return;
    default:
        finish(SD_E_INVALID);
    }
}

unsigned in32(unsigned port)
{
    host_init();
    switch (port) {
    case SD_CONTROL: return status;
    case SD_LBA: return reg_lba;
    case SD_COUNT: return reg_count;
    case SD_LAST: return card_sectors_ - 1;
    case SD_CLOCK: return 25000000;
    case SD_BOOT: return state.boot;
    case CD_CONFIG: return CD_MAGIC;
    case SYNTH_ID: return 0;
    }
    return 0xffffffffu;
}

void out32(unsigned port, unsigned value)
{
    host_init();
    switch (port) {
    case SD_CONTROL: run(value); break;
    case SD_LBA: reg_lba = value; break;
    case SD_COUNT: reg_count = value; break;
    case SD_BOOT: state.boot = value; break;
    case CD_CONFIG: if (cd_log) fprintf(cd_log, "cmd %u\n", value); break;
    case CD_DATA: if (cd_log) fprintf(cd_log, "  %u\n", value); break;
    }
}

void in_block(unsigned port, void *data, unsigned count)
{
    (void)port;
    if (command != SD_READ_CARD || count * 4 > pending - pointer) {
        fprintf(stderr, "host: bad data read\n");
        exit(98);
    }
    memcpy(data, buffer + pointer, count * 4);
    pointer += count * 4;
    if (pointer == pending)
        status = SD_READY;
}

void out_block(unsigned port, const void *data, unsigned count)
{
    (void)port;
    if (command != SD_WRITE_CARD || count * 4 > pending - pointer) {
        fprintf(stderr, "host: bad data write\n");
        exit(98);
    }
    memcpy(buffer + pointer, data, count * 4);
    pointer += count * 4;
    if (pointer == pending) {
        fseek(card, (long)reg_lba * 512, SEEK_SET);
        fwrite(buffer, 1, pending, card);
        fflush(card);
        status = SD_READY;
    }
}

unsigned inp(unsigned port)
{
    if (port == PICO_STATUS)
        return 0x11;
    if (port == DSP_STATUS)
        return 0x80;
    if (port == DSP_READ)
        return 0xaa;
    return 0xff;
}

void outp(unsigned port, unsigned value)
{
    if (port == KBC_COMMAND && value == 0xfe) {
        printf("[reboot]\n");
        exit(0);
    }
}

unsigned inpw(unsigned port)
{
    host_init();
    return port == SB_CONFIG ? state.sb_config : 0xffff;
}

void outpw(unsigned port, unsigned value)
{
    host_init();
    if (port == SB_CONFIG)
        state.sb_config = value;
}

unsigned host_ticks(void)
{
    static unsigned ticks;
    return ticks += 5;
}

char *strupr(char *s)
{
    char *p;
    for (p = s; *p; p++)
        if (*p >= 'a' && *p <= 'z')
            *p -= 32;
    return s;
}
