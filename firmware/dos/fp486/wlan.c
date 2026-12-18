/* The WLAN behind the RTL8029 network card: the Pico's radio, through the
 * control channel at 55Dh/55Eh (docs/pico-link.md). The card has a link
 * while the radio is joined; FP486.CFG's WLAN_SSID and WLAN_KEY name the
 * network the BIOS joins at power-on. */
#ifndef FP486_BIOS
#include <stdio.h>
#include <string.h>

#include "cfg.h"
#include "fp486.h"
#endif

enum {
    ST_PENDING = 0x01, ST_REPLY = 0x02, ST_LINK = 0x04, ST_AVAILABLE = 0x08,
    ST_MAC = 0x40, ST_ONLINE = 0x80
};
enum { OP_STATUS = 1, OP_CONNECT = 2, OP_DISCONNECT = 3, OP_SCAN = 4 };
enum { R_OK = 0, R_UNAVAILABLE = 1, R_BAD = 2, R_FAILED = 3 };
#define SCAN_ENTRY 36

/* A reply: packet header (4 bytes), op, result, body. */
static u8 reply[1024];
static unsigned reply_body;

#ifndef FP486_BIOS
static const char *const results[] = {
    "done", "the Pico has no working radio", "refused by the Pico", "failed"
};

#endif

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
        else
            poll_pause();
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

/* An SSID as text: unprintable bytes as ?. */
static void copy_ssid(char *out, const u8 *ssid, unsigned length)
{
    unsigned i;
    if (length > 32)
        length = 32;
    for (i = 0; i < length; ++i)
        out[i] = ssid[i] >= 0x20 && ssid[i] < 0x7f ? (char)ssid[i] : '?';
    out[length] = 0;
}

const char *wlan_state_name(unsigned state)
{
    static const char *const names[] = {
        "off", "joining", "connected to", "network not found:", "wrong key for", "could not join",
        "no working radio"
    };
    return state < sizeof(names) / sizeof(names[0]) ? names[state] : "unknown state";
}

int wlan_present(void)
{
    return inp(WLAN_CONTROL) != 0xff;
}

/* The network card in PCI slot 3 (00:03.0), as configuration mechanism 1
   reads it: its I/O base, or 0. */
unsigned wlan_nic(unsigned *irq)
{
#ifdef FP486_GUI
    /* The OS owns the card and PCI configuration space. */
    return *irq = 0;
#else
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
#endif
}

int wlan_query(struct wlan_info *w, u32 ticks)
{
    static const u8 status[] = { OP_STATUS };
    const u8 *p = reply + 6;
    memset(w, 0, sizeof(*w));
    w->nic_base = wlan_nic(&w->nic_irq);
    if (wlan_command(status, sizeof(status), ticks) < 0 || reply_body < 57)
        return -1;
    w->state = p[0];
    w->rssi = (signed char)p[1];
    memcpy(w->mac, p + 2, 6);
    if (p[0] != W_OFF && p[0] != W_UNAVAILABLE)
        copy_ssid(w->ssid, p + 9, p[8]);
    w->rx = get32(p + 41);
    w->rx_dropped = get32(p + 45);
    w->tx = get32(p + 49);
    w->tx_failed = get32(p + 53);
    w->allow_n = reply_body >= 58 && p[57];
    return 0;
}

static int scan_error;

int wlan_scan(struct wlan_network *networks, int max)
{
    static const u8 command[] = { OP_SCAN };
    int i, j, count;
    scan_error = wlan_command(command, sizeof(command), 182);
    if (scan_error != R_OK)
        return -1;
    count = reply_body ? reply[6] : 0;
    if ((unsigned)count * SCAN_ENTRY + 1 > reply_body)
        count = (int)(reply_body - 1) / SCAN_ENTRY;
    if (count > max)
        count = max;
    for (i = 0; i < count; ++i) {
        const u8 *e = reply + 7 + i * SCAN_ENTRY;
        struct wlan_network n;
        n.rssi = (signed char)e[0];
        n.channel = e[1];
        n.security = e[2] & 4 ? "WPA2" : e[2] & 2 ? "WPA" : e[2] & 1 ? "WEP" : "open";
        copy_ssid(n.ssid, e + 4, e[3]);
        for (j = i; j > 0 && networks[j - 1].rssi < n.rssi; --j)
            networks[j] = networks[j - 1];
        networks[j] = n;
    }
    return count;
}

#ifndef FP486_BIOS
/* The status line(s): radio state, then with detail the card and counts. */
static int show_status(int detail)
{
    struct wlan_info w;
    out("WLAN       ");
    if (wlan_query(&w, detail ? 36 : 9)) {
        outs(inp(WLAN_CONTROL) & ST_ONLINE ? "no answer from the Pico" : "Pico link down");
        return 1;
    }
    out("%s", wlan_state_name(w.state));
    if (w.ssid[0])
        out(" \"%s\"", w.ssid);
    if (w.state == W_CONNECTED)
        out(", %d dBm", w.rssi);
    outc('\n');
    if (!detail)
        return 0;
    out("           802.11%s\n", w.allow_n ? "b/g/n" : "b/g");
    out("           station address %02X:%02X:%02X:%02X:%02X:%02X\n", w.mac[0], w.mac[1], w.mac[2], w.mac[3],
        w.mac[4], w.mac[5]);
    out("           received %lu (%lu dropped), sent %lu (%lu failed)\n", (unsigned long)w.rx,
        (unsigned long)w.rx_dropped, (unsigned long)w.tx, (unsigned long)w.tx_failed);
    if (w.nic_base)
        out("Network    RTL8029 (NE2000) at %Xh, IRQ %u\n"
            "           packet driver: NE2000 0x60 %u 0x%X\n", w.nic_base, w.nic_irq, w.nic_irq, w.nic_base);
    else
        outs("Network    no RTL8029 in PCI slot 3");
    return 0;
}

void show_wlan(void)
{
    if (wlan_present())
        show_status(0);
}

static int scan(void)
{
    static struct wlan_network networks[28];
    int i, count;
    outs("Scanning...");
    count = wlan_scan(networks, 28);
    if (count < 0) {
        out("Scan %s.\n", scan_error < 0 ? "got no answer" : results[scan_error]);
        return 1;
    }
    if (!count) {
        outs("No networks found.");
        return 0;
    }
    outs(" dBm  ch  security  network");
    for (i = 0; i < count; ++i)
        out("%4d  %2u  %-8s  \"%s\"\n", networks[i].rssi, networks[i].channel, networks[i].security,
            networks[i].ssid);
    return 0;
}

/* FP486.CFG's WLAN_SSID and WLAN_KEY (NULL: removed). The BIOS trims a
   value's spaces and ends it at ;, so a name or key like that is not kept. */
static int storable(const char *s)
{
    size_t n = s ? strlen(s) : 0;
    return !n || (!strchr(s, ';') && s[0] != ' ' && s[n - 1] != ' ');
}

static int save_network(const char *ssid, const char *key, int allow_n)
{
    const char *error;
    if (!storable(ssid) || !storable(key)) {
        outs("A name or key with ; or outer spaces cannot go into " CFG_NAME ": not saved.");
        return 0;
    }
    if ((error = fs_open()) == NULL && (error = cfg_load()) == NULL) {
        cfg_set("WLAN_SSID", ssid);
        cfg_set("WLAN_KEY", key && *key ? key : NULL);
        cfg_set("WLAN_MODE", allow_n ? "N" : NULL);
        error = cfg_save();
    }
    if (error) {
        out("%s: %s\n", CFG_NAME, error);
        return 1;
    }
    return 0;
}

static int join(const char *ssid, const char *key, int save, int allow_n)
{
    u8 command[2 + 32 + 1 + 64];
    unsigned ssid_length = (unsigned)strlen(ssid), key_length = (unsigned)strlen(key), n = 0;
    u32 start;
    int result;
    if (!ssid_length || ssid_length > 32) {
        outs("The network name is 1 to 32 characters.");
        return 2;
    }
    if (key_length && (key_length < 8 || key_length > 64)) {
        outs("The key is 8 to 64 characters (none for an open network).");
        return 2;
    }
    if (save && save_network(ssid, key, allow_n))
        return 1;
    command[n++] = OP_CONNECT;
    command[n++] = (u8)ssid_length;
    memcpy(command + n, ssid, ssid_length);
    n += ssid_length;
    command[n++] = (u8)key_length | (allow_n ? 0x80 : 0);
    memcpy(command + n, key, key_length);
    n += key_length;
    result = wlan_command(command, n, 36);
    memset(command, 0, sizeof(command));
    if (result != R_OK) {
        out("Joining %s.\n", result < 0 ? "got no answer from the Pico" : results[result]);
        return 1;
    }
    out("Joining");
    start = BIOS_TICKS;
    while (BIOS_TICKS - start < 364) {
        static const u8 status[] = { OP_STATUS };
        wait_ticks(9);
        outc('.');
        fflush(stdout);
        if (wlan_command(status, sizeof(status), 36) == R_OK && reply_body >= 57 && reply[6] != W_JOINING)
            break;
    }
    outc('\n');
    return show_status(1);
}

int cmd_wlan(int argc, char **argv)
{
    static const u8 off[] = { OP_DISCONNECT };
    int i, save = 1, args = 0, allow_n = -1;
    char saved[33];
    const char *ssid = NULL, *key = "";
    if (!wlan_present()) {
        outs("This board has no WLAN control channel.");
        return 1;
    }
    for (i = 0; i < argc; ++i) {
        if (!stricmp(argv[i], "/SCAN") && argc == 1)
            return scan();
        if (!stricmp(argv[i], "/OFF") && argc == 1) {
            int result = wlan_command(off, sizeof(off), 36);
            if (result != R_OK) {
                out("Leaving %s.\n", result < 0 ? "got no answer from the Pico" : results[result]);
                return 1;
            }
            save_network(NULL, NULL, 0);
            return show_status(1);
        }
        if (!stricmp(argv[i], "/NS"))
            save = 0;
        else if (!stricmp(argv[i], "/G") || !stricmp(argv[i], "/N"))
            allow_n = !stricmp(argv[i], "/N");
        else if (argv[i][0] == '/' || args == 2)
            return usage_error(argv[i]);
        else if (args++ == 0)
            ssid = argv[i];
        else
            key = argv[i];
    }
    if (!ssid && allow_n < 0)
        return show_status(1);
    /* A mode change can reuse the saved network. cfg_get shares its
       result buffer, so copy the SSID before looking up the key. */
    if ((!ssid || !*key) && !cfg_load()) {
        const char *name = cfg_get("WLAN_SSID");
        if (name && (!ssid || !strcmp(name, ssid))) {
            if (!ssid) {
                snprintf(saved, sizeof(saved), "%s", name);
                ssid = saved;
            }
            key = cfg_get("WLAN_KEY");
            if (!key)
                key = "";
        }
    }
    if (!ssid) {
        outs("Specify a network name or save a network first.");
        return 2;
    }
    return join(ssid, key, save, allow_n == 1);
}
#endif
