// The RTL8029 and the Pico link (rtl/io/sim/net_tb.sv) against a model of
// the Pico firmware at its pins: READY, the acknowledge pulse and nibbles
// on SCK as pico_link.pio moves them, with the Pico's input delay, and the
// mailbox and network packets as firmware/pico/net.c builds them. The
// guest side drives the NIC as the NE2000 drivers do: the PROM, transmit,
// the receive ring with its filter and wrap, remote DMA in all widths, the
// interrupt, and the WLAN control channel at 55Dh/55Eh.
#include "Vnet_tb.h"
#include <cinttypes>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <deque>
#include <random>
#include <vector>

static Vnet_tb t;
static uint64_t now = 0;  // half ref_clk periods (2.5 ns)
static int errors = 0;
#define CHECK(c, ...) do { if (!(c)) { if (errors++ < 30) { std::printf("FAIL at %.3f us: ", now * 2.5e-3); \
    std::printf(__VA_ARGS__); std::printf("\n"); } } } while (0)

static std::mt19937 rng(1);
static unsigned rnd(unsigned n) { return rng() % n; }

using Bytes = std::vector<uint8_t>;
enum { PACKET_ETH = 1, PACKET_INFO = 2, PACKET_REPLY = 3 };
static const uint8_t station[6] = {0x02, 0x11, 0x22, 0x33, 0x44, 0x55};

// ---- The Pico.
struct Pico {
    enum State { WAIT_GRANT, ARMING, RX_READY, RX_ACK, RX_DATA, COMPUTE, TX_READY, TX_ACK, TX_DATA } state = WAIT_GRANT;
    int wait = 0;
    bool prev_sck = false;
    std::vector<uint8_t> nibbles, out;
    size_t out_pos = 0;
    std::deque<std::pair<uint64_t, uint8_t>> changes;
    bool drive_d0 = false, drive_all = false;
    uint8_t value = 0xf;
    // Network state.
    bool link = true, tx_room = true, info_pending = true;
    Bytes staged;
    std::deque<Bytes> rx_frames, replies;
    std::vector<Bytes> tx_frames;
    std::vector<std::pair<uint8_t, Bytes>> commands;
    uint8_t last_token = 0;
    long exchanges = 0, bad_requests = 0;
    bool silent = false;  // ignores requests, as a hung Pico would
    unsigned max_rx_queue = 0;

    static size_t padded(size_t n) { return n ? ((n + 3) & ~size_t(3)) + 4 : 0; }

    void reply_to(const Bytes &req) {
        Bytes rep(256, 0);
        std::memcpy(rep.data(), "FPR1", 4);
        std::memset(rep.data() + 252, 0xff, 4);
        unsigned tx_len = req[218] | req[219] << 8;
        if (req.size() != 256 + padded(tx_len))
            bad_requests++;
        bool new_session = req[4] & 0x20;
        if (new_session) {
            staged.clear();
            info_pending = true;
            last_token = 0;
        }
        if (tx_len && req.size() >= 256 + tx_len)
            tx_frames.emplace_back(req.begin() + 256, req.begin() + 256 + tx_len);
        uint8_t token = req[23];
        if (token && token != last_token) {
            last_token = token;
            commands.emplace_back(token, Bytes(req.begin() + 88, req.begin() + 216));
        }
        rep[23] = (link ? 1 : 0) | (tx_room ? 2 : 0) | 4;
        // The packet announced last time, then the next one.
        if (!staged.empty()) {
            rep.insert(rep.end(), staged.begin(), staged.end());
            while (rep.size() % 4) rep.push_back(0);
            for (int i = 0; i < 4; i++) rep.push_back(0xff);
        }
        staged.clear();
        uint8_t type = 0;
        if (info_pending) {
            type = PACKET_INFO;
            staged = {PACKET_INFO, 0, 10, 0};
            staged.insert(staged.end(), station, station + 6);
            info_pending = false;
        } else if (!replies.empty()) {
            type = PACKET_REPLY;
            staged = replies.front();
            replies.pop_front();
        } else if ((req[4] & 0x40) && !rx_frames.empty()) {
            type = PACKET_ETH;
            Bytes &f = rx_frames.front();
            staged = {PACKET_ETH, 0, uint8_t(f.size() + 4), uint8_t((f.size() + 4) >> 8)};
            staged.insert(staged.end(), f.begin(), f.end());
            rx_frames.pop_front();
        }
        rep[218] = staged.size() & 0xff;
        rep[219] = (staged.size() >> 8 & 0x0f) | type << 4;
        out.clear();
        for (uint8_t b : rep) {
            out.push_back(b & 15);
            out.push_back(b >> 4);
        }
        exchanges++;
    }

    // After each rising ref_clk edge.
    void edge(bool sck, bool cs_n, uint8_t bus) {
        bool rise = sck && !prev_sck;
        prev_sck = sck;
        while (!changes.empty() && changes.front().first <= now) {
            value = changes.front().second;
            changes.pop_front();
        }
        if (wait) {
            wait--;
            return;
        }
        switch (state) {
        case WAIT_GRANT:
            if (!cs_n) {
                drive_all = false;
                changes.clear();
                state = ARMING;
                wait = 40;
            }
            break;
        case ARMING:
            if (silent) break;
            drive_d0 = true;
            value = 0;
            state = RX_READY;
            break;
        case RX_READY:
            if (rise) {
                drive_d0 = false;
                value = 0xf;
                state = RX_ACK;
            }
            break;
        case RX_ACK:
            if (!sck) {
                nibbles.clear();
                state = RX_DATA;
            }
            break;
        case RX_DATA:
            if (rise)
                nibbles.push_back(bus & 15);
            if (cs_n) {
                Bytes req(nibbles.size() / 2);
                for (size_t i = 0; i < req.size(); i++)
                    req[i] = nibbles[2 * i] | nibbles[2 * i + 1] << 4;
                if (req.size() < 256 || std::memcmp(req.data(), "FPQ1", 4)) {
                    bad_requests++;
                    state = WAIT_GRANT;
                    break;
                }
                reply_to(req);
                state = COMPUTE;
                wait = 100 + rnd(200);
            }
            break;
        case COMPUTE:
            drive_all = true;
            value = 0;
            state = TX_READY;
            break;
        case TX_READY:
            if (rise)
                state = TX_ACK;
            break;
        case TX_ACK:
            if (!sck) {
                out_pos = 0;
                state = TX_DATA;
            }
            break;
        case TX_DATA:
            if (rise && out_pos < out.size())
                changes.emplace_back(now + 2 * 5, out[out_pos++]);
            if (!cs_n)
                state = WAIT_GRANT;
            break;
        }
    }
};
static Pico pico;

static void half() {
    now++;
    t.ref_clk = now & 1;
    t.clk = now >> 1 & 1;
    t.pico_drive_d0 = pico.drive_d0;
    t.pico_drive_all = pico.drive_all;
    t.pico_out = pico.value;
    t.eval();
    if (t.ref_clk)
        pico.edge(t.pico_sck, t.pico_cs_n, t.bus);
    if (pico.rx_frames.size() > pico.max_rx_queue) pico.max_rx_queue = pico.rx_frames.size();
}
// To the next rising edge of the bus clock.
static void bus_clock() {
    do half(); while ((now & 3) != 2);
}
static void run_us(double us) {
    for (uint64_t end = now + uint64_t(us * 400); now < end;) half();
}

// ---- Guest I/O.
static uint32_t io(uint16_t port, unsigned sel, bool we, uint32_t value) {
    t.addr = port >> 2;
    t.sel = sel;
    t.we = we;
    t.wdata = value;
    t.cyc = 1;
    t.stb = 1;
    bus_clock();
    t.stb = 0;
    for (int n = 0; !t.ack; n++) {
        bus_clock();
        if (n > 200) {
            CHECK(false, "no acknowledge for port %04x", port);
            break;
        }
    }
    uint32_t got = t.rdata;
    t.cyc = 0;
    bus_clock();
    return got;
}
static uint8_t inb(uint16_t port) { return io(port & ~3, 1u << (port & 3), false, 0) >> 8 * (port & 3); }
static void outb(uint16_t port, uint8_t v) { io(port & ~3, 1u << (port & 3), true, uint32_t(v) << 8 * (port & 3)); }
static uint16_t inw(uint16_t port) { return io(port & ~3, 3u << (port & 3), false, 0) >> 8 * (port & 3); }
static void outw(uint16_t port, uint16_t v) { io(port & ~3, 3u << (port & 3), true, uint32_t(v) << 8 * (port & 3)); }
static uint32_t inl(uint16_t port) { return io(port, 15, false, 0); }
static void outl(uint16_t port, uint32_t v) { io(port, 15, true, v); }

// ---- An NE2000 driver.
enum { BASE = 0xc100, CR = BASE, DATA = BASE + 0x10, RESET = BASE + 0x1f };
enum { PSTART = 0x46, PSTOP = 0x80, TPSR = 0x40 };
static int mode = 2;  // remote DMA width: 1, 2 or 4 bytes

static void reg(int page, int r, uint8_t v) {
    outb(CR, page << 6 | 0x22);
    outb(BASE + r, v);
}
static uint8_t get(int page, int r) {
    outb(CR, page << 6 | 0x22);
    return inb(BASE + r);
}

static void dma_setup(uint16_t addr, uint16_t count, bool write) {
    outb(CR, 0x22);
    outb(BASE + 0x0a, count & 0xff);
    outb(BASE + 0x0b, count >> 8);
    outb(BASE + 0x08, addr & 0xff);
    outb(BASE + 0x09, addr >> 8);
    outb(CR, write ? 0x12 : 0x0a);
}
static Bytes dma_read(uint16_t addr, uint16_t count) {
    unsigned step = mode;
    uint16_t asked = (count + step - 1) / step * step;
    dma_setup(addr, asked, false);
    Bytes b;
    for (unsigned i = 0; i < asked; i += step) {
        uint32_t v = step == 4 ? inl(DATA) : step == 2 ? inw(DATA) : inb(DATA);
        for (unsigned j = 0; j < step; j++) b.push_back(v >> 8 * j);
    }
    b.resize(count);
    CHECK(get(0, 7) & 0x40, "remote read of %u bytes at %04x: no RDC", count, addr);
    reg(0, 7, 0x40);
    return b;
}
static void dma_write(uint16_t addr, const Bytes &data) {
    unsigned step = mode;
    Bytes b = data;
    while (b.size() % step) b.push_back(0);
    dma_setup(addr, b.size(), true);
    for (size_t i = 0; i < b.size(); i += step) {
        uint32_t v = 0;
        for (unsigned j = 0; j < step; j++) v |= uint32_t(b[i + j]) << 8 * j;
        if (step == 4) outl(DATA, v);
        else if (step == 2) outw(DATA, v);
        else outb(DATA, v);
    }
    CHECK(get(0, 7) & 0x40, "remote write of %zu bytes at %04x: no RDC", b.size(), addr);
    reg(0, 7, 0x40);
}

static uint8_t mar[8];
static void nic_init(uint8_t rcr) {
    outb(CR, 0x21);
    inb(RESET);
    outb(RESET, 0);
    CHECK(inb(BASE + 7) & 0x80, "reset: ISR %02x", inb(BASE + 7));
    reg(0, 0x0e, mode == 1 ? 0x48 : 0x49);
    reg(0, 0x0a, 0);
    reg(0, 0x0b, 0);
    reg(0, 0x0c, 0x20);
    reg(0, 0x0d, 0x02);
    reg(0, 0x01, PSTART);
    reg(0, 0x04, TPSR);
    reg(0, 0x02, PSTOP);
    reg(0, 0x03, PSTART);
    reg(0, 0x07, 0xff);
    reg(0, 0x0f, 0x00);
    outb(CR, 0x61);
    for (int i = 0; i < 6; i++) outb(BASE + 1 + i, station[i]);
    for (int i = 0; i < 8; i++) outb(BASE + 8 + i, mar[i]);
    outb(BASE + 7, PSTART + 1);
    outb(CR, 0x22);
    reg(0, 0x07, 0xff);
    reg(0, 0x0f, 0x1f);
    reg(0, 0x0d, 0x00);
    reg(0, 0x0c, rcr);
}

static uint8_t bnry_next() {
    uint8_t b = get(0, 3) + 1;
    return b >= PSTOP ? PSTART : b;
}
// One frame from the ring, or none.
static bool receive(Bytes &frame, uint8_t *status = nullptr) {
    uint8_t next = bnry_next(), curr = get(1, 7);
    if (next == curr) return false;
    Bytes h = dma_read(next << 8, 4);
    unsigned len = h[2] | h[3] << 8;
    if (status) *status = h[0];
    frame = dma_read((next << 8) + 4, len - 4);
    uint8_t after = h[1];
    CHECK(after >= PSTART && after < PSTOP, "next page %02x", after);
    unsigned pages = (len + 4 + 255) / 256;
    unsigned want = next + pages >= PSTOP ? next + pages - (PSTOP - PSTART) : next + pages;
    CHECK(after == want, "next page %02x for %u bytes at %02x, want %02x", after, len, next, want);
    reg(0, 3, after == PSTART ? PSTOP - 1 : after - 1);
    return true;
}

static Bytes frame_to(const uint8_t *dest, unsigned len) {
    Bytes f(len);
    for (auto &b : f) b = rng();
    std::memcpy(f.data(), dest, 6);
    return f;
}

static uint32_t hash_index(const uint8_t *addr) {
    uint32_t crc = 0xffffffff;
    for (int i = 0; i < 6; i++) {
        uint8_t b = addr[i];
        for (int j = 0; j < 8; j++) {
            bool carry = (crc >> 31) ^ (b & 1);
            crc <<= 1;
            b >>= 1;
            if (carry) crc = (crc ^ 0x04c11db6) | 1;
        }
    }
    return crc >> 26;
}

static void wait_for(const char *what, bool (*done)(), double us) {
    for (double t0 = 0; t0 < us; t0 += 1) {
        if (done()) return;
        run_us(1);
    }
    CHECK(false, "timed out waiting for %s", what);
}

int main(int argc, char **argv) {
    unsigned seed = argc > 1 ? std::atoi(argv[1]) : 1;
    rng.seed(seed);
    t.reset = 1;
    t.nic_reset = 1;
    run_us(1);
    t.reset = 0;
    t.nic_reset = 0;

    // The link comes up and the station address arrives.
    // The link waits 20 ms after reset before its first exchange.
    wait_for("the link", [] { return bool(t.online); }, 30000);
    wait_for("the station address", [] { return (inb(0x55e) & 0xc0) == 0xc0; }, 200);
    CHECK((inb(0x55e) & 0x0c) == 0x0c, "WLAN status %02x", inb(0x55e));
    std::printf("mac %012" PRIx64 " bad requests %ld exchanges %ld\n", (uint64_t)t.mac, pico.bad_requests, pico.exchanges);

    for (mode = 1; mode <= 4; mode *= 2) {
        std::printf("remote DMA %d bytes wide\n", mode);
        std::memset(mar, 0, sizeof(mar));
        nic_init(0x04);
        // The PROM: each octet doubled, then 57h 57h.
        Bytes prom = dma_read(0, 32);
        for (int i = 0; i < 32; i++) {
            uint8_t want = i < 12 ? station[i / 2] : i >= 28 ? 0x57 : 0;
            CHECK(prom[i] == want, "PROM byte %d: %02x, want %02x", i, prom[i], want);
        }
        CHECK(get(0, 0x0a) == 0x50 && get(0, 0x0b) == 0x43, "RTL8029 ID %02x %02x", get(0, 0x0a), get(0, 0x0b));
        CHECK(get(3, 0x0e) == 0x29 && get(3, 0x0f) == 0x80, "8029AS ID %02x %02x", get(3, 0x0e), get(3, 0x0f));
        outb(CR, 0x22);

        // Buffer RAM through every width, across the end of the ring.
        Bytes pattern(600);
        for (auto &b : pattern) b = rng();
        dma_write(0x5000, pattern);
        CHECK(dma_read(0x5000, 600) == pattern, "buffer RAM round trip");

        // Transmit, with the WLAN up and down.
        for (int n = 0; n < 6; n++) {
            bool up = n != 3;
            pico.link = up;
            static bool want_up;
            want_up = up;
            wait_for("the WLAN link state", [] { return bool(inb(0x55e) & 4) == want_up; }, 500);
            static const uint8_t peer[6] = {0x00, 0x0c, 0x29, 0x01, 0x02, 0x03};
            Bytes f = frame_to(peer, n == 0 ? 1514 : n == 1 ? 60 : 42 + rnd(1400));
            size_t sent = pico.tx_frames.size();
            dma_write(TPSR << 8, f);
            reg(0, 4, TPSR);
            reg(0, 5, f.size() & 0xff);
            reg(0, 6, f.size() >> 8);
            outb(CR, 0x26);
            wait_for("transmit", [] { return bool(t.irq); }, 500);
            uint8_t isr = get(0, 7), tsr = get(0, 4);
            CHECK(isr & 0x02, "transmit: ISR %02x", isr);
            CHECK(tsr == (up ? 0x01 : 0x11), "transmit %d: TSR %02x with the WLAN %s (status %02x, %ld exchanges, %zu bytes)",
                  n, tsr, up ? "up" : "down", inb(0x55e), pico.exchanges, f.size());
            CHECK(!(get(0, 0) & 0x04), "TXP still set");
            reg(0, 7, 0x02);
            CHECK(!t.irq, "IRQ still raised");
            if (up) {
                CHECK(pico.tx_frames.size() == sent + 1, "transmit: %zu frames at the Pico", pico.tx_frames.size() - sent);
                if (pico.tx_frames.size() == sent + 1)
                    CHECK(pico.tx_frames.back() == f, "transmit: frame of %zu bytes differs", f.size());
            } else
                CHECK(pico.tx_frames.size() == sent, "transmit with the WLAN down reached the Pico");
        }
        pico.link = true;

        // Receive: unicast, others', broadcast, multicast by hash, runts,
        // full frames, more than the ring holds at once.
        static const uint8_t other[6] = {0x02, 0x11, 0x22, 0x33, 0x44, 0x56};
        static const uint8_t bcast[6] = {0xff, 0xff, 0xff, 0xff, 0xff, 0xff};
        static const uint8_t group_in[6] = {0x01, 0x00, 0x5e, 0x00, 0x00, 0x01};
        static const uint8_t group_out[6] = {0x01, 0x00, 0x5e, 0x7f, 0x12, 0x34};
        uint32_t hi = hash_index(group_in), ho = hash_index(group_out);
        CHECK(hi != ho, "test groups share a hash bucket");
        std::memset(mar, 0, sizeof(mar));
        mar[hi >> 3] |= 1 << (hi & 7);
        nic_init(0x0c);
        std::deque<Bytes> want;
        for (int n = 0; n < 120; n++) {
            int kind = rnd(10);
            const uint8_t *dest = kind < 4 ? station : kind < 5 ? other : kind < 7 ? bcast : kind < 8 ? group_in
                                : kind < 9 ? group_out : station;
            unsigned len = kind == 9 ? 14 + rnd(46) : rnd(4) == 0 ? 1514 : 14 + rnd(1500);
            Bytes f = frame_to(dest, len);
            pico.rx_frames.push_back(f);
            if (dest != other && dest != group_out) {
                while (f.size() < 60) f.push_back(0);
                want.push_back(f);
            }
        }
        size_t got = 0;
        Bytes f_unused;
        // The guest lets the ring fill first; the Pico must then hold back.
        run_us(3000);
        for (int idle = 0; idle < 3000 && (!want.empty()); ) {
            Bytes f;
            uint8_t status;
            if (receive(f, &status)) {
                idle = 0;
                CHECK(!want.empty(), "an extra frame of %zu bytes", f.size());
                if (want.empty()) break;
                Bytes &w = want.front();
                // The padding of a runt is not the sender's.
                bool same = f.size() == w.size() && std::equal(f.begin(), f.begin() + std::min<size_t>(f.size(), w.size()),
                                                               w.begin()) ;
                if (w.size() == 60) same = f.size() == 60 && std::equal(f.begin(), f.begin() + 14, w.begin());
                CHECK(same, "frame %zu: %zu bytes, want %zu", got, f.size(), w.size());
                CHECK((status & 0x01) && bool(status & 0x20) == bool(w[0] & 1), "frame %zu: status %02x", got, status);
                want.pop_front();
                got++;
                reg(0, 7, 0x01);
            } else {
                idle++;
                run_us(5);
            }
        }
        CHECK(want.empty(), "%zu frames never arrived (%zu arrived)", want.size(), got);
        CHECK(pico.rx_frames.empty(), "%zu frames still at the Pico", pico.rx_frames.size());
        // Promiscuous mode takes the others' frames too, once those still
        // on their way have met the old filter.
        run_us(300);
        CHECK(!receive(f_unused), "a frame after the last wanted one");
        nic_init(0x14);
        pico.rx_frames.push_back(frame_to(other, 100));
        run_us(200);
        Bytes f;
        bool any = receive(f);
        CHECK(any && f.size() == 100, "promiscuous: %s (%zu bytes, %zu queued, CURR %02x BNRY %02x)",
              any ? "wrong frame" : "no frame", f.size(), pico.rx_frames.size(), get(1, 7), get(0, 3));
    }

    // The WLAN control channel: a command and its reply.
    outb(0x55e, 1);
    const char *cmd = "\x02\x04test\x08password";
    for (size_t i = 0; i < 15; i++) outb(0x55d, cmd[i]);
    outb(0x55e, 2);
    CHECK(inb(0x55e) & 1, "command not pending");
    wait_for("the command", [] { return !pico.commands.empty(); }, 200);
    if (!pico.commands.empty()) {
        auto &c = pico.commands.back();
        CHECK(std::memcmp(c.second.data(), cmd, 15) == 0, "command bytes differ");
        Bytes reply = {PACKET_REPLY, c.first, 0, 0};
        for (int i = 0; i < 300; i++) reply.push_back(i * 7);
        reply[2] = reply.size() & 0xff;
        reply[3] = reply.size() >> 8;
        pico.replies.push_back(reply);
        wait_for("the reply", [] { return (inb(0x55e) & 3) == 2; }, 200);
        for (size_t i = 0; i < reply.size(); i++) {
            uint8_t b = inb(0x55d);
            CHECK(b == reply[i], "reply byte %zu: %02x, want %02x", i, b, reply[i]);
        }
    }
    // The 93C46: READ of words 1-3 gives the station address.
    outb(CR, 0xe1);
    for (int w = 1; w <= 3; w++) {
        auto ee = [](int cs, int sk, int di) { outb(BASE + 1, 0x80 | cs << 3 | sk << 2 | di << 1); };
        uint32_t bits = 0x180 | w, word = 0;
        ee(1, 0, 0);
        for (int i = 8; i >= 0; i--) {
            int b = bits >> i & 1;
            ee(1, 0, b);
            ee(1, 1, b);
        }
        for (int i = 0; i < 16; i++) {
            ee(1, 0, 0);
            ee(1, 1, 0);
            word = word << 1 | (inb(BASE + 1) & 1);
        }
        ee(0, 0, 0);
        uint16_t want = station[2 * w - 2] | station[2 * w - 1] << 8;
        CHECK(word == want, "EEPROM word %d: %04x, want %04x", w, word, want);
    }
    outb(BASE + 1, 0);
    outb(CR, 0x22);

    // A hung Pico: the frame in flight completes with carrier lost, the link
    // starts a new session, and frames flow again.
    mode = 2;
    nic_init(0x04);
    pico.silent = true;
    run_us(100);
    static const uint8_t peer[6] = {0x00, 0x0c, 0x29, 0x01, 0x02, 0x03};
    Bytes lost = frame_to(peer, 300);
    dma_write(TPSR << 8, lost);
    reg(0, 5, lost.size() & 0xff);
    reg(0, 6, lost.size() >> 8);
    outb(CR, 0x26);
    // The link gives up on a transfer after 200 ms.
    wait_for("the transmit to fail", [] { return bool(t.irq); }, 300000);
    CHECK(get(0, 4) == 0x11, "transmit on a hung link: TSR %02x", get(0, 4));
    reg(0, 7, 0xff);
    CHECK(!(inb(0x55e) & 0x80), "link still up");
    pico.silent = false;
    wait_for("the link to return", [] { return (inb(0x55e) & 0x84) == 0x84; }, 50000);
    pico.rx_frames.push_back(frame_to(station, 200));
    wait_for("a frame after the new session", [] { return bool(t.irq); }, 1000);
    Bytes after;
    CHECK(receive(after) && after.size() == 200, "no frame after the new session");

    // The Pico that came back gets the network again, ahead of the guest's
    // next command. A disconnect ends that.
    auto answer = [](uint8_t token) {
        Bytes reply = {PACKET_REPLY, token, 6, 0, 0, 0};
        pico.replies.push_back(reply);
    };
    auto restart = [] {
        pico.silent = true;
        wait_for("the link to drop", [] { return !(inb(0x55e) & 0x80); }, 300000);
        pico.commands.clear();
        pico.silent = false;
        wait_for("the link to return", [] { return (inb(0x55e) & 0x80) != 0; }, 50000);
    };
    auto is_join = [&](const std::pair<uint8_t, Bytes> &c) {
        return c.first == 255 && std::memcmp(c.second.data(), cmd, 15) == 0;
    };
    auto submit = [](std::initializer_list<uint8_t> bytes) {
        outb(0x55e, 1);
        for (uint8_t b : bytes) outb(0x55d, b);
        outb(0x55e, 2);
    };
    run_us(100);
    CHECK(pico.commands.size() == 2 && is_join(pico.commands.back()), "no join after the Pico returned");
    CHECK(!(inb(0x55e) & 1), "the join shows as the guest's command");
    answer(255);
    run_us(100);
    for (int n = 0; n < 300; n++) {  // past the tokens' wrap
        size_t had = pico.commands.size();
        submit({1});
        static size_t want;
        want = had + 1;
        wait_for("a command after the join", [] { return pico.commands.size() >= want; }, 200);
        CHECK(pico.commands.back().second[0] == 1 && pico.commands.back().first != 255, "command %d: op %u token %u",
              n, pico.commands.back().second[0], pico.commands.back().first);
        answer(pico.commands.back().first);
        wait_for("its reply", [] { return (inb(0x55e) & 3) == 2; }, 200);
    }
    // A command the guest gave while the Pico was away waits for the join.
    pico.silent = true;
    wait_for("the link to drop", [] { return !(inb(0x55e) & 0x80); }, 300000);
    pico.commands.clear();
    submit({1});
    pico.silent = false;
    wait_for("the link to return", [] { return (inb(0x55e) & 0x80) != 0; }, 50000);
    run_us(100);
    CHECK(pico.commands.size() == 1 && is_join(pico.commands[0]), "the join does not come first");
    answer(255);
    run_us(100);
    CHECK(pico.commands.size() == 2 && pico.commands[1].second[0] == 1, "the waiting command did not follow");
    answer(pico.commands.back().first);
    wait_for("its reply", [] { return (inb(0x55e) & 3) == 2; }, 200);
    submit({3});
    run_us(100);
    answer(pico.commands.back().first);
    wait_for("the disconnect's reply", [] { return (inb(0x55e) & 3) == 2; }, 200);
    restart();
    run_us(200);
    CHECK(pico.commands.empty(), "a join after a disconnect");
    CHECK(pico.bad_requests == 0, "%ld malformed requests", pico.bad_requests);
    std::printf("%s seed %u: %ld exchanges, %zu frames sent, %d errors\n", errors ? "FAILED" : "PASSED", seed,
                pico.exchanges, pico.tx_frames.size(), errors);
    return errors != 0;
}
