/* FETCH over the network: UDP through the RTL8029, which this drives
 * itself, polled, so it needs no packet driver. It gets an address by DHCP
 * and leaves the card as it found it, running for a driver if one had it. */
#ifndef FP486_BIOS
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "fp486.h"
#endif
#include "link.h"
#include "ntp.h"

/* ---- The RTL8029 ----------------------------------------------------------- */

enum { CR = 0, PSTART = 1, PSTOP = 2, BNRY = 3, TPSR = 4, TBCR = 5, ISR = 7, RSAR = 8, RBCR = 10, RCR = 12,
       TCR = 13, DCR = 14, IMR = 15, /* page 1 */ PAR = 1, CURR = 7, MAR = 8, NIC_DATA = 0x10,
       CR_STOP = 0x21, CR_START = 0x22, CR_READ = 0x0a, CR_WRITE = 0x12, CR_SEND = 0x26, PAGE1 = 0x40, PAGE2 = 0x80,
       /* The buffer RAM's pages: one frame to send, then the ring. */
       TX_PAGE = 0x40, RING = 0x46, RING_END = 0xc0 };

static unsigned base;
static u8 mac[6];
static u8 rx_frame[1536], tx_frame[1536];
static struct {
    u8 running, pstart, pstop, tpsr, rcr, tcr, dcr, imr, par[6], mar[8], curr;
} old;

static u8 reg(unsigned r)
{
    return (u8)inp(base + r);
}

static void set(unsigned r, unsigned value)
{
    outp(base + r, value);
}

static void remote(unsigned address, unsigned bytes, unsigned command)
{
    set(RBCR, bytes & 0xff);
    set(RBCR + 1, bytes >> 8);
    set(RSAR, address & 0xff);
    set(RSAR + 1, address >> 8);
    set(CR, command);
}

/* count bytes of the buffer RAM, rounded up to dwords. */
static void nic_read(unsigned address, void *buffer, unsigned count)
{
    count = (count + 3) & ~3u;
    remote(address, count, CR_READ);
    in_block((u16)(base + NIC_DATA), buffer, count / 4);
}

static void nic_ring(unsigned start, unsigned stop, unsigned curr)
{
    set(PSTART, start);
    set(PSTOP, stop);
    set(BNRY, curr == start ? stop - 1 : curr - 1);
}

static int nic_open(void)
{
    u32 prom[8];
    unsigned i, irq;
    memset(&old, 0, sizeof(old));
    base = wlan_nic(&irq);
    if (!base || reg(CR) == 0xff)
        return 0;
    if ((reg(CR) & 3) == 2) {
        old.running = 1;
        set(CR, CR_START | PAGE2);
        old.pstart = reg(PSTART);
        old.pstop = reg(PSTOP);
        old.tpsr = reg(TPSR);
        old.rcr = reg(RCR);
        old.tcr = reg(TCR);
        old.dcr = reg(DCR);
        old.imr = reg(IMR);
        set(CR, CR_START | PAGE1);
        for (i = 0; i < 6; i++)
            old.par[i] = reg(PAR + i);
        for (i = 0; i < 8; i++)
            old.mar[i] = reg(MAR + i);
        old.curr = reg(CURR);
    }
    set(CR, CR_STOP);
    set(IMR, 0);
    wait_ticks(1);
    set(DCR, 0x49);
    set(RCR, 0x20);
    set(TCR, 0x02);
    nic_ring(RING, RING_END, RING + 1);
    set(ISR, 0xff);
    nic_read(0, prom, sizeof(prom));
    for (i = 0; i < 6; i++)
        mac[i] = ((u8 *)prom)[2 * i];
    set(CR, CR_STOP | PAGE1);
    for (i = 0; i < 6; i++)
        set(PAR + i, mac[i]);
    for (i = 0; i < 8; i++)
        set(MAR + i, 0);
    set(CURR, RING + 1);
    set(CR, CR_START);
    set(TCR, 0);
    set(RCR, 0x04);
    return 1;
}

static void nic_close(void)
{
    unsigned i;
    if (!base)
        return;
    set(CR, CR_STOP);
    set(ISR, 0xff);
    if (old.running) {
        set(DCR, old.dcr);
        set(RCR, old.rcr);
        set(TCR, old.tcr);
        set(TPSR, old.tpsr);
        nic_ring(old.pstart, old.pstop, old.curr);
        set(CR, CR_STOP | PAGE1);
        for (i = 0; i < 6; i++)
            set(PAR + i, old.par[i]);
        for (i = 0; i < 8; i++)
            set(MAR + i, old.mar[i]);
        set(CURR, old.curr);
        set(CR, CR_START);
        set(ISR, 0xff);
        set(IMR, old.imr);
    }
    base = 0;
}

/* Sends tx_frame. */
static void nic_send(unsigned length)
{
    u32 start = BIOS_TICKS;
    if (length < 60) {
        memset(tx_frame + length, 0, 60 - length);
        length = 60;
    }
    while (reg(CR) & 4)
        if (BIOS_TICKS - start > 3)
            return;
    remote(TX_PAGE << 8, (length + 3) & ~3u, CR_WRITE);
    out_block((u16)(base + NIC_DATA), tx_frame, (length + 3) / 4);
    set(TPSR, TX_PAGE);
    set(TBCR, length & 0xff);
    set(TBCR + 1, length >> 8);
    set(CR, CR_SEND);
}

/* The ring's next frame into rx_frame: its length, or 0. */
static unsigned nic_receive(void)
{
    u8 head[4];
    unsigned page = reg(BNRY) + 1, curr, length;
    if (page >= RING_END)
        page = RING;
    set(CR, CR_START | PAGE1);
    curr = reg(CURR);
    set(CR, CR_START);
    if (page == curr)
        return 0;
    nic_read(page << 8, head, 4);
    length = head[2] | head[3] << 8;
    if (head[1] < RING || head[1] >= RING_END || length < 18 || length > sizeof(rx_frame)) {
        /* Not a frame: start the ring over at the card's end of it. */
        set(BNRY, curr == RING ? RING_END - 1 : curr - 1);
        return 0;
    }
    length -= 4;
    nic_read((page << 8) + 4, rx_frame, length);
    set(BNRY, head[1] == RING ? RING_END - 1 : head[1] - 1);
    set(ISR, 0x01);
    return length;
}

/* ---- IP ---------------------------------------------------------------------- */

enum { PORT = 4860, ETH = 14, IP = ETH + 20, UDP = IP + 8 };
static const u8 everyone[6] = { 0xff, 0xff, 0xff, 0xff, 0xff, 0xff };
static u8 my_ip[4], mask[4], gateway[4];
/* The PC: known from /S or from the first frame it sends. */
static u8 server_ip[4], server_mac[6];
static unsigned server_port = PORT;
static int server_given, server_known;

int net_server(const char *text)
{
    unsigned i;
    server_given = 0;
    server_port = PORT;
    for (i = 0; i < 5; i++) {
        unsigned n = 0;
        if (*text < '0' || *text > '9')
            return 0;
        do {
            n = n * 10 + *text++ - '0';
            if (n > (i < 4 ? 255u : 65535u))
                return 0;
        } while (*text >= '0' && *text <= '9');
        if (i == 4) {
            if (!n)
                return 0;
            server_port = n;
            break;
        }
        server_ip[i] = (u8)n;
        if (i == 3 && !*text)
            break;
        if (*text++ != (i < 3 ? '.' : ':'))
            return 0;
    }
    server_given = !*text;
    return server_given;
}

static unsigned be16(const u8 *p)
{
    return p[0] << 8 | p[1];
}

static void put_be16(u8 *p, unsigned v)
{
    p[0] = (u8)(v >> 8);
    p[1] = (u8)v;
}

static void eth(const u8 *to, unsigned type)
{
    memcpy(tx_frame, to, 6);
    memcpy(tx_frame + 6, mac, 6);
    put_be16(tx_frame + 12, type);
}

/* Sends length bytes already at tx_frame + UDP. */
static void udp_send(const u8 *to_mac, const u8 *to_ip, unsigned from, unsigned to, unsigned length)
{
    static u16 id;
    u8 *ip = tx_frame + ETH, *udp = tx_frame + IP;
    u32 sum = 0;
    int i;
    eth(to_mac, 0x0800);
    memset(ip, 0, 20);
    ip[0] = 0x45;
    put_be16(ip + 2, 28 + length);
    put_be16(ip + 4, ++id);
    ip[8] = 64;
    ip[9] = 17;
    memcpy(ip + 12, my_ip, 4);
    memcpy(ip + 16, to_ip, 4);
    for (i = 0; i < 20; i += 2)
        sum += be16(ip + i);
    sum = (sum & 0xffff) + (sum >> 16);
    put_be16(ip + 10, ~(sum + (sum >> 16)) & 0xffff);
    put_be16(udp, from);
    put_be16(udp + 2, to);
    put_be16(udp + 4, 8 + length);
    put_be16(udp + 6, 0);   /* no checksum: FETCH's frames have their own */
    nic_send(UDP + length);
}

static void arp_send(unsigned op, const u8 *to_mac, const u8 *target_mac, const u8 *target_ip)
{
    u8 *arp = tx_frame + ETH;
    eth(to_mac, 0x0806);
    put_be16(arp, 1);
    put_be16(arp + 2, 0x0800);
    arp[4] = 6;
    arp[5] = 4;
    put_be16(arp + 6, op);
    memcpy(arp + 8, mac, 6);
    memcpy(arp + 14, my_ip, 4);
    memcpy(arp + 18, target_mac, 6);
    memcpy(arp + 24, target_ip, 4);
    nic_send(ETH + 28);
}

/* Takes one frame in; a UDP datagram to port gives its length, its data
   then at rx_frame + UDP. Answers ARP requests and notes ARP replies. */
static u8 arp_ip[4], arp_mac[6];
static int arp_heard;

static unsigned udp_receive(unsigned port)
{
    unsigned n = nic_receive(), length;
    const u8 *arp = rx_frame + ETH, *ip = rx_frame + ETH;
    if (n < ETH + 28)
        return 0;
    if (be16(rx_frame + 12) == 0x0806) {
        if (be16(arp + 2) != 0x0800 || memcmp(arp + 24, my_ip, 4))
            return 0;
        if (be16(arp + 6) == 1) {
            u8 who_mac[6], who_ip[4];
            memcpy(who_mac, arp + 8, 6);
            memcpy(who_ip, arp + 14, 4);
            arp_send(2, who_mac, who_mac, who_ip);
        } else if (be16(arp + 6) == 2) {
            memcpy(arp_mac, arp + 8, 6);
            memcpy(arp_ip, arp + 14, 4);
            arp_heard = 1;
        }
        return 0;
    }
    /* IPv4 without options, whole, UDP. */
    if (be16(rx_frame + 12) != 0x0800 || ip[0] != 0x45 || (be16(ip + 6) & 0x3fff) || ip[9] != 17 ||
        be16(rx_frame + IP + 2) != port)
        return 0;
    length = be16(rx_frame + IP + 4);
    if (length < 8 || IP + length > n)
        return 0;
    return length - 8;
}

/* ---- DHCP ---------------------------------------------------------------------- */

static u8 *option(u8 *p, unsigned code, unsigned length, const void *value)
{
    *p++ = (u8)code;
    *p++ = (u8)length;
    memcpy(p, value, length);
    return p + length;
}

/* The message type of a reply to us, its options noted; or 0. */
static u8 dhcp_server[4], dns_servers[2][4];
static unsigned dns_count;

static unsigned dhcp_reply(unsigned length, u32 xid, u8 *address)
{
    const u8 *d = rx_frame + UDP, *p = d + 240, *end = d + length;
    unsigned type = 0;
    if (length < 244 || d[0] != 2 || le32(d + 4) != xid || memcmp(d + 28, mac, 6) ||
        memcmp(d + 236, "\x63\x82\x53\x63", 4))
        return 0;
    while (p + 2 <= end && *p != 255) {
        if (*p == 0) {
            p++;
            continue;
        }
        if (p + 2 + p[1] > end)
            break;
        if (p[0] == 53 && p[1] >= 1)
            type = p[2];
        else if (p[0] == 1 && p[1] == 4)
            memcpy(mask, p + 2, 4);
        else if (p[0] == 3 && p[1] >= 4)
            memcpy(gateway, p + 2, 4);
        else if (p[0] == 54 && p[1] == 4)
            memcpy(dhcp_server, p + 2, 4);
        else if (p[0] == 6 && p[1] >= 4) {
            for (dns_count = 0; dns_count < 2 && dns_count < p[1] / 4u; dns_count++)
                memcpy(dns_servers[dns_count], p + 2 + 4 * dns_count, 4);
        }
        p += 2 + p[1];
    }
    memcpy(address, d + 16, 4);
    return type;
}

static int dhcp(void)
{
    u32 xid = le32(mac + 2) ^ BIOS_TICKS * 0x9e3779b1u;
    u8 address[4], type = 1;
    int attempt;
    memset(my_ip, 0, 4);
    memset(gateway, 0, 4);
    memset(mask, 255, 4);
    dns_count = 0;
    for (attempt = 0; attempt < 8; attempt++) {
        u8 *d = tx_frame + UDP, *p;
        u32 start;
        memset(d, 0, 300);
        d[0] = 1;
        d[1] = 1;
        d[2] = 6;
        put_le32(d + 4, xid);
        d[10] = 0x80;   /* answer by broadcast */
        memcpy(d + 28, mac, 6);
        memcpy(d + 236, "\x63\x82\x53\x63", 4);
        p = option(d + 240, 53, 1, &type);
        p = option(p, 55, 3, "\x01\x03\x06");
        p = option(p, 12, 6, "FP-486");
        if (type == 3) {
            p = option(p, 50, 4, address);
            p = option(p, 54, 4, dhcp_server);
        }
        *p = 255;
        udp_send(everyone, everyone, 68, 67, 300);
        start = BIOS_TICKS;
        while (BIOS_TICKS - start < 36) {
            unsigned n = udp_receive(68), got;
            if (!n)
                continue;
            got = dhcp_reply(n, xid, address);
            if (type == 1 && got == 2) {
                type = 3;
                break;
            }
            if (type == 3 && got == 5) {
                memcpy(my_ip, address, 4);
                return 1;
            }
            if (type == 3 && got == 6) {
                type = 1;
                break;
            }
        }
    }
    return 0;
}

/* ---- The link -------------------------------------------------------------------- */

/* The MAC address to send to ip through: its own, or the gateway's. */
static int arp_lookup(const u8 *ip, u8 *to_mac)
{
    int attempt, i, local = 1;
    const u8 *hop;
    for (i = 0; i < 4; i++)
        if ((ip[i] ^ my_ip[i]) & mask[i])
            local = 0;
    hop = local ? ip : gateway;
    for (attempt = 0; attempt < 4; attempt++) {
        u32 start = BIOS_TICKS;
        arp_heard = 0;
        arp_send(1, everyone, (const u8 *)"\0\0\0\0\0\0", hop);
        while (BIOS_TICKS - start < 18) {
            udp_receive(0);
            if (arp_heard && !memcmp(arp_ip, hop, 4)) {
                memcpy(to_mac, arp_mac, 6);
                return 1;
            }
        }
    }
    return 0;
}

static int resolve(const u8 *ip)
{
    return arp_lookup(ip, server_mac);
}

static void net_close(void)
{
    nic_close();
}

/* The radio joined, the card ours and an address from DHCP: NULL, or why not. */
static const char *net_start(void)
{
    struct wlan_info w;
    u32 start = BIOS_TICKS;
    if (!wlan_present())
        return "no network card";
    /* The radio may still be joining after a restart. */
    while (!wlan_query(&w, 18) && w.state == W_JOINING && BIOS_TICKS - start < 180)
        wait_ticks(4);
    if (w.state != W_CONNECTED)
        return "the WLAN is not connected";
    if (!nic_open())
        return "no network card";
    if (!dhcp()) {
        nic_close();
        return "no address from DHCP";
    }
    return NULL;
}

static const char *net_open(void)
{
    const char *error = net_start();
    if (error)
        return error;
    server_known = server_given;
    if (server_given && !resolve(server_ip)) {
        nic_close();
        return "the PC does not answer";
    }
    return NULL;
}

static void net_send(const u8 *frame, unsigned length)
{
    memcpy(tx_frame + UDP, frame, length);
    udp_send(server_known ? server_mac : everyone, server_known ? server_ip : everyone, PORT, server_port, length);
}

static unsigned net_poll(u8 *frame)
{
    unsigned n = udp_receive(PORT);
    if (!n || !(n = frame_check(rx_frame + UDP, n)))
        return 0;
    if (!server_known) {
        memcpy(server_mac, rx_frame + 6, 6);
        memcpy(server_ip, rx_frame + ETH + 12, 4);
        server_port = be16(rx_frame + IP);
        server_known = 1;
    } else if (memcmp(rx_frame + ETH + 12, server_ip, 4))
        return 0;
    memcpy(frame, rx_frame + UDP, n);
    return n;
}

const struct link net_link = { "the network", 4, net_open, net_close, net_send, net_poll };

/* ---- DNS and NTP -------------------------------------------------------------------------- */

/* text as a.b.c.d: 1, or 0. */
static int dotted(const char *text, u8 *ip)
{
    unsigned i;
    for (i = 0; i < 4; i++) {
        unsigned n = 0, digits = 0;
        while (*text >= '0' && *text <= '9' && digits++ < 3)
            n = n * 10 + *text++ - '0';
        if (!digits || n > 255 || *text != (i < 3 ? '.' : 0))
            return 0;
        ip[i] = (u8)n;
        text++;
    }
    return 1;
}

static u32 net_random(void)
{
    static u32 state;
    state = state * 1103515245u + 12345u + BIOS_TICKS + le32(mac + 2);
    return state ^ state >> 15;
}

/* Asks a DNS server for name's IPv4 addresses: up to max of them and their
   count; 0 with *error when the server says there are none; -1 when it
   does not answer. */
static int dns_ask(const u8 *server, const u8 *hop, const char *name, u8 (*ips)[4], unsigned max,
                   const char **error)
{
    u8 query[12 + 256 + 4], *p = query + 12;
    unsigned id = net_random() & 0xffff, port = 49152 + (net_random() & 0x3fff), length, attempt;
    const char *label = name;
    memset(query, 0, 12);
    put_be16(query, id);
    query[2] = 1;       /* recursion desired */
    query[5] = 1;       /* one question */
    while (*label) {
        const char *dot = strchr(label, '.');
        unsigned n = dot ? (unsigned)(dot - label) : (unsigned)strlen(label);
        if (!n || n > 63 || p + n + 2 > query + 12 + 255) {
            *error = "the time server's name is not valid";
            return 0;
        }
        *p++ = (u8)n;
        memcpy(p, label, n);
        p += n;
        label += n + (dot != NULL);
    }
    *p++ = 0;
    put_be16(p, 1);     /* A */
    put_be16(p + 2, 1); /* IN */
    length = (unsigned)(p + 4 - query);
    for (attempt = 0; attempt < 3; attempt++) {
        u32 start = BIOS_TICKS;
        memcpy(tx_frame + UDP, query, length);
        udp_send(hop, server, port, 53, length);
        while (BIOS_TICKS - start < 36) {
            unsigned n = udp_receive(port), count, i, found = 0;
            const u8 *d = rx_frame + UDP, *at = d + length, *end = d + n;
            poll_pause();
            if (n < length || memcmp(rx_frame + ETH + 12, server, 4) || be16(d) != id || !(d[2] & 0x80) ||
                be16(d + 4) != 1 || memcmp(d + 12, query + 12, length - 12))
                continue;
            if (d[3] & 15) {
                *error = (d[3] & 15) == 3 ? "the time server's name is unknown" : "the name server failed";
                return 0;
            }
            count = be16(d + 6);
            for (i = 0; i < count && at < end; i++) {
                while (at < end && *at && (*at & 0xc0) != 0xc0)
                    at += *at + 1;
                at += at < end && *at ? 2 : 1;
                if (at + 10 > end || at + 10 + be16(at + 8) > end)
                    break;
                if (be16(at) == 1 && be16(at + 2) == 1 && be16(at + 8) == 4 && found < max)
                    memcpy(ips[found++], at + 10, 4);
                at += 10 + be16(at + 8);
            }
            if (!found)
                *error = "the time server's name has no IPv4 address";
            return (int)found;
        }
    }
    return -1;
}

static unsigned dns_lookup(const char *name, u8 (*ips)[4], unsigned max, const char **error)
{
    static const u8 nobody[4];
    u8 hop[6];
    unsigned i;
    /* Without a name server from DHCP, the router often is one. */
    if (!dns_count && memcmp(gateway, nobody, 4)) {
        memcpy(dns_servers[0], gateway, 4);
        dns_count = 1;
    }
    *error = dns_count ? "no answer from the name server" : "DHCP named no name server";
    for (i = 0; i < dns_count; i++) {
        int n;
        if (arp_lookup(dns_servers[i], hop) && (n = dns_ask(dns_servers[i], hop, name, ips, max, error)) >= 0)
            return (unsigned)n;
    }
    return 0;
}

static int ntp_ask(const u8 *ip, const u8 *hop, struct ntp_time *t)
{
    unsigned attempt, port = 49152 + (net_random() & 0x3fff);
    for (attempt = 0; attempt < 2; attempt++) {
        u8 cookie[8];
        u32 sent, start;
        put_le32(cookie, net_random());
        put_le32(cookie + 4, net_random() | 1);
        ntp_request(tx_frame + UDP, cookie);
        udp_send(hop, ip, port, NTP_PORT, NTP_SIZE);
        sent = start = BIOS_TICKS;
        while (BIOS_TICKS - start < 36) {
            unsigned n = udp_receive(port);
            u32 now = BIOS_TICKS;
            poll_pause();
            if (!n || memcmp(rx_frame + ETH + 12, ip, 4) || !ntp_answer(rx_frame + UDP, n, cookie, t))
                continue;
            /* The answer took half the round trip to come. */
            t->ticks = now - (now - sent) / 2;
            memcpy(t->address, ip, 4);
            return 1;
        }
    }
    return 0;
}

const char *net_time(const char *server, struct ntp_time *t)
{
    u8 ips[4][4], hop[6];
    unsigned count, i;
    const char *error = net_start();
    if (error)
        return error;
    if (dotted(server, ips[0]))
        count = 1;
    else
        count = dns_lookup(server, ips, 4, &error);
    for (i = 0; i < count; i++) {
        error = "the time server does not answer";
        if (arp_lookup(ips[i], hop) && ntp_ask(ips[i], hop, t)) {
            error = NULL;
            break;
        }
    }
    nic_close();
    return error;
}
