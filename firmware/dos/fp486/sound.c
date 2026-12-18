/* The Sound Blaster's card type and resources (52Ch), and the Roland synth
 * host (530h). */
#include <ctype.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "card.h"
#include "cfg.h"
#include "fp486.h"

/* ---- Sound Blaster -------------------------------------------------------- */

static const char *card_name(unsigned type)
{
    switch (type) {
    case 3: return "Sound Blaster 2.0";
    case 4: return "Sound Blaster Pro 2";
    case 6: return "Sound Blaster 16";
    default: return "unknown card";
    }
}

static int sb_valid(char option, unsigned value)
{
    switch (option) {
    case 'T': return value == 3 || value == 4 || value == 6;
    case 'I': return value == 2 || value == 5 || value == 7 || value == 10;
    case 'D': return value == 0 || value == 1 || value == 3;
    case 'H': return value == 0 || value == 1 || value == 3 || (value >= 5 && value <= 7);
    }
    return 0;
}

static int reset_dsp(void)
{
    u32 spins;
    outp(DSP_RESET, 1);
    for (spins = 0; spins < 1000; ++spins)
        inp(DSP_RESET);
    outp(DSP_RESET, 0);
    for (spins = 0; spins < 100000; ++spins)
        if ((inp(DSP_STATUS) & 0x80) && inp(DSP_READ) == 0xaa)
            return 1;
    return 0;
}

static void show_blaster(unsigned config, int with_set)
{
    unsigned type = config & 0xf, irq = config >> 4 & 0xf, dma = config >> 8 & 0xf, hdma = config >> 12 & 0xf;
    out("%s at 220h, IRQ %u, DMA %u", card_name(type), irq, dma);
    if (type == 6)
        out(hdma == dma ? ", 16-bit samples over DMA %u" : ", high DMA %u", hdma);
    out("\n%sBLASTER=A220 I%u D%u", with_set ? "SET " : "           ", irq, dma);
    if (type == 6)
        out(" H%u", hdma);
    out(" P330 T%u\n", type);
}

void show_sound(void)
{
    out("Sound      ");
    show_blaster(inpw(SB_CONFIG), 0);
}

/* Setup can override individual resources at POST. Keep just those
 * overrides in sync. Without a startup file the FPGA retains the choice. */
int sb_configure(unsigned config)
{
    static const char *const keys[] = { "SB_TYPE", "SB_IRQ", "SB_DMA", "SB_HDMA" };
    int i;
    const char *error = cfg_load();
    if (!error) {
        for (i = 0; i < 4; i++) {
            unsigned n = config >> (4 * i) & 15;
            char text[8];
            const char *value, *saved = cfg_get(keys[i]);
            if (!saved)
                continue;
            sprintf(text, "%u", n);
            value = i == 3 && n < 4 ? "Shared" : text;
            if (stricmp(saved, value))
                cfg_set(keys[i], value);
        }
        error = cfg_save();
        if (error) {
            cfg_forget();
            out("%s: %s\n", CFG_NAME, error);
            return 1;
        }
    }
    outpw(SB_CONFIG, config);
    return 0;
}

int cmd_sb(int argc, char **argv)
{
    unsigned config = inpw(SB_CONFIG);
    int i, changed = 0;
    for (i = 0; i < argc; ++i) {
        const char *arg = argv[i];
        char option, *end;
        unsigned long value;
        if (arg[0] != '/' || !arg[1] || arg[2] != ':')
            return usage_error(arg);
        option = (char)toupper((unsigned char)arg[1]);
        value = strtoul(arg + 3, &end, 10);
        if (*end || !sb_valid(option, (unsigned)value))
            return usage_error(arg);
        switch (option) {
        case 'T': config = (config & ~0x000fu) | (unsigned)value; break;
        case 'I': config = (config & ~0x00f0u) | (unsigned)value << 4; break;
        case 'D': config = (config & ~0x0f00u) | (unsigned)value << 8; break;
        case 'H': config = (config & ~0xf000u) | (unsigned)value << 12; break;
        }
        changed = 1;
    }
    if (changed) {
        if (sb_configure(config))
            return 1;
        config = inpw(SB_CONFIG);
        if (!reset_dsp())
            outs("The DSP did not answer its reset.");
    }
    show_blaster(config, 1);
    return 0;
}

/* ---- Synth ------------------------------------------------------------------ */

#define ID_SYNTH  0x544e5953u
#define WINDOW    0x400000u
#define CHUNK     65536u
#define INFO      0x80000000u

enum {
    ST_RUN = 0x001, ST_RUNNING = 0x010, ST_LOADING = 0x020, ST_REFUSED = 0x040,
    ST_HEADER = 0x080, ST_CPU_FAULT = 0x100, ST_SUB_FAULT = 0x200, ST_CLEAR = 0x080,
    ST_NO_SC55 = 0x400, ST_NO_MT32 = 0x800
};

static const char *const models[] = {
    "SC-55 Mk I", "SC-55 Mk II", "SC-55 ST", "unknown model",
    "MT-32 (2.0x)", "CM-32L / LAPC-I", "CM-32LN", "MT-32 (1.0x)"
};

static unsigned synth_status(void)
{
    return in32(SYNTH_CONTROL) & 0x3ff;
}

int synth_present(void)
{
    return in32(SYNTH_ID) == ID_SYNTH;
}

unsigned synth_state(void)
{
    return synth_status();
}

const char *synth_model(unsigned state)
{
    return models[state >> 1 & 7];
}

static u32 synth_info(unsigned index)
{
    out32(SYNTH_ADDRESS, INFO + 4 * index);
    return in32(SYNTH_DATA);
}

static int synth_stop(void)
{
    u32 spins = 0;
    out32(SYNTH_CONTROL, synth_status() & 0x0e);
    while (synth_status() & (ST_RUNNING | ST_LOADING))
        if (++spins > 10000000) {
            outs("The synth did not stop.");
            return 0;
        }
    return 1;
}

void show_synth(void)
{
    unsigned s;
    if (in32(SYNTH_ID) != ID_SYNTH)
        return;
    s = synth_status();
    out("Synth      %s %s%s%s\n", models[s >> 1 & 7],
           s & ST_RUNNING ? "running" : s & ST_LOADING ? "starting" : "stopped",
           s & (ST_CPU_FAULT | ST_SUB_FAULT) ? ", fault (FP486 SYNTH /STATUS)" : "",
           s & ST_HEADER ? ", the image does not match the model" : "");
}

static void synth_details(void)
{
    unsigned s = synth_status(), model = s >> 1 & 7;
    out("%s %s%s%s%s%s\n", models[model],
           s & ST_RUNNING ? "running" : s & ST_LOADING ? "starting" : "stopped",
           s & ST_CPU_FAULT ? ", CPU fault" : "", s & ST_SUB_FAULT ? ", sub-CPU fault" : "",
           s & ST_HEADER ? ", the image does not match the model" : "",
           s & ST_REFUSED ? ", a write was refused while running" : "");
    if ((s & ST_CPU_FAULT) && model < 4)
        out("H8 fault at %06X\n", synth_info(1));
    if (s & ST_SUB_FAULT)
        out("Sub-CPU fault at %04X\n", synth_info(2));
    out("ROM window at %08X, interface version %u\n", synth_info(0), synth_info(5));
    if (model < 4)
        out("%u skipped synthesis frames, ", synth_info(3));
    else
        out("%u partials started late, ", synth_info(6));
    out("%u MIDI bytes refused\n", synth_info(4));
}

/* The image, from DOS or (SD:path) from the card. */
struct source {
    FILE *dos;
    FIL card;
    int open;
};

static const char *source_open(struct source *s, const char *name)
{
    s->dos = NULL;
    s->open = 0;
    if (!strnicmp(name, "SD:", 3)) {
        const char *error = fs_open();
        FRESULT r;
        if (error)
            return error;
        r = f_open(&s->card, name + 3, FA_READ);
        if (r != FR_OK)
            return fs_error(r);
        s->open = 1;
        return f_size(&s->card) == WINDOW ? NULL : "not 4 MiB";
    }
    s->dos = fopen(name, "rb");
    if (!s->dos)
        return "cannot open it";
    s->open = 1;
    fseek(s->dos, 0, SEEK_END);
    return ftell(s->dos) == (long)WINDOW ? NULL : "not 4 MiB";
}

static int source_read(struct source *s, u32 offset, void *buffer, u32 bytes)
{
    UINT got;
    if (s->dos)
        return !fseek(s->dos, (long)offset, SEEK_SET) && fread(buffer, 1, bytes, s->dos) == bytes;
    return f_lseek(&s->card, offset) == FR_OK && f_read(&s->card, buffer, bytes, &got) == FR_OK && got == bytes;
}

static void source_close(struct source *s)
{
    if (!s->open)
        return;
    s->open = 0;
    if (s->dos)
        fclose(s->dos);
    else
        f_close(&s->card);
}

static int synth_upload(struct source *src, u8 *buffer, u8 *check, int verify)
{
    u32 offset;
    out32(SYNTH_ADDRESS, 0);
    for (offset = 0; offset < WINDOW; offset += CHUNK) {
        if (copy_stopped()) {
            outs("\nStopped.");
            return 0;
        }
        if (!source_read(src, offset, buffer, CHUNK)) {
            outs("\nRead error.");
            return 0;
        }
        out_block(SYNTH_DATA, buffer, CHUNK / 4);
        out("\rUploading %3u%%", offset * 100 / WINDOW);
    }
    out("\rUploaded 4 MiB.    \n");
    if (synth_status() & ST_REFUSED) {
        outs("The synth refused the upload.");
        return 0;
    }
    if (!verify)
        return 1;
    out32(SYNTH_ADDRESS, 0);
    for (offset = 0; offset < WINDOW; offset += CHUNK) {
        if (!source_read(src, offset, buffer, CHUNK)) {
            outs("\nRead error.");
            return 0;
        }
        in_block(SYNTH_DATA, check, CHUNK / 4);
        if (memcmp(buffer, check, CHUNK)) {
            out("\nVerify failed near offset %06X.\n", offset);
            return 0;
        }
        out("\rVerifying %3u%%", offset * 100 / WINDOW);
    }
    out("\rVerified.          \n");
    return 1;
}

int cmd_synth(int argc, char **argv)
{
    static struct source src;
    const char *name = NULL, *error;
    int line = 6, verify = 1, i, ok;
    unsigned model;
    u32 spins;
    u8 header[16], *buffer, *check;

    if (in32(SYNTH_ID) != ID_SYNTH) {
        outs("No FP-486 synth host found at 530h.");
        return 1;
    }
    for (i = 0; i < argc; ++i)
        if (!stricmp(argv[i], "/STATUS")) {
            synth_details();
            return 0;
        } else if (!stricmp(argv[i], "/STOP"))
            return synth_stop() ? 0 : 1;
        else if (!strnicmp(argv[i], "/L:", 3) && argv[i][3] >= '0' && argv[i][3] <= '7' && !argv[i][4])
            line = argv[i][3] - '0';
        else if (!stricmp(argv[i], "/NV"))
            verify = 0;
        else if (argv[i][0] == '/' || name)
            return usage_error(argv[i]);
        else
            name = argv[i];
    if (!name) {
        synth_details();
        return 0;
    }
    error = source_open(&src, name);
    if (!error && (!source_read(&src, WINDOW - 16, header, 16) || memcmp(header, "FP486ROM", 8) ||
                   header[8] > 7 || header[8] == 3))
        error = "not an image written by tools/synth_pack.py";
    if (error) {
        out("%s: %s\n", name, error);
        source_close(&src);
        return 1;
    }
    model = header[8];
    if (in32(SYNTH_CONTROL) & (model < 4 ? ST_NO_SC55 : ST_NO_MT32)) {
        out("This FPGA build does not include %s.\n", models[model]);
        source_close(&src);
        return 1;
    }
    buffer = malloc(CHUNK);
    check = malloc(CHUNK);
    ok = buffer && check && synth_stop();
    if (ok) {
        out32(SYNTH_CONTROL, ST_CLEAR | model << 1);
        ok = synth_upload(&src, buffer, check, verify);
    }
    source_close(&src);
    free(buffer);
    free(check);
    if (!ok)
        return 1;

    /* Line volume, left and right in the CT1345 register format; in a GUI OS
       the sound driver owns the mixer. */
#ifdef FP486_GUI
    (void)line;
#else
    outp(MIXER_INDEX, 0x2e);
    outp(MIXER_DATA, line << 5 | line << 1);
#endif

    out32(SYNTH_CONTROL, ST_RUN | model << 1);
    for (spins = 0; !(synth_status() & ST_RUNNING); ++spins) {
        if (synth_status() & ST_HEADER) {
            outs("The board refused the image: its header does not match the model.");
            return 1;
        }
        if (spins > 10000000) {
            outs("The synth did not start.");
            return 1;
        }
    }
    out("%s running. MIDI goes to the MPU-401 at 330h or Sound Blaster MIDI.\n", models[model]);
    return 0;
}
