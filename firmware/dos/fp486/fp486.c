/* FP486.EXE: the FP-486 board's control program. It reaches the board's
 * hardware directly, and the SD card's own FAT32 volume through the SD
 * engine as the BIOS does: DOS sees the card only through the drives.
 *
 *   FP486                      the setup screen (the state when not on a console)
 *   FP486 INFO                 the board's state
 *   FP486 DIR [dir]            files on the card, images marked
 *   FP486 FDD [path] [/RO] [/S] | /E | /NEXT    drive A's floppy
 *   FP486 CD [path] [/S] [/NW] | /E | /NEXT     the CD-ROM's disc
 *   FP486 HDD path | /NONE     primary master from the next boot on
 *   FP486 HDD2 path | /NONE    primary slave from the next boot on
 *   FP486 BOOT [HDD|FDD|CD] [/ONCE] [/R]        the boot drive
 *   FP486 NEW path size        a new image (not formatted)
 *   FP486 PUT dosfile [cardpath]                copy to the card
 *   FP486 GET cardpath [dosfile]                copy from the card
 *   FP486 FETCH name [path] [/G] [/NET | /USB]   a file from the PC (tools/sdput.py)
 *   FP486 SEND path [name]      a guest file to the PC
 *   FP486 DEL / REN / MD       files on the card
 *   FP486 CFG [KEY=value]      show or change FP486.CFG
 *   FP486 SB [/T:n] [/I:n] [/D:n] [/H:n]        Sound Blaster type and resources
 *   FP486 SYNTH [file|SD:path] [/L:n] [/NV] | /STOP | /STATUS
 *   FP486 VIDEO [size[@Hz]] [/LIST] [/filter] [/CRT] [/60 | /70]    the HDMI output
 *   FP486 PACE [fps [bytes [gap_us [flip]]]] | /OFF | /CAPTURE | /ANALYZE
 *   FP486 WLAN [ssid [key]] [/G|/N] [/NS] | /SCAN | /OFF
 *   FP486 TIME [/SYNC [server] | /ZONE [n|rule]]   the clock from a time server
 *
 * Built with Open Watcom as a 32-bit DOS/32A program.
 */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#ifdef FP486_HOST
#include <unistd.h>
#else
#include <errno.h>
#include <fcntl.h>
#include <io.h>
#include <share.h>
#include <sys/stat.h>
#endif

#include "cfg.h"
#include "fp486.h"
#include "ui.h"

static const struct command {
    const char *name;
    int (*run)(int argc, char **argv);
    const char *help;
} commands[] = {
    { "INFO", cmd_info, "INFO                       the board's state, as text" },
    { "DIR", cmd_dir, "DIR [dir]                  files on the SD card; images are marked" },
    { "FDD", cmd_fdd, "FDD [path] [/RO] [/S]      insert a floppy into drive A (/S: also at boot)\n"
                      "FDD /E [/S] | FDD /NEXT    eject it, or step through FDDLIST" },
    { "CD", cmd_cd, "CD [path] [/S] [/NW]       insert a disc: a .CUE sheet or an ISO image\n"
                    "CD /E [/S] | CD /NEXT      eject it, or step through CDLIST\n"
                    "                           (waits 8 s for DOS to see it; /NW: no wait)" },
    { "HDD", cmd_hdd, "HDD path | /NONE           primary master from the next boot on" },
    { "HDD2", cmd_hdd2, "HDD2 path | /NONE          primary slave from the next boot on" },
    { "BOOT", cmd_boot, "BOOT [HDD|FDD|CD] [/ONCE] [/R]  boot drive; /ONCE: next boot only, /R: restart" },
    { "NEW", cmd_new, "NEW path size              a new image: 720K, 1.44M, 2.88M or e.g. 500M, 2G" },
    { "PUT", cmd_put, "PUT dosfile [cardpath]     copy a file to the card (contiguous)" },
    { "GET", cmd_get, "GET cardpath [dosfile]     copy a file from the card" },
    { "FETCH", cmd_fetch, "FETCH name [path] [/G] [/NET|/USB] [/Y] [/M] [/V]  a file from sdput.py on the PC\n"
                          "                           (/G: guest drive, /Y: replace, /M: mount, /V: verify)" },
    { "SEND", cmd_send, "SEND path [name] [/NET|/USB]  guest file to sdput.py --receive DIR" },
    { "DEL", cmd_del, "DEL path                   delete a file or empty directory on the card" },
    { "REN", cmd_ren, "REN path newpath           rename or move on the card (FP486.CFG follows)" },
    { "MD", cmd_md, "MD dir                     make a directory on the card" },
    { "CFG", cmd_cfg, "CFG [KEY=value ...]        show or change FP486.CFG (KEY= removes a key)" },
    { "SB", cmd_sb, "SB [/T:3|4|6] [/I:2|5|7|10] [/D:0|1|3] [/H:5|6|7]  Sound Blaster type, IRQ, DMA" },
    { "SYNTH", cmd_synth, "SYNTH file|SD:path [/L:n] [/NV]  load and start an MT-32 or SC-55 image\n"
                          "SYNTH /STOP | /STATUS" },
    { "VIDEO", cmd_video, "VIDEO 1920x1080[@60] [/Y]  the HDMI mode, until a reset (/Y: do not ask)\n"
                          "VIDEO /LIST | /ALL         the monitor's modes, or all known ones\n"
                          "VIDEO [/NEAREST|/SHARP|/HQ4X] [/CRT|/NOCRT]  how the picture is scaled\n"
                          "VIDEO [/60 | /70]          70 Hz video modes: in step with HDMI (usual),\n"
                          "                           or at 70 Hz, for games that run too slow" },
    { "PACE", cmd_pace, "PACE [fps [bytes [gap_us [flip]]]]  defaults 8192 4096 1\n"
                        "PACE /OFF                  disable redraw pacing\n"
                        "PACE /CAPTURE              freeze with Ctrl+Alt+F12 during play\n"
                        "PACE /ANALYZE              compare redraw settings after play" },
    { "WLAN", cmd_wlan, "WLAN [ssid [key]] [/G|/N] [/NS]  join or change the saved network\n"
                        "                           /G: b/g (default), /N: b/g/n, /NS: do not save\n"
                        "WLAN /SCAN | WLAN /OFF     networks in range, or leave (and forget) it" },
    { "TIME", cmd_time, "TIME                       the clock, its time zone and time server\n"
                        "TIME /SYNC [server]        set the clock from a time server (NTP_SERVER=\n"
                        "                           in FP486.CFG, else pool.ntp.org) over the WLAN\n"
                        "TIME /ZONE [n | rule]      list the time zones, or pick one (FP486.CFG TZ=)" },
};
#define COMMANDS (int)(sizeof(commands) / sizeof(commands[0]))

static const struct command *current;

static void help(void)
{
    int i;
    outs("FP486 [command]: the FP-486 board. Without a command, the setup screen.\n");
    for (i = 0; i < COMMANDS; i++) {
        const char *h = commands[i].help, *nl;
        while ((nl = strchr(h, '\n')) != NULL) {
            out("  %.*s\n", (int)(nl - h), h);
            h = nl + 1;
        }
        out("  %s\n", h);
    }
    outs("\nPaths on the card use \\ or /, 8.3 or long names. Images must be contiguous;\n"
         "PUT and NEW make them so. Settings saved with /S, HDD, HDD2 and BOOT go to FP486.CFG\n"
         "in the card's root, which the BIOS reads at power-on.");
}

int usage_error(const char *arg)
{
    out("Not understood: %s\n", arg);
    if (current) {
        const char *h = current->help, *nl;
        out("Usage:\n");
        while ((nl = strchr(h, '\n')) != NULL) {
            out("  FP486 %.*s\n", (int)(nl - h), h);
            h = nl + 1;
        }
        out("  FP486 %s\n", h);
    }
    return 2;
}

static void show_card(void)
{
    u32 sectors = card_sectors(), hz = card_clock_hz();
    out("SD card    ");
    if (!card_ready()) {
        outs("not ready");
        return;
    }
    print_size(sectors * 512ull);
    out(", %u.%u MHz", hz / 1000000, hz / 100000 % 10);
    if (fs_open())
        out(", no FAT32 volume");
    else if (cfg_load())
        out(", %s unreadable", CFG_NAME);
    out("\n");
}

static void show_pico(void)
{
    u32 s = inp(PICO_STATUS);
    if (s == 0xff)
        return;
    out("Pico link  %s, HDMI %s, RTC %s\n", s & 1 ? "up" : "down", s & 2 ? "connected" : "unplugged",
           s & 0x10 ? (s & 0x20 ? "write error" : "set") : "not set");
}

void overview(void)
{
    if (in32(SD_CONTROL) == 0xffffffffu && inpw(SB_CONFIG) == 0xffff) {
        outs("No FP-486 board found.");
        return;
    }
    outs("FP-486");
    show_card();
    if (card_ready())
        show_drives();
    show_boot();
    show_sound();
    show_synth();
    show_video();
    show_pico();
    show_wlan();
    outs("\nFP486 /? lists the commands.");
}

int cmd_info(int argc, char **argv)
{
    if (argc)
        return usage_error(argv[0]);
    overview();
    return 0;
}

/* The setup screen needs the console: on a redirected output (or, on
   Linux, without FP486_KEYS) FP486 prints the state instead. */
static int on_console(void)
{
#ifdef FP486_HOST
    return getenv("FP486_KEYS") != NULL;
#else
    return isatty(1) && isatty(0);
#endif
}

/* In a DOS window, the Windows program (firmware/win/fp486w) may be at the
   card too: whichever holds this file has the ports and the volume. Windows
   keeps sharing across its windows and programs. 0 when it is taken. */
static int claim(void)
{
#ifndef FP486_HOST
    const char *windows = getenv("windir");
    char path[100];
    u32 start = BIOS_TICKS;
    if (!windows || strlen(windows) > 80)
        return 1;
    snprintf(path, sizeof(path), "%s\\" CLAIM_NAME, windows);
    /* Left open: the exit closes it. */
    while (sopen(path, O_RDWR | O_CREAT | O_BINARY, SH_DENYRW, S_IREAD | S_IWRITE) < 0)
        if (errno != EACCES || access(path, 0))
            break;
        else if (BIOS_TICKS - start > 91) {
            outs("FP-486 Control, the Windows program, is using the SD card. Try again when it is done.");
            return 0;
        }
#endif
    return 1;
}

int main(int argc, char **argv)
{
    int i;
    if (argc < 2) {
        if (in32(SD_CONTROL) == 0xffffffffu && inpw(SB_CONFIG) == 0xffff) {
            outs("No FP-486 board found.");
            return 1;
        }
        if (!on_console()) {
            overview();
            return 0;
        }
        return claim() ? ui_setup() : 1;
    }
    if (!strcmp(argv[1], "/?") || !stricmp(argv[1], "HELP") || !stricmp(argv[1], "/H")) {
        help();
        return 0;
    }
    for (i = 0; i < COMMANDS; i++)
        if (!stricmp(argv[1], commands[i].name)) {
            current = &commands[i];
            if (argc > 2 && !strcmp(argv[2], "/?")) {
                usage_error(argv[2]);
                return 0;
            }
            return claim() ? commands[i].run(argc - 2, argv + 2) : 1;
        }
    out("Unknown command %s.\n", argv[1]);
    help();
    return 2;
}
