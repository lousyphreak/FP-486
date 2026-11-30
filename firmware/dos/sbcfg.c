/* SBCFG.EXE: selects the FP-486 board's Sound Blaster card type, IRQ and DMA
 * channels, and prints the matching BLASTER setting.
 *
 *   SBCFG                     show the current setting
 *   SBCFG [/T:n] [/I:n] [/D:n] [/H:n]
 *
 * /T: card type as in BLASTER: 3 = Sound Blaster 2.0 (DSP 2.01), 4 = Sound
 *     Blaster Pro 2 (DSP 3.02), 6 = Sound Blaster 16 (DSP 4.05).
 * /I: IRQ 2, 5, 7 or 10.  /D: 8-bit DMA 0, 1 or 3.
 * /H: 16-bit DMA 5, 6 or 7, or the 8-bit channel to move 16-bit samples over
 *     it.
 * The board starts as a Sound Blaster 16 at 220h, IRQ 5, DMA 1, high DMA 5.
 * The setting survives a reboot until the board is powered off. Changing it
 * resets the DSP. The mixer and the MPU-401 at 330h (IRQ 9) are the same for
 * every card type.
 *
 * Built with Open Watcom for 16-bit DOS.
 */
#include <conio.h>
#include <ctype.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define PORT_CONFIG    0x52c
#define PORT_DSP_RESET 0x226
#define PORT_DSP_READ  0x22a
#define PORT_DSP_STATUS 0x22e

static const char *card_name(unsigned type)
{
    switch (type) {
    case 3: return "Sound Blaster 2.0";
    case 4: return "Sound Blaster Pro 2";
    case 6: return "Sound Blaster 16";
    default: return "unknown card";
    }
}

static int valid(char option, unsigned value)
{
    switch (option) {
    case 'T': return value == 3 || value == 4 || value == 6;
    case 'I': return value == 2 || value == 5 || value == 7 || value == 10;
    case 'D': return value == 0 || value == 1 || value == 3;
    case 'H': return value == 0 || value == 1 || value == 3 || (value >= 5 && value <= 7);
    }
    return 0;
}

static void usage(void)
{
    puts("SBCFG [/T:3|4|6] [/I:2|5|7|10] [/D:0|1|3] [/H:5|6|7]\n"
         "  /T card type: 3 SB 2.0, 4 SB Pro 2, 6 SB16\n"
         "  /I IRQ, /D 8-bit DMA, /H 16-bit DMA (or the 8-bit channel)");
}

static int reset_dsp(void)
{
    unsigned long spins;
    outp(PORT_DSP_RESET, 1);
    for (spins = 0; spins < 1000; ++spins)
        inp(PORT_DSP_RESET);
    outp(PORT_DSP_RESET, 0);
    for (spins = 0; spins < 100000ul; ++spins)
        if ((inp(PORT_DSP_STATUS) & 0x80) && inp(PORT_DSP_READ) == 0xaa)
            return 1;
    return 0;
}

int main(int argc, char **argv)
{
    unsigned config = inpw(PORT_CONFIG), type, irq, dma, hdma;
    int i, changed = 0;

    for (i = 1; i < argc; ++i) {
        const char *arg = argv[i];
        char option;
        char *end;
        unsigned long value;
        if ((arg[0] != '/' && arg[0] != '-') || !arg[1] || arg[2] != ':') {
            usage();
            return 2;
        }
        option = (char)toupper((unsigned char)arg[1]);
        value = strtoul(arg + 3, &end, 10);
        if (*end || !valid(option, (unsigned)value)) {
            usage();
            return 2;
        }
        switch (option) {
        case 'T': config = (config & ~0x000fu) | (unsigned)value; break;
        case 'I': config = (config & ~0x00f0u) | (unsigned)value << 4; break;
        case 'D': config = (config & ~0x0f00u) | (unsigned)value << 8; break;
        case 'H': config = (config & ~0xf000u) | (unsigned)value << 12; break;
        }
        changed = 1;
    }
    if (changed) {
        outpw(PORT_CONFIG, config);
        config = inpw(PORT_CONFIG);
        if (!reset_dsp())
            puts("The DSP did not answer its reset.");
    }

    type = config & 0xf;
    irq = (config >> 4) & 0xf;
    dma = (config >> 8) & 0xf;
    hdma = (config >> 12) & 0xf;
    printf("%s at 220h, IRQ %u, DMA %u", card_name(type), irq, dma);
    if (type == 6)
        printf(hdma == dma ? ", 16-bit samples over DMA %u" : ", high DMA %u", hdma);
    printf("\nSET BLASTER=A220 I%u D%u", irq, dma);
    if (type == 6)
        printf(" H%u", hdma);
    printf(" P330 T%u\n", type);
    return 0;
}
