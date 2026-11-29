/* SC55.EXE: loads a packed SC-55 ROM image into the FP-486 board's SC-55
 * and starts it.
 *
 *   SC55 file [/M:n] [/L:n] [/NV]   upload, verify and start
 *   SC55 /STOP                      stop the SC-55
 *   SC55 /STATUS                    show its state
 *
 * The file is the 4 MiB image written by rtl/audio/sc55/sim/roms.py from
 * your own ROM dumps. Its last 16 bytes name the model, which /M:n
 * overrides (0 Mk I, 1 Mk II, 2 ST). /L:n sets the Sound Blaster Pro line
 * volume, 0-7, default 6. /NV skips the read-back check.
 *
 * Built with Open Watcom for 16-bit DOS. The upload uses 32-bit port
 * instructions and needs a 386 or later, which the 486 is.
 */
#include <conio.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define PORT_ID      0x530
#define PORT_CONTROL 0x534
#define PORT_ADDRESS 0x538
#define PORT_DATA    0x53c
#define MIXER_INDEX  0x224
#define MIXER_DATA   0x225

#define ID_SC55   0x35354353UL
#define WINDOW    0x400000UL
#define CHUNK     16384u
#define INFO      0x80000000UL

#define ST_RUN      0x01
#define ST_RUNNING  0x08
#define ST_LOADING  0x10
#define ST_H8_FAULT 0x20
#define ST_SUB_FAULT 0x40
#define ST_REFUSED  0x80

unsigned long in32(unsigned port);
#pragma aux in32 = \
    ".386" \
    "in eax, dx" \
    "mov edx, eax" \
    "shr edx, 16" \
    parm [dx] value [dx ax] modify [ax dx];

void out32(unsigned port, unsigned low, unsigned high);
#pragma aux out32 = \
    ".386" \
    "shl ebx, 16" \
    "mov bx, ax" \
    "mov eax, ebx" \
    "out dx, eax" \
    parm [dx] [ax] [bx] modify [ax bx];

/* Writes count dwords from DS:SI to the port. */
void out_block(unsigned port, void *buffer, unsigned count);
#pragma aux out_block = \
    ".386" \
    "rep outsd" \
    parm [dx] [si] [cx] modify [si cx];

/* Reads count dwords from the port to DS:DI. */
void in_block(unsigned port, void *buffer, unsigned count);
#pragma aux in_block = \
    ".386" \
    "push es" \
    "push ds" \
    "pop es" \
    "rep insd" \
    "pop es" \
    parm [dx] [di] [cx] modify [di cx];

static unsigned char buffer[CHUNK], check[CHUNK];
static const char *models[] = { "Mk I", "Mk II", "ST" };

static void write32(unsigned port, unsigned long value)
{
    out32(port, (unsigned)value, (unsigned)(value >> 16));
}

static unsigned status(void)
{
    return (unsigned)(in32(PORT_CONTROL) & 0xff);
}

static unsigned long info(unsigned index)
{
    write32(PORT_ADDRESS, INFO + 4ul * index);
    return in32(PORT_DATA);
}

static int stop(void)
{
    unsigned long spins = 0;
    write32(PORT_CONTROL, (status() & 6));
    while (status() & (ST_RUNNING | ST_LOADING))
        if (++spins > 10000000ul) {
            puts("The SC-55 did not stop.");
            return 0;
        }
    return 1;
}

static void show_status(void)
{
    unsigned s = status(), model = (s >> 1) & 3;
    printf("SC-55 %s, model %s%s%s%s\n",
           s & ST_RUNNING ? "running" : s & ST_LOADING ? "starting" : "stopped",
           models[model > 2 ? 2 : model],
           s & ST_H8_FAULT ? ", H8 fault" : "", s & ST_SUB_FAULT ? ", sub-CPU fault" : "",
           s & ST_REFUSED ? ", a write was refused while running" : "");
    if (s & ST_H8_FAULT)
        printf("H8 fault at %06lX\n", info(1));
    if (s & ST_SUB_FAULT)
        printf("Sub-CPU fault at %04lX\n", info(2));
    printf("ROM window at %08lX, interface version %lu\n", info(0), info(5));
    printf("%lu skipped synthesis frames, %lu MIDI bytes refused\n", info(3), info(4));
}

static int upload(FILE *file, int verify)
{
    unsigned long offset;
    write32(PORT_ADDRESS, 0);
    for (offset = 0; offset < WINDOW; offset += CHUNK) {
        if (fread(buffer, 1, CHUNK, file) != CHUNK) {
            puts("Read error.");
            return 0;
        }
        out_block(PORT_DATA, buffer, CHUNK / 4);
        if ((offset & 0x3ffffful) == 0)
            printf("\rUploading %3lu%%", offset * 100 / WINDOW);
    }
    printf("\rUploaded 4 MiB.    \n");
    if (status() & ST_REFUSED) {
        puts("The SC-55 refused the upload.");
        return 0;
    }
    if (!verify)
        return 1;
    rewind(file);
    write32(PORT_ADDRESS, 0);
    for (offset = 0; offset < WINDOW; offset += CHUNK) {
        if (fread(buffer, 1, CHUNK, file) != CHUNK) {
            puts("Read error.");
            return 0;
        }
        in_block(PORT_DATA, check, CHUNK / 4);
        if (memcmp(buffer, check, CHUNK) != 0) {
            printf("\nVerify failed near offset %06lX.\n", offset);
            return 0;
        }
        if ((offset & 0x3ffffful) == 0)
            printf("\rVerifying %3lu%%", offset * 100 / WINDOW);
    }
    printf("\rVerified.          \n");
    return 1;
}

int main(int argc, char **argv)
{
    const char *name = NULL;
    int model = -1, line = 6, verify = 1, i;
    unsigned long spins;
    FILE *file;
    unsigned char header[16];

    if (in32(PORT_ID) != ID_SC55) {
        puts("No FP-486 SC-55 found at 530h.");
        return 1;
    }
    for (i = 1; i < argc; ++i) {
        if (stricmp(argv[i], "/STATUS") == 0) {
            show_status();
            return 0;
        } else if (stricmp(argv[i], "/STOP") == 0) {
            return stop() ? 0 : 1;
        } else if (strnicmp(argv[i], "/M:", 3) == 0) {
            model = atoi(argv[i] + 3);
        } else if (strnicmp(argv[i], "/L:", 3) == 0) {
            line = atoi(argv[i] + 3);
        } else if (stricmp(argv[i], "/NV") == 0) {
            verify = 0;
        } else if (argv[i][0] == '/') {
            printf("Unknown option %s\n", argv[i]);
            return 1;
        } else {
            name = argv[i];
        }
    }
    if (name == NULL) {
        puts("Usage: SC55 file [/M:n] [/L:n] [/NV] | SC55 /STATUS | SC55 /STOP");
        return 1;
    }
    if (line < 0 || line > 7 || model > 2) {
        puts("/L takes 0-7 and /M takes 0-2.");
        return 1;
    }
    file = fopen(name, "rb");
    if (file == NULL) {
        printf("Cannot open %s\n", name);
        return 1;
    }
    if (fseek(file, (long)WINDOW - 16, SEEK_SET) != 0 || fread(header, 1, 16, file) != 16 ||
        fseek(file, 0, SEEK_END) != 0 || ftell(file) != (long)WINDOW) {
        puts("The image must be the 4 MiB file written by roms.py.");
        return 1;
    }
    if (model < 0) {
        if (memcmp(header, "SC55PACK", 8) != 0 || header[8] > 2) {
            puts("The image has no model header. Give the model with /M:n.");
            return 1;
        }
        model = header[8];
    }
    rewind(file);

    if (!stop())
        return 1;
    write32(PORT_CONTROL, 0x80 | (unsigned)model << 1);
    if (!upload(file, verify)) {
        fclose(file);
        return 1;
    }
    fclose(file);

    /* Line volume, left and right in the CT1345 register format. */
    outp(MIXER_INDEX, 0x2e);
    outp(MIXER_DATA, (line << 5) | (line << 1));

    write32(PORT_CONTROL, ST_RUN | (unsigned)model << 1);
    for (spins = 0; !(status() & ST_RUNNING); ++spins)
        if (spins > 10000000ul) {
            puts("The SC-55 did not start.");
            return 1;
        }
    printf("SC-55 %s running. MIDI goes to the MPU-401 at 330h or Sound Blaster MIDI.\n", models[model]);
    return 0;
}
