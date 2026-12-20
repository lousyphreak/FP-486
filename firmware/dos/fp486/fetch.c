/* FP486 FETCH and SEND: files between the PC and the board over the
 * network or COM1's USB port. tools/sdput.py on the PC serves the file and
 * can type the command. Requests and replies:
 *
 *   OPEN  name                     status (0 found, else a message follows),
 *                                  the file's handle and size
 *   READ  handle, offset, blocks   DATA handle, offset, up to 1 KB, for each
 *                                  bit of blocks; or ZERO handle, offset,
 *                                  length where at least a window is zeros
 *   SUM   handle                   handle, 0 and the CRC-32, or 1: not yet
 *   CREATE size, name              OPENED as for OPEN, for a guest upload
 *   WRITE handle, offset, data     WRITTEN handle, offset, optional error
 *   DONE  handle, status, message  handle: noted
 *
 * FETCH handles name the same file over both links, so the board can
 * switch links mid-download. SEND waits for each block to be acknowledged.
 */
#ifndef FP486_BIOS
#if !defined(FP486_HOST) && !defined(FP486_GUI)
#include <conio.h>
#endif
#include <fcntl.h>
#include <sys/stat.h>
#ifdef FP486_HOST
#include <unistd.h>
#define O_BINARY 0
#else
#include <io.h>
#endif
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "card.h"
#include "cfg.h"
#include "fp486.h"
#endif
#include "link.h"

enum { OPEN = 1, READ = 2, SUM = 3, DONE = 4, CREATE = 5, WRITE = 6,
       OPENED = 0x81, DATA = 0x82, SUMMED = 0x83, NOTED = 0x84, ZERO = 0x85, UNKNOWN = 0x86, WRITTEN = 0x87 };
enum { BLOCK = 1024, WINDOW = 32 * BLOCK };
enum { RX_OK, R_SILENT, R_ABORT };
#define TEMP_NAME "FETCH.$$$"

u32 crc32(u32 crc, const u8 *p, unsigned n)
{
    static u32 table[256];
    if (!table[1]) {
        u32 i, j, c;
        for (i = 0; i < 256; i++) {
            for (c = i, j = 0; j < 8; j++)
                c = c & 1 ? c >> 1 ^ 0xedb88320u : c >> 1;
            table[i] = c;
        }
    }
    crc = ~crc;
    while (n--)
        crc = crc >> 8 ^ table[(crc ^ *p++) & 0xff];
    return ~crc;
}

u32 le32(const u8 *p)
{
    return p[0] | (u32)p[1] << 8 | (u32)p[2] << 16 | (u32)p[3] << 24;
}

void put_le32(u8 *p, u32 v)
{
    p[0] = (u8)v;
    p[1] = (u8)(v >> 8);
    p[2] = (u8)(v >> 16);
    p[3] = (u8)(v >> 24);
}

unsigned frame_check(const u8 *f, unsigned n)
{
    unsigned length;
    if (n < FRAME_HEAD + FRAME_TAIL || f[0] != 'F' || f[1] != '4')
        return 0;
    length = f[4] | f[5] << 8;
    if (length > PAYLOAD_MAX || n < FRAME_HEAD + length + FRAME_TAIL)
        return 0;
    if (crc32(0, f + 2, FRAME_HEAD - 2 + length) != le32(f + FRAME_HEAD + length))
        return 0;
    return FRAME_HEAD + length + FRAME_TAIL;
}

/* ---- The exchange with the PC ------------------------------------------------ */

static const struct link *way;      /* the one open, or NULL */
static u8 outgoing[FRAME_MAX], incoming[FRAME_MAX];
static u32 handle, size;
#ifdef FP486_BIOS
static int broken;
static int stop_asked(void)
{
    if (get_keystroke(0) == 1)
        broken = 1;
    return broken;
}
#else
static volatile sig_atomic_t broken;
static int guest_fd;  /* FETCH /G uses this in place of a FatFs file. */

static void on_break(int sig)
{
    broken = 1;
    signal(sig, on_break);
}

#ifdef FP486_GUI
static int stop_asked(void)
{
    if (copy_stopped())
        broken = 1;
    return broken;
}
#elif defined(FP486_HOST)
static int stop_asked(void)
{
    return broken;
}
#else
static int stop_asked(void)
{
    while (kbhit())
        if (getch() == 27)
            broken = 1;
    return broken;
}
#endif

#endif

/* Sends the payload at outgoing + FRAME_HEAD. */
static void send(unsigned type, unsigned length)
{
    outgoing[0] = 'F';
    outgoing[1] = '4';
    outgoing[2] = (u8)type;
    outgoing[3] = 0;
    outgoing[4] = (u8)length;
    outgoing[5] = (u8)(length >> 8);
    put_le32(outgoing + FRAME_HEAD + length, crc32(0, outgoing + 2, FRAME_HEAD - 2 + length));
    way->send(outgoing, FRAME_HEAD + length + FRAME_TAIL);
}

static unsigned payload_length(void)
{
    return incoming[4] | incoming[5] << 8;
}

/* Sends a request until its answer comes: 1, or 0 after tries of a second. */
static int exchange(unsigned type, unsigned length, unsigned answer, int tries)
{
    while (tries-- > 0 && !stop_asked()) {
        u32 start = BIOS_TICKS;
        send(type, length);
        while (BIOS_TICKS - start < 18)
            if (way->poll(incoming) && incoming[2] == answer)
                return 1;
    }
    return 0;
}

static void leave(void)
{
    if (way)
        way->close();
    way = NULL;
}

/* Opens a way and the file on it; NULL or why not. */
static const char *enter(const struct link *l, const char *name, unsigned request)
{
    static char message[128];
    const char *error = l->open();
    unsigned n = (unsigned)strlen(name), prefix = 0;
    if (error)
        return error;
    way = l;
    if (request == CREATE) {
        put_le32(outgoing + FRAME_HEAD, size);
        prefix = 4;
    }
    memcpy(outgoing + FRAME_HEAD + prefix, name, n);
    if (!exchange(request, n + prefix, OPENED, 4))
        error = "no PC running sdput.py answers";
    else if (!payload_length())
        error = "empty reply from PC";
    else if (incoming[FRAME_HEAD] || payload_length() < 9) {
        n = payload_length() - 1;
        if (n >= sizeof(message))
            n = sizeof(message) - 1;
        memcpy(message, incoming + FRAME_HEAD + 1, n);
        message[n] = 0;
        error = message;
    } else if (handle && le32(incoming + FRAME_HEAD + 1) != handle)
        error = "the file on the PC has changed";
    else {
        handle = le32(incoming + FRAME_HEAD + 1);
        size = le32(incoming + FRAME_HEAD + 5);
        return NULL;
    }
    leave();
    return error;
}

static const struct link *ways[2];
static int way_count;

/* Opens the first way that works, from ways[from] on; 0 when none does. */
static int enter_any(unsigned request, const char *name, int from)
{
    int i;
    for (i = 0; i < way_count && !broken; i++) {
        const struct link *l = ways[(from + i) % way_count];
        const char *error = enter(l, name, request);
        if (!error) {
            out("Over %s.\n", l->name);
            return 1;
        }
        out("Not over %s: %s.\n", l->name, error);
    }
    return 0;
}

static u32 window_bytes(u32 offset)
{
    u32 limit = WINDOW;
#ifdef FP486_PM
    /* COM.SYS must hold the framed replies while we write the
       previous window to the card. */
    if (way == &usb_link && com_frames < 32)
        limit = com_frames * BLOCK;
#endif
    return size - offset < limit ? size - offset : limit;
}

/* The blocks of the window at offset that the file has, as bits. */
static u32 window_blocks(u32 offset)
{
    u32 blocks = (window_bytes(offset) + BLOCK - 1) / BLOCK;
    return blocks >= 32 ? 0xffffffffu : (1u << blocks) - 1;
}

static void ask(u32 offset, u32 blocks)
{
    put_le32(outgoing + FRAME_HEAD, handle);
    put_le32(outgoing + FRAME_HEAD + 4, offset);
    put_le32(outgoing + FRAME_HEAD + 8, blocks);
    send(READ, 12);
}

/* The window at offset, asked for already: into buffer, or *zeros is how
   many bytes from offset on are zeros. */
static int receive(u32 offset, u8 *buffer, u32 *zeros)
{
    u32 missing = window_blocks(offset), asked = BIOS_TICKS, heard = asked;
    const u8 *p = incoming + FRAME_HEAD;
    *zeros = 0;
    while (missing) {
        if (way->poll(incoming)) {
            unsigned length = payload_length();
            u32 at = le32(p + 4), block = (at - offset) / BLOCK;
            if (incoming[2] == UNKNOWN)
                return R_SILENT;
            if (length < 9 || le32(p) != handle)
                continue;
            if (incoming[2] == ZERO && at == offset && length == 12) {
                u32 run = le32(p + 8);
                if (run && run <= size - offset) {
                    *zeros = run;
                    return RX_OK;
                }
            } else if (incoming[2] == DATA && at >= offset && at % BLOCK == 0 && block < 32 &&
                       (missing & 1u << block) &&
                       length - 8 == (size - at < BLOCK ? size - at : BLOCK)) {
                memcpy(buffer + block * BLOCK, p + 8, length - 8);
                missing &= ~(1u << block);
                asked = heard = BIOS_TICKS;
            }
            continue;
        }
        if (stop_asked())
            return R_ABORT;
        if (BIOS_TICKS - heard > 91)
            return R_SILENT;
        if (BIOS_TICKS - asked > way->patience) {
            ask(offset, missing);
            asked = BIOS_TICKS;
        }
    }
    return RX_OK;
}

/* Tells the PC how it went. */
static void report(int status, const char *message)
{
    unsigned n = (unsigned)strlen(message);
    if (!way)
        return;
    broken = 0;
    put_le32(outgoing + FRAME_HEAD, handle);
    outgoing[FRAME_HEAD + 4] = (u8)status;
    memcpy(outgoing + FRAME_HEAD + 5, message, n);
    exchange(DONE, 5 + n, NOTED, 2);
}

/* ---- The card ------------------------------------------------------------------- */

#ifdef FP486_BIOS
static u8 *buffer;
#else
static u8 buffer[WINDOW];
#endif
static u32 started, shown_at;

static void progress(const char *what, u32 done)
{
    u32 now = BIOS_TICKS, ticks = now - started;

    if (done != size && now - shown_at < 18)
        return;
    shown_at = now;
#ifdef FP486_BIOS
    fetch_progress(what, done, size, ticks);
#else
    char a[24], b[24];
    format_size(a, sizeof(a), done);
    format_size(b, sizeof(b), size);
    out("\r%s %3u%%  %s of %s, %u KB/s   ", what, (u32)((unsigned long long)done * 100 / size), a, b,
        ticks ? (u32)((unsigned long long)done * 182 / 10 / ticks / 1024) : 0);
    fflush(stdout);
#endif
}

/* Makes the directories a path names. */
static FRESULT make_dirs(const char *path)
{
    char dir[260];
    size_t i;
    for (i = 0; path[i] && i + 1 < sizeof(dir); i++) {
        dir[i] = path[i];
        if (i && (path[i] == '\\' || path[i] == '/')) {
            FRESULT r;
            dir[i] = 0;
            r = f_mkdir(dir);
            if (r != FR_OK && r != FR_EXIST)
                return r;
            dir[i] = path[i];
        }
    }
    return FR_OK;
}

static const char *put(FIL *f, const u8 *from, u32 n)
{
    UINT wrote;
#ifndef FP486_BIOS
    if (!f)
        return write(guest_fd, from, n) == (int)n ? NULL : "guest write failed";
#endif
    FRESULT r = f_write(f, from, n, &wrote);
    return r != FR_OK ? fs_error(r) : wrote != n ? "the card is full" : NULL;
}

/* The file's data into f; NULL or an error. */
static const char *transfer(FIL *f, const char *name)
{
#ifdef FP486_BIOS
    u8 *nothing = buffer + WINDOW;
#else
    static u8 nothing[WINDOW];
#endif
    const char *error = NULL;
    u32 done = 0, n, zeros;
    int lost = 0;
    started = BIOS_TICKS;
    ask(0, window_blocks(0));
    while (done < size) {
        int r = receive(done, buffer, &zeros);
        if (r == R_ABORT || stop_asked())
            return "stopped";
        if (r == R_SILENT) {
            int from = way_count > 1 && way == ways[0];
            out("\nThe PC stopped answering.\n");
            leave();
            if (++lost > 3 || !enter_any(OPEN, name, from))
                return "lost the PC";
            ask(done, window_blocks(done));
            continue;
        }
        n = zeros ? zeros : window_bytes(done);
        /* The next window is on its way while this one is written. */
        if (done + n < size)
            ask(done + n, window_blocks(done + n));
        if (!zeros) {
            error = put(f, buffer, n);
            done += n;
        } else
            while (n && !error) {
                u32 part = n < WINDOW ? n : WINDOW;
                error = put(f, nothing, part);
                done += part;
                n -= part;
                progress("Copying", done);
                if (stop_asked())
                    return "stopped";
            }
        if (error)
            return error;
        progress("Copying", done);
    }
    out("\n");
    return NULL;
}

/* Reads the file back and compares its CRC with the PC's. */
static const char *verify(FIL *f)
{
    u32 crc = 0, done = 0;
    UINT got;
    int i;
    FRESULT r = FR_OK;
#ifndef FP486_BIOS
    if (!f) {
        if (lseek(guest_fd, 0, SEEK_SET) < 0)
            return "guest seek failed";
    } else
#endif
        r = f_lseek(f, 0);
    started = BIOS_TICKS;
    if (r != FR_OK)
        return fs_error(r);
    while (done < size) {
#ifndef FP486_BIOS
        if (!f) {
            int n = read(guest_fd, buffer, WINDOW);
            if (n <= 0)
                return "guest read failed";
            got = n;
        } else
#endif
            r = f_read(f, buffer, WINDOW, &got);
        if (r != FR_OK)
            return fs_error(r);
        if (!got)
            return "the copied file is short";
        crc = crc32(crc, buffer, got);
        done += got;
        progress("Verifying", done);
        if (stop_asked())
            return "stopped";
    }
    out("\n");
    for (i = 0; i < 60; i++) {
        put_le32(outgoing + FRAME_HEAD, handle);
        if (!exchange(SUM, 4, SUMMED, 4))
            return "the PC sent no checksum";
        if (payload_length() == 9 && le32(incoming + FRAME_HEAD) == handle && !incoming[FRAME_HEAD + 4])
            return le32(incoming + FRAME_HEAD + 5) == crc ? NULL : "the copy differs from the PC file";
        wait_ticks(18);
    }
    return "the PC sent no checksum";
}

#ifndef FP486_BIOS
static int mount(const char *path)
{
    char *args[2];
    char save[] = "/S";
    args[0] = (char *)path;
    args[1] = save;
    switch (image_kind(path, size)) {
    case KIND_CD: return cmd_cd(2, args);
    case KIND_FLOPPY: return cmd_fdd(2, args);
    case KIND_HDD: return cmd_hdd(1, args);
    }
    out("%s is not an image: nothing to mount.\n", path);
    return 1;
}

#endif

static int fetch(const char *name, const char *target, int replace, int check, int insert)
{
    static FIL f;
    char temp[260];
    const char *error = NULL, *leaf = target, *p;
    FILINFO info;
    FRESULT r;
    int exists, made = 0;
    for (p = target; *p; p++)
        if (*p == '\\' || *p == '/')
            leaf = p + 1;
    r = make_dirs(target);
    if (r != FR_OK) {
        out("%s: %s\n", target, fs_error(r));
        return 1;
    }
    exists = f_stat(target, &info) == FR_OK;
    if (exists && (info.fattrib & AM_DIR)) {
        out("%s is a directory.\n", target);
        return 1;
    }
    if (exists && !replace) {
        out("%s is on the card already (/Y replaces it).\n", target);
        return 1;
    }
    if (exists && !not_mounted(target))
        return 1;
    if (!enter_any(OPEN, name, 0))
        return 1;
    /* Under another name until it is whole: a file it replaces stays. */
    if (leaf - target + sizeof(TEMP_NAME) > sizeof(temp)) {
        report(1, "directory path too long");
        return 1;
    }
    memcpy(temp, target, leaf - target);
    memcpy(temp + (leaf - target), TEMP_NAME, sizeof(TEMP_NAME));
    r = size ? f_open(&f, temp, FA_READ | FA_WRITE | FA_CREATE_NEW) : FR_OK;
    if (!size)
        error = "the file on the PC is empty";
    else if (r != FR_OK)
        error = fs_error(r);
    else {
        made = 1;
        r = f_expand(&f, size, 1);
        if (r != FR_OK)
            error = r == FR_DENIED ? "no contiguous free space of that size" : fs_error(r);
        else {
            error = transfer(&f, name);
            if (!error && check)
                error = f_sync(&f) == FR_OK ? verify(&f) : "card write failed";
        }
        r = f_close(&f);
        if (!error && r != FR_OK)
            error = fs_error(r);
    }
    if (!error && exists && (r = f_unlink(target)) != FR_OK)
        error = fs_error(r);
    if (!error && (r = f_rename(temp, target)) != FR_OK)
        error = fs_error(r);
    if (error) {
        out("\n%s: %s.\n", target, error);
        if (made)
            f_unlink(temp);
    }
#ifndef FP486_BIOS
    else {
        out("%s: ", target);
        print_size(size);
        out(check ? " copied and verified.\n" : " copied.\n");
    }
    if (!error && insert && mount(target))
        error = "copied, but not mounted";
#endif
    report(error != NULL, error ? error : "");
    return error != NULL;
}

#ifndef FP486_BIOS
/* Use the guest filesystem for the whole transfer, including the temporary file. */
static const char *to_guest(const char *name, const char *path, int replace, int check)
{
    char temp[260];
    const char *leaf = path, *p, *error;
    struct stat st;
    int exists = stat(path, &st) == 0;
    if (exists && !replace)
        return "file already exists (/Y replaces it)";
    for (p = path; *p; ++p)
        if (*p == '\\' || *p == '/' || *p == ':')
            leaf = p + 1;
    if (leaf - path + sizeof(TEMP_NAME) > sizeof(temp))
        return "directory path too long";
    memcpy(temp, path, leaf - path);
    strcpy(temp + (leaf - path), TEMP_NAME);
    if (!enter_any(OPEN, name, 0))
        return "cannot open the file on the PC";
    guest_fd = open(temp, O_CREAT | O_EXCL | O_RDWR | O_BINARY, S_IREAD | S_IWRITE);
    if (guest_fd < 0)
        return "cannot create FETCH.$$$ in the destination directory";
    error = size ? transfer(NULL, name) : NULL;
    if (!error && check)
        error = verify(NULL);
    if (close(guest_fd) && !error)
        error = "guest write failed";
    if (!error && exists && remove(path))
        error = "cannot replace the guest file";
    if (!error && rename(temp, path)) {
        out("Copy saved as %s.\n", temp);
        return "cannot rename the guest file";
    }
    if (error)
        remove(temp);
    return error;
}

static const char *to_pc(FILE *file)
{
    u32 done = 0;
    u8 *p = outgoing + FRAME_HEAD;
    started = BIOS_TICKS;
    do {
        unsigned n = size - done < BLOCK ? size - done : BLOCK;
        put_le32(p, handle);
        put_le32(p + 4, done);
        if (fread(p + 8, 1, n, file) != n)
            return "guest read failed";
        do {
            if (!exchange(WRITE, 8 + n, WRITTEN, 5))
                return broken ? "stopped" : "lost the PC";
        } while (payload_length() < 8 || memcmp(p, incoming + FRAME_HEAD, 8));
        if (payload_length() > 8) {
            incoming[FRAME_HEAD + payload_length()] = 0;
            return (char *)incoming + FRAME_HEAD + 8;
        }
        done += n;
        if (size)
            progress("Sending", done);
    } while (done < size);
    out("\n");
    return NULL;
}

static const char *from_guest(const char *path, const char *name)
{
    FILE *file = fopen(path, "rb");
    const char *error;
    long length;
    if (!file)
        return "cannot open the guest file";
    if (fseek(file, 0, SEEK_END) || (length = ftell(file)) < 0)
        error = "cannot determine guest file size";
    else {
        rewind(file);
        size = length;
        error = enter_any(CREATE, name, 0) ? to_pc(file) : "cannot create the file on the PC";
    }
    fclose(file);
    return error;
}

static int copy_pc(int argc, char **argv, int sending)
{
    static char target[260];
    const char *name = NULL, *to = NULL, *leaf, *p;
    int i, guest = 0, replace = 0, check = 0, insert = 0, net = 1, usb = 1, failed;
    void (*old_break)(int);
    for (i = 0; i < argc; i++)
        if (!stricmp(argv[i], "/NET"))
            usb = 0;
        else if (!stricmp(argv[i], "/USB"))
            net = 0;
        else if (!stricmp(argv[i], "/G"))
            guest = 1;
        else if (!stricmp(argv[i], "/Y"))
            replace = 1;
        else if (!stricmp(argv[i], "/M"))
            insert = 1;
        else if (!stricmp(argv[i], "/V"))
            check = 1;
        else if (!strnicmp(argv[i], "/S:", 3)) {
            if (!net_server(argv[i] + 3))
                return usage_error(argv[i]);
        } else if (argv[i][0] == '/' || to)
            return usage_error(argv[i]);
        else if (name)
            to = argv[i];
        else
            name = argv[i];
    if (!name || !*name || strlen(name) > 259 || (!net && !usb) || (guest && insert) ||
        (sending && (guest || replace || check || insert)))
        return usage_error(sending ? "SEND" : "FETCH");
    if (!guest && !sending && ((p = fs_open()) != NULL || cfg_load())) {
        out("SD card: %s\n", p ? p : CFG_NAME " is unreadable");
        return 1;
    }
    for (leaf = p = name; *p; p++)
        if (*p == '\\' || *p == '/' || *p == ':')
            leaf = p + 1;
    if (!to || sending)
        snprintf(target, sizeof(target), "%s", to ? to : leaf);
    else {
        struct stat st;
        FILINFO info;
        size_t n = strlen(to);
        int dir = n && (to[n - 1] == '\\' || to[n - 1] == '/');
        if (dir || (guest ? !stat(to, &st) && S_ISDIR(st.st_mode)
                          : f_stat(to, &info) == FR_OK && (info.fattrib & AM_DIR)))
            join_path(target, sizeof(target), to, leaf);
        else
            snprintf(target, sizeof(target), "%s", to);
    }
    way_count = 0;
    handle = 0;
    broken = 0;
    if (net)
        ways[way_count++] = &net_link;
    if (usb)
        ways[way_count++] = &usb_link;
    old_break = signal(SIGINT, on_break);
    if (guest || sending) {
        const char *error = sending ? from_guest(name, target) : to_guest(name, target, replace, check);
        failed = error != NULL;
        if (error)
            out("\n%s: %s.\n", sending ? name : target, error);
        else
            out("%s: %u bytes copied%s.\n", target, size, check ? " and verified" : "");
        report(failed, error ? error : "");
    } else
        failed = fetch(name, target, replace, check, insert);
    leave();
    signal(SIGINT, old_break);
    return failed;
}

int cmd_fetch(int argc, char **argv)
{
    return copy_pc(argc, argv, 0);
}

int cmd_send(int argc, char **argv)
{
    return copy_pc(argc, argv, 1);
}
#endif
