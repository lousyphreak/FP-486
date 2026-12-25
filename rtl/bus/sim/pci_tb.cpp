// Drives pci_config through wb_io_decode with random configuration-space
// traffic and checks every read against a model of the four functions
// (rtl/bus/pci_config.sv): the address register at CF8h for dword accesses
// only, the data port's byte lanes, missing functions and buses, the read-
// only headers, the 40h-7Fh registers and their reset values, the IDE
// function's command bits and BAR4, the NIC's command bits, BAR0 and
// interrupt line. Ports in the 16-byte block BAR4 names must reach the bus
// master while command bit 0 is set, ahead of the PCI ports and everything
// else; with the bit clear or BAR4 zero they must not. The same holds for
// the NIC's 32-byte block at BAR0, below the bus master's. Accesses to the
// ViRGE (00:02.0) go to the testbench's stand-in for its configuration
// space, whose replies come late; PIRQB (61h) must reach video_irq_route.
// The G3D core (00:04.0) has a header, command bits and two memory BARs, the
// Voodoo (00:05.0) one command bit, one memory BAR and initEnable at 40h.
#include "Vpci_tb.h"
#include <cinttypes>
#include <cstdint>
#include <cstdio>
#include <random>

static Vpci_tb t;
static uint64_t now = 0;
static int errors = 0;
#define CHECK(c, ...) do { if (!(c)) { if (errors++ < 20) { std::printf("FAIL at %" PRIu64 ": ", now); std::printf(__VA_ARGS__); std::printf("\n"); } } } while (0)

static std::mt19937_64 rng(1);
static unsigned rnd(unsigned n) { return rng() % n; }
static bool chance(int percent) { return (int)rnd(100) < percent; }

// The model.
enum { HOST, ISA, IDE, NIC, NONE, VGA, ACCEL, VOODOO };
static bool enable;
static uint32_t caddr;  // bits 23:2 of the address register, in place
static uint8_t ide_command;
static uint16_t bar;    // bits 15:4, in place
static uint8_t nic_command, nic_line;
static uint16_t nic_bar;  // bits 15:5, in place
static uint8_t g3d_command, g3d_line;
static uint32_t g3d_bar0, g3d_bar1;
static uint8_t voodoo_command;
static uint32_t voodoo_bar, voodoo_init;
static uint32_t scratch[4][16];
static uint32_t video_space[64];

static uint32_t scratch_default(int f, int r) {
    if (f == HOST) return r == 5 ? 0x01000000 : r == 8 || r == 9 ? 0x02020202 : 0;
    if (f == ISA) return r == 3 ? 0x0003004d : r == 8 ? 0x80808080 : r == 0xa ? 0x200 : r == 0xc ? 0x8080 :
                         r == 0xd ? 0x0c0c0000 : 0;
    return 0;
}

static void model_reset() {
    enable = false;
    caddr = 0;
    ide_command = 0;
    bar = 0;
    nic_command = nic_line = 0;
    nic_bar = 0;
    g3d_command = g3d_line = 0;
    g3d_bar0 = g3d_bar1 = 0;
    voodoo_command = 0;
    voodoo_bar = voodoo_init = 0;
    for (int f = 0; f < 4; f++)
        for (int r = 0; r < 16; r++) scratch[f][r] = scratch_default(f, r);
    for (int r = 0; r < 64; r++) video_space[r] = 0x53330000u | r;
}

static int target() {
    unsigned bus = caddr >> 16 & 0xff, dev = caddr >> 11 & 31, fn = caddr >> 8 & 7;
    if (!enable || bus) return NONE;
    if (dev == 0 && fn == 0) return HOST;
    if (dev == 1 && fn == 0) return ISA;
    if (dev == 1 && fn == 1) return IDE;
    if (dev == 3 && fn == 0) return NIC;
    if (dev == 2 && fn == 0) return VGA;
    if (dev == 4 && fn == 0) return ACCEL;
    if (dev == 5 && fn == 0) return VOODOO;
    return NONE;
}

static uint32_t config_read() {
    int f = target();
    unsigned r = caddr >> 2 & 63;
    if (f == NONE) return ~0u;
    if (f == VGA) return video_space[r];
    if (f == ACCEL) {
        if (r == 0 || r == 0xb) return 0x473310ee;
        if (r == 1) return 0x02800000u | g3d_command;
        if (r == 2) return 0x03800001;
        if (r == 4) return g3d_bar0;
        if (r == 5) return g3d_bar1;
        if (r == 0xf) return g3d_line;
        return 0;
    }
    if (f == VOODOO)
        return r == 0 ? 0x0001121a : r == 1 ? voodoo_command : r == 2 ? 0x04000002 : r == 4 ? voodoo_bar : r == 0x10 ? voodoo_init : 0;
    if (r >= 0x10 && r < 0x20) return scratch[f][r & 15];
    static const uint32_t host[] = {0x12378086, 0x02800006, 0x06000002, 0};
    static const uint32_t isa[] = {0x70008086, 0x02800007, 0x06010000, 0x00800000};
    if (f == HOST) return r < 4 ? host[r] : 0;
    if (f == ISA) return r < 4 ? isa[r] : 0;
    if (f == NIC) {
        if (r == 0 || r == 0xb) return 0x802910ec;
        if (r == 1) return 0x02000000u | nic_command;
        if (r == 2) return 0x02000000;
        if (r == 4) return nic_bar | 1;
        if (r == 0xf) return 0x100 | nic_line;
        return 0;
    }
    if (r == 0) return 0x70108086;
    if (r == 1) return 0x02800000 | ide_command;
    if (r == 2) return 0x01018000;
    if (r == 8) return bar | 1;
    return 0;
}

static void config_write(unsigned sel, uint32_t value) {
    int f = target();
    unsigned r = caddr >> 2 & 63;
    if (f == NONE) return;
    if (f == VGA) {
        for (int lane = 0; lane < 4; lane++)
            if (sel >> lane & 1) {
                video_space[r] &= ~(0xffu << 8 * lane);
                video_space[r] |= value & 0xffu << 8 * lane;
            }
    } else if (f == ACCEL) {
        uint32_t lanes = 0;
        for (int lane = 0; lane < 4; lane++) if (sel >> lane & 1) lanes |= 0xffu << 8 * lane;
        if (r == 1 && (sel & 1)) g3d_command = value & 3;
        if (r == 4) g3d_bar0 = ((g3d_bar0 & ~lanes) | (value & lanes)) & 0xffff0000;
        if (r == 5) g3d_bar1 = ((g3d_bar1 & ~lanes) | (value & lanes)) & 0xfe000000;
        if (r == 0xf && (sel & 1)) g3d_line = value;
    } else if (f == VOODOO) {
        uint32_t lanes = 0;
        for (int lane = 0; lane < 4; lane++) if (sel >> lane & 1) lanes |= 0xffu << 8 * lane;
        if (r == 1 && (sel & 1)) voodoo_command = value & 2;
        if (r == 4) voodoo_bar = ((voodoo_bar & ~lanes) | (value & lanes)) & 0xff000000;
        if (r == 0x10) voodoo_init = ((voodoo_init & ~lanes) | (value & lanes)) & 0xffff0fff;
    } else if (r >= 0x10 && r < 0x20) {
        for (int lane = 0; lane < 4; lane++)
            if (sel >> lane & 1) {
                scratch[f][r & 15] &= ~(0xffu << 8 * lane);
                scratch[f][r & 15] |= value & 0xffu << 8 * lane;
            }
    } else if (f == IDE && r == 1 && (sel & 1)) {
        ide_command = value & 5;
    } else if (f == IDE && r == 8) {
        if (sel & 1) bar = (bar & 0xff00) | (value & 0xf0);
        if (sel & 2) bar = (bar & 0x00ff) | (value & 0xff00);
    } else if (f == NIC && r == 1 && (sel & 1)) {
        nic_command = value & 3;
    } else if (f == NIC && r == 4) {
        if (sel & 1) nic_bar = (nic_bar & 0xff00) | (value & 0xe0);
        if (sel & 2) nic_bar = (nic_bar & 0x00ff) | (value & 0xff00);
    } else if (f == NIC && r == 0xf && (sel & 1)) {
        nic_line = value & 0xff;
    }
}

// What a dword access at port with these lanes returns, applying its write.
static uint32_t model_access(uint16_t port, unsigned sel, bool we, uint32_t value) {
    if ((ide_command & 1) && bar && (port & 0xfff0) == bar)
        return (port & 8 ? 0x0c0c0000 : 0x0b0b0000) | (port >> 4) << 4 | (port >> 2 & 3);
    if ((nic_command & 1) && nic_bar && (port & 0xffe0) == nic_bar)
        return 0x0e0e0000 | (port >> 4) << 4 | (port >> 2 & 3);
    if (port == 0xcf8 && sel == 0xf) {
        uint32_t got = (enable ? 0x80000000u : 0) | caddr;
        if (we) enable = value >> 31, caddr = value & 0x00fffffc;
        return got;
    }
    if (port == 0xcfc) {
        uint32_t got = config_read();
        if (we) config_write(sel, value);
        return got;
    }
    return ~0u;
}

static void tick() {
    t.clk = 1;
    t.eval();
    now++;
    t.clk = 0;
    t.eval();
}

static long n_access, n_bm, n_nic, n_config;
static void access(uint16_t port, unsigned sel, bool we, uint32_t value) {
    bool in_block = (ide_command & 1) && bar && (port & 0xfff0) == bar;
    bool in_nic = !in_block && (nic_command & 1) && nic_bar && (port & 0xffe0) == nic_bar;
    uint32_t want = model_access(port, sel, we, value);
    bool to_bm = in_block && !(port & 8), to_cd = in_block && (port & 8);
    n_access++;
    n_bm += in_block;
    n_nic += in_nic;
    n_config += !in_block && !in_nic && (port == 0xcfc || (port == 0xcf8 && sel == 0xf));
    t.addr = port >> 2;
    t.sel = sel;
    t.we = we;
    t.wdata = value;
    t.load = 1;
    tick();
    t.load = 0;
    t.cyc = 1;
    t.stb = 1;
    bool seen_bm = false, seen_cd = false, seen_nic = false;
    for (int n = 0;; n++) {
        t.eval();
        seen_bm |= t.bm_selected;
        seen_cd |= t.cd_selected;
        seen_nic |= t.nic_selected;
        if (t.ack) break;
        tick();
        t.stb = 0;
        if (n > 10) {
            CHECK(false, "no acknowledge for port %03x (bar %04x cmd %x nic %04x cmd %x)", port, bar, ide_command, nic_bar, nic_command);
            break;
        }
    }
    uint32_t got = t.rdata;
    tick();
    t.cyc = 0;
    t.stb = 0;
    t.eval();
    CHECK(seen_bm == to_bm, "port %04x sel %x: bus master %s", port, sel, to_bm ? "not selected" : "selected");
    CHECK(seen_cd == to_cd, "port %04x sel %x: CD-ROM bus master %s", port, sel, to_cd ? "not selected" : "selected");
    CHECK(seen_nic == in_nic, "port %04x sel %x: NIC %s", port, sel, in_nic ? "not selected" : "selected");
    if (!we) {
        uint32_t mask = 0;
        for (int lane = 0; lane < 4; lane++)
            if (sel >> lane & 1) mask |= 0xffu << 8 * lane;
        CHECK((got & mask) == (want & mask), "%s %04x sel %x: %08x, model %08x (address %08x)",
              we ? "write" : "read", port, sel, got & mask, want & mask, (enable ? 0x80000000u : 0) | caddr);
    }
    CHECK(t.bmiba == bar >> 4 && t.bm_io_enable == (ide_command & 1) && t.bm_master_enable == (ide_command >> 2 & 1),
          "outputs: BMIBA %03x io %d master %d, model %03x %d %d", t.bmiba, t.bm_io_enable, t.bm_master_enable,
          bar >> 4, ide_command & 1, ide_command >> 2 & 1);
    CHECK(t.nic_base == nic_bar >> 5 && t.nic_io_enable == (nic_command & 1) &&
          t.nic_irq_route == (scratch[ISA][8] >> 16 & 0xff) && t.video_irq_route == (scratch[ISA][8] >> 8 & 0xff),
          "NIC outputs: base %03x io %d route %02x, model %03x %d %02x", t.nic_base, t.nic_io_enable,
          t.nic_irq_route, nic_bar >> 5, nic_command & 1, scratch[ISA][8] >> 16 & 0xff);
    CHECK(t.g3d_enable == (g3d_command >> 1) && t.g3d_bar0 == g3d_bar0 >> 16 && t.g3d_bar1 == g3d_bar1 >> 25,
          "G3D outputs: %d %04x %02x", t.g3d_enable, t.g3d_bar0, t.g3d_bar1);
    CHECK(t.voodoo_enable == (voodoo_command >> 1) && t.voodoo_bar == voodoo_bar >> 24 && t.voodoo_init == voodoo_init,
          "Voodoo outputs: %d %02x %08x", t.voodoo_enable, t.voodoo_bar, t.voodoo_init);
}

static unsigned random_lanes() {
    static const unsigned lanes[] = {1, 2, 4, 8, 3, 6, 12, 15, 15, 15};
    return lanes[rnd(10)];
}

static uint32_t random_address() {
    uint32_t bus = chance(90) ? 0 : rnd(256);
    uint32_t dev = chance(80) ? (chance(70) ? rnd(2) : 2 + rnd(4)) : rnd(32);
    uint32_t fn = chance(80) ? rnd(2) : rnd(8);
    uint32_t reg = chance(30) ? rnd(4) : chance(30) ? 8 : chance(60) ? 0x10 + rnd(16) : rnd(64);
    return (chance(90) ? 0x80000000u : 0) | (uint32_t)rnd(128) << 24 * chance(10) | bus << 16 | dev << 11 | fn << 8 |
           reg << 2 | rnd(4) * chance(10);
}

static void do_reset() {
    t.reset = 1;
    tick();
    tick();
    t.reset = 0;
    model_reset();
}

int main(int argc, char **argv) {
    unsigned seed = argc > 1 ? std::atoi(argv[1]) : 1;
    long steps = argc > 2 ? std::atol(argv[2]) : 200000;
    rng.seed(seed);
    do_reset();
    // Directed: the IDs of the four functions and the ViRGE, then BAR4 and the block,
    // then BAR0 and the NIC's.
    for (int f = 0; f < 4; f++) {
        access(0xcf8, 0xf, true, 0x80000000u | (f == 3 ? 3u << 11 : f ? 1u << 11 | (f - 1u) << 8 : 0));
        access(0xcfc, 0xf, false, 0);
    }
    access(0xcf8, 0xf, true, 0x80001000);
    access(0xcfc, 0xf, false, 0);
    access(0xcf8, 0xf, true, 0x80000920);
    access(0xcfc, 0xf, true, 0xc001);
    access(0xcf8, 0xf, true, 0x80000904);
    access(0xcfc, 0x1, true, 0x05);
    for (int p = 0; p < 16; p += 4) access(0xc000 + p, 0xf, false, 0);
    access(0xc010, 0xf, false, 0);
    access(0xcf8, 0xf, true, 0x80001810);
    access(0xcfc, 0xf, true, 0xc101);
    access(0xcf8, 0xf, true, 0x80001804);
    access(0xcfc, 0x1, true, 0x01);
    for (int p = 0; p < 32; p += 4) access(0xc100 + p, 0xf, false, 0);
    for (long step = 0; step < steps; step++) {
        int roll = rnd(100);
        if (roll < 20) access(0xcf8, 0xf, true, random_address());
        else if (roll < 25) access(0xcf8, chance(50) ? 0xf : random_lanes(), false, 0);
        else if (roll < 28) access(0xcf8, random_lanes(), true, rng());
        else if (roll < 55) access(0xcfc, random_lanes(), false, 0);
        else if (roll < 75) {
            uint32_t value = rng();
            // Mostly plausible BARs and commands so the block moves around.
            if ((caddr >> 2 & 63) == 8 && chance(70)) value = (chance(80) ? 0xc000 + rnd(64) * 16 : rnd(4096) * 16) | 1;
            access(0xcfc, random_lanes(), true, value);
        } else if (roll < 92 && (bar || nic_bar)) {
            // Board devices below C00h are stubs without an acknowledge.
            uint16_t port = chance(50) && nic_bar ? nic_bar + rnd(8) * 4 + (chance(10) ? 32 : 0)
                                                  : bar + rnd(4) * 4 + (chance(10) ? 16 : 0);
            if (port >= 0xc00 || ((ide_command & 1) && bar && (port & 0xfff0) == bar) ||
                ((nic_command & 1) && nic_bar && (port & 0xffe0) == nic_bar))
                access(port, random_lanes(), chance(30), rng());
        }
        else if (roll < 96) {
            // Ports no board device claims, so only the decode under test can.
            uint16_t port = 0x0c00 + rnd(0x3d00) * 4;
            access(port, random_lanes(), chance(30), rng());
        } else if (roll < 99 && chance(50)) {
            // Place and enable the block, sometimes over a board device.
            access(0xcf8, 0xf, true, 0x80000920);
            access(0xcfc, chance(80) ? 0xf : 0x3, true, (chance(20) ? rnd(0x100) * 16 : 0xc000 + rnd(256) * 16) | 1);
            access(0xcf8, 0xf, true, 0x80000904);
            access(0xcfc, 0x1, true, chance(90) ? 5 : rnd(8));
        } else if (roll < 99) {
            // Place and enable the NIC's block, sometimes over the bus master's.
            access(0xcf8, 0xf, true, 0x80001810);
            access(0xcfc, chance(80) ? 0xf : 0x3, true, (chance(20) ? rnd(0x100) * 32 : 0xc000 + rnd(128) * 32) | 1);
            access(0xcf8, 0xf, true, 0x80001804);
            access(0xcfc, 0x1, true, chance(90) ? 1 : rnd(4));
        } else if (chance(10)) do_reset();
    }
    std::printf("%s seed %u: %ld accesses, %ld configuration, %ld bus master, %ld NIC, %d errors\n",
                errors ? "FAILED" : "PASSED", seed, n_access, n_config, n_bm, n_nic, errors);
    return errors != 0;
}
