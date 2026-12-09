/* The WLAN behind the RTL8029 network card: the Pico's radio, through the
 * control channel at 55Dh/55Eh (docs/pico-link.md). The card has a link
 * while the radio is joined; FP486.CFG's WLAN_SSID and WLAN_KEY name the
 * network the BIOS joins at power-on. */
#include <stdio.h>
#include <string.h>

#include "cfg.h"
#include "fp486.h"

enum {
    ST_PENDING = 0x01, ST_REPLY = 0x02, ST_LINK = 0x04, ST_AVAILABLE = 0x08,
    ST_MAC = 0x40, ST_ONLINE = 0x80
};
enum { OP_STATUS = 1, OP_CONNECT = 2, OP_DISCONNECT = 3, OP_SCAN = 4 };
enum { R_OK = 0, R_UNAVAILABLE = 1, R_BAD = 2, R_FAILED = 3 };
enum { W_OFF, W_JOINING, W_CONNECTED, W_NO_NETWORK, W_BAD_AUTH, W_FAILED, W_UNAVAILABLE };
#define SCAN_ENTRY 36

/* A reply: packet header (4 bytes), op, result, body. */
static u8 reply[1024];
static unsigned reply_body;

static const char *const results[] = {
    "done", "the Pico has no working radio", "refused by the Pico", "failed"
};

/* Sends a command and waits up to ticks for its reply; the result code, or
   -1 when the Pico link is down or the reply did not come. */
static int wlan_command(const u8 *command, unsigned length, u32 ticks)
{
    u32 start;
    unsigned i, total;
    if (!(inp(WLAN_CONTROL) & ST_ONLINE))
        return -1;
    outp(WLAN_CONTROL, 1);
    for (i = 0; i < length; ++i)
        outp(WLAN_DATA, command[i]);
    outp(WLAN_CONTROL, 2);
    start = BIOS_TICKS;
    while (!(inp(WLAN_CONTROL) & ST_REPLY))
        if (BIOS_TICKS - start > ticks)
            return -1;
    for (i = 0; i < 6; ++i)
        reply[i] = (u8)inp(WLAN_DATA);
    total = reply[2] | reply[3] << 8;
    if (total < 6 || total > sizeof(reply) || reply[4] != command[0])
        return -1;
    for (; i < total; ++i)
        reply[i] = (u8)inp(WLAN_DATA);
    reply_body = total - 6;
    return reply[5];
}

static u32 get32(const u8 *p)
{
    return p[0] | (u32)p[1] << 8 | (u32)p[2] << 16 | (u32)p[3] << 24;
}

static void print_ssid(const u8 *ssid, unsigned length)
{
    unsigned i;
    putchar('"');
    for (i = 0; i < length; ++i)
        putchar(ssid[i] >= 0x20 && ssid[i] < 0x7f ? ssid[i] : '?');
    putchar('"');
}

static const char *state_name(unsigned state)
{
    static const char *const names[] = {
        "off", "joining", "connected to", "network not found:", "wrong key for", "could not join",
        "no working radio"
    };
    return state < sizeof(names) / sizeof(names[0]) ? names[state] : "unknown state";
}

/* The network card in PCI slot 3 (00:03.0), as configuration mechanism 1
   reads it: its I/O base, or 0. */
static unsigned nic_base(unsigned *irq)
{
    u32 id, bar;
    out32(0xcf8, 0x80001800u);
    id = in32(0xcfc);
    if (id != 0x802910ecu)
        return 0;
    out32(0xcf8, 0x80001810u);
    bar = in32(0xcfc);
    out32(0xcf8, 0x8000183cu);
    *irq = in32(0xcfc) & 0xff;
    return bar & 1 ? bar & 0xffe0 : 0;
}

/* The status line(s): radio state, then with detail the card and counts. */
static int show_status(int detail)
{
    static const u8 status[] = { OP_STATUS };
    unsigned irq = 0, base = nic_base(&irq);
    int result;
    const u8 *p;
    printf("WLAN       ");
    result = wlan_command(status, sizeof(status), detail ? 36 : 9);
    if (result < 0 || reply_body < 57) {
        puts(inp(WLAN_CONTROL) & ST_ONLINE ? "no answer from the Pico" : "Pico link down");
        return 1;
    }
    p = reply + 6;
    printf("%s", state_name(p[0]));
    if (p[8] && p[0] != W_OFF && p[0] != W_UNAVAILABLE) {
        putchar(' ');
        print_ssid(p + 9, p[8] > 32 ? 32 : p[8]);
    }
    if (p[0] == W_CONNECTED)
        printf(", %d dBm", (signed char)p[1]);
    putchar('\n');
    if (!detail)
        return 0;
    printf("           station address %02X:%02X:%02X:%02X:%02X:%02X\n", p[2], p[3], p[4], p[5], p[6], p[7]);
    printf("           received %lu (%lu dropped), sent %lu (%lu failed)\n", (unsigned long)get32(p + 41),
           (unsigned long)get32(p + 45), (unsigned long)get32(p + 49), (unsigned long)get32(p + 53));
    if (base)
        printf("Network    RTL8029 (NE2000) at %Xh, IRQ %u\n"
               "           packet driver: NE2000 0x60 %u 0x%X\n", base, irq, irq, base);
    else
        puts("Network    no RTL8029 in PCI slot 3");
    return 0;
}

void show_wlan(void)
{
    if (inp(WLAN_CONTROL) != 0xff)
        show_status(0);
}

static int scan(void)
{
    static const u8 command[] = { OP_SCAN };
    unsigned i, count;
    int result;
    puts("Scanning...");
    result = wlan_command(command, sizeof(command), 182);
    if (result != R_OK) {
        printf("Scan %s.\n", result < 0 ? "got no answer" : results[result]);
        return 1;
    }
    count = reply_body ? reply[6] : 0;
    if (count * SCAN_ENTRY + 1 > reply_body)
        count = (reply_body - 1) / SCAN_ENTRY;
    if (!count) {
        puts("No networks found.");
        return 0;
    }
    puts(" dBm  ch  security  network");
    for (i = 0; i < count; ++i) {
        const u8 *e = reply + 7 + i * SCAN_ENTRY;
        printf("%4d  %2u  %-8s  ", (signed char)e[0], e[1],
               e[2] & 4 ? "WPA2" : e[2] & 2 ? "WPA" : e[2] & 1 ? "WEP" : "open");
        print_ssid(e + 4, e[3] > 32 ? 32 : e[3]);
        putchar('\n');
    }
    return 0;
}

/* FP486.CFG's WLAN_SSID and WLAN_KEY (NULL: removed). The BIOS trims a
   value's spaces and ends it at ;, so a name or key like that is not kept. */
static int storable(const char *s)
{
    size_t n = s ? strlen(s) : 0;
    return !n || (!strchr(s, ';') && s[0] != ' ' && s[n - 1] != ' ');
}

static int save_network(const char *ssid, const char *key)
{
    const char *error;
    if (!storable(ssid) || !storable(key)) {
        puts("A name or key with ; or outer spaces cannot go into " CFG_NAME ": not saved.");
        return 0;
    }
    if ((error = fs_open()) == NULL && (error = cfg_load()) == NULL) {
        cfg_set("WLAN_SSID", ssid);
        cfg_set("WLAN_KEY", key && *key ? key : NULL);
        error = cfg_save();
    }
    if (error) {
        printf("%s: %s\n", CFG_NAME, error);
        return 1;
    }
    return 0;
}

static int join(const char *ssid, const char *key, int save)
{
    u8 command[2 + 32 + 1 + 64];
    unsigned ssid_length = (unsigned)strlen(ssid), key_length = (unsigned)strlen(key), n = 0;
    u32 start;
    int result;
    if (!ssid_length || ssid_length > 32) {
        puts("The network name is 1 to 32 characters.");
        return 2;
    }
    if (key_length && (key_length < 8 || key_length > 64)) {
        puts("The key is 8 to 64 characters (none for an open network).");
        return 2;
    }
    if (save && save_network(ssid, key))
        return 1;
    command[n++] = OP_CONNECT;
    command[n++] = (u8)ssid_length;
    memcpy(command + n, ssid, ssid_length);
    n += ssid_length;
    command[n++] = (u8)key_length;
    memcpy(command + n, key, key_length);
    n += key_length;
    result = wlan_command(command, n, 36);
    memset(command, 0, sizeof(command));
    if (result != R_OK) {
        printf("Joining %s.\n", result < 0 ? "got no answer from the Pico" : results[result]);
        return 1;
    }
    printf("Joining");
    start = BIOS_TICKS;
    while (BIOS_TICKS - start < 364) {
        static const u8 status[] = { OP_STATUS };
        wait_ticks(9);
        putchar('.');
        fflush(stdout);
        if (wlan_command(status, sizeof(status), 36) == R_OK && reply_body >= 57 && reply[6] != W_JOINING)
            break;
    }
    putchar('\n');
    return show_status(1);
}

int cmd_wlan(int argc, char **argv)
{
    static const u8 off[] = { OP_DISCONNECT };
    int i, save = 1, args = 0;
    const char *ssid = NULL, *key = "";
    if (inp(WLAN_CONTROL) == 0xff) {
        puts("This board has no WLAN control channel.");
        return 1;
    }
    for (i = 0; i < argc; ++i) {
        if (!stricmp(argv[i], "/SCAN") && argc == 1)
            return scan();
        if (!stricmp(argv[i], "/OFF") && argc == 1) {
            int result = wlan_command(off, sizeof(off), 36);
            if (result != R_OK) {
                printf("Leaving %s.\n", result < 0 ? "got no answer from the Pico" : results[result]);
                return 1;
            }
            save_network(NULL, NULL);
            return show_status(1);
        }
        if (!stricmp(argv[i], "/NS"))
            save = 0;
        else if (argv[i][0] == '/' || args == 2)
            return usage_error(argv[i]);
        else if (args++ == 0)
            ssid = argv[i];
        else
            key = argv[i];
    }
    if (!ssid)
        return show_status(1);
    return join(ssid, key, save);
}
