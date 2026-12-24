// Verilator testbench for the S3 ViRGE/DX core (virge.sv), phases 1 to 3:
// host interface, PCI configuration, extended registers, address decode,
// FIFOs, status and interrupts, S3d register file, the CPU path to video
// memory through the MIU, VGA (registers, graphics controller, CRTC timing,
// DAC), the display, compared frame by frame with 86Box's renderer, and the
// S3d 2D unit, compared with 86Box's video memory after every command.
//
// The reference is 86Box's vid_s3_virge.c at a pinned commit, patched by
// virge_reference_patch.py and run in the stub environment of
// virge_ref_env.c. Both take the same host accesses. Where 86Box does not
// model something, a databook model in this file stands in.
//
// Video memory sits behind a DDR3 model with random stalls (including
// another master's 16-line turns) and a latency from idle up to 400 clocks.
// Results must not depend on it.
//
// The command DMA's ring sits in a model of system memory: the CPU's writes
// stay in a buffer until the core asks for them (ring_sync), or a while.
//
// Deviations from 86Box. The reference is patched to follow the databook
// for these (see virge_reference_patch.py):
//   - SR08 is 8 bits; SR09-SR1C need SR08 = xxxx0110b; nothing above SR1F.
//   - CR36 (bits 7-2), CR37, CR68, CR6F need CR39 = A5h; CR37 does not use
//     the CR38 key; CR2D-CR30 are read-only; nothing from CRA0 up.
//   - CR33 bit 2 and CR5C read back as written.
//   - CR31, CR35, CR51, CR69 and CR6A are separate registers. The CPU bank
//     is CR6A bits 5-0 when non-zero, else CR51 bits 3-2 and CR35 bits 3-0,
//     enabled by CR31 bit 0; display start bits 19-16 are CR69 bits 3-0
//     when non-zero, else CR51 bits 1-0 and CR31 bits 5-4. 86Box aliases
//     them to two variables the last write sets.
//   - The CRTC offset counts 8-byte units at 24 bpp too (86Box: 3/4 of it).
//   - No PCI capability bytes above the header.
//   - 2D transparency (19.3, CMD_SET bit 9) only for image transfers, colour
//     only at 8 and 16 bpp, comparing the pixel. 86Box also keys screen
//     sources and 24 bpp, and compares the whole rest of the image dword.
//   - 2D FDO (bits 13-12) skips leading bytes of the first image dword, and
//     DE (bit 5) clear draws nothing. 86Box ignores both.
//   - 2D ITA (bits 11-10): the next line starts with what is left after the
//     alignment, even less than a pixel. 86Box drops a colour pixel's
//     leftover bits at a line end and garbles a remainder below a pixel.
//   - Rectangle fill, line and polygon force the pattern to PAT_FG_CLR
//     (19.3, ROPs); 86Box patterns polygons.
// Compared against the databook model here instead of 86Box:
//   - MM8504: interrupt enables at the databook positions (HD 7, CD 12,
//     3DF 13), free S3d slots and engine idle from the real FIFO, bit 3 for
//     the command FIFO (86Box sets it with bit 6 when its S3d queue drains),
//     bits 15-14 read 0.
//   - MM850C keeps bits 4 and 1-0 only; bits 9-6 show the free command slots.
//   - MM8200-MM8224 read back (86Box returns FFFFFFFFh) and are reset with the
//     S3d engine; the video DMA registers are plain storage.
//   - Command DMA: 86Box clears both pointers on every write to MM859C,
//     forgets a block that goes on past a write pointer update, sets the
//     done bits when its S3d queue drains and ignores the PCI bus master
//     enable. The dma test gives the reference the same writes directly.
//   - The PCI configuration mirror at MMIO 8000h-80FFh (86Box sends these
//     accesses to the VGA ports).
//   - S3d registers are one physical register per mnemonic, shared between
//     2D and 3D (86Box keeps separate 2D and 3D copies), store only their
//     documented bits, accept byte enables, and all read back.
//   - Streams registers (MM8180-MM81FC) keep their documented bits (databook
//     20), read FFFFFFFFh where there is no register, and MM81EC starts at
//     3000h. 86Box keeps whole dwords for some and FFFFFFFFh for others.
//   - The 64 KiB linear window (CR58 size 00b), which 86Box routes through
//     its VGA path: CR6A bits 5-0 select the bank when CR31 bit 0 is set,
//     checked against video memory directly.
//   - PCI command starts at 0 (86Box: 7); the testbench enables the card.
//   - The expansion ROM BAR is disabled at reset (86Box maps the ROM at
//     C0000h from power-on), decodes only with PCI memory space enabled,
//     and decodes 64 KiB, the 32 KiB image twice.
//   - New MMIO sits at BAR0 + 16 MiB (CR59 bits 7-2). 86Box uses the linear
//     base from CR59 and CR5A, which differs when CR59 bits 1-0 or CR5A are
//     set; such configurations are compared against the model only.
//   - MM850C written with byte enables (86Box's byte path drops it).
// 86Box shortcuts in VGA that the vga and display tests work around:
//   - With chain 4, GR8 = FFh, no ALU function and GR1 = 0, 86Box takes a
//     fast path for word and dword accesses: writes ignore the write mode
//     and SR2, and reads leave the latches. The test splits such writes into
//     bytes and reloads the latches with a byte read.
//   - Chain 4 reads ignore read mode 1 (86Box returns the byte); the core
//     does the colour compare, and such reads are not compared.
//   - Odd/even is stored compactly by the core and sparsely by 86Box, so
//     those accesses compare reads, not raw video memory.
//   - With the linear window on, 86Box treats the whole VGA aperture as a
//     plain frame buffer; the VGA tests keep it off.
//   - CR31 bit 3 moves 86Box's window to 64 KiB at A0000h, but its address
//     decode still follows GR6, so with GR6 at B0000h or B8000h nothing
//     decodes (the core decodes A0000h-AFFFFh). Phase A avoids the pair.
//   - 3DAh bits 5-4 toggle on every read in 86Box; the core shows two
//     attribute outputs selected by AR12. 3DAh is read for its side effect.
//   - 86Box's DAC mask starts at 0 and its CRTC power-on values differ; the
//     tests program both first.
//   - The text cursor: 86Box swaps foreground and background on its lines
//     and blinks it with bit 4 of its frame counter; the core draws the
//     foreground (IBM VGA) every 16 frames. compare_frame draws the cursor
//     into the expected picture itself.
//   - Frames: 86Box renders the CRTC's own raster; the core scales it into
//     1280x720 HDMI, and compare_frame samples the reference the same way.
// 86Box behaviour the blit test stays clear of:
//   - All image transfers are dwords (19.3, ITA); 86Box takes byte and word
//     writes as 8 or 16 bits (mono ones from the wrong end), and does not
//     decode the alternate image port at D000h-EFFFh. The test writes
//     dwords below 8000h.
//   - BitBLTs whose source overlaps the destination in the wrong scan
//     direction, or whose rows are wider than the stride so a row runs
//     into its own source: 86Box reads back what it has just written,
//     pixel by pixel.
//   - Line X beyond 12 bits signed; polygon edges outside X 1-2046, where
//     86Box's span loop never ends; rows past the end of video memory.
//   - AE left set re-launches the old command on the next command's last
//     register in both, but a waiting image transfer then holds the core's
//     S3d FIFO, as on the chip, where 86Box moves on. The test ends
//     autoexecute with a NOP, as a driver must.
//   - An engine reset in the middle of a command: 86Box finished it, so the
//     reference takes the core's video memory afterwards.
#include <verilated.h>
#include "Vvirge.h"
#include "Vvirge___024root.h"
#include "virge_ref.h"
#include "virge_s3d_model.h"

#include <algorithm>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <functional>
#include <map>
#include <random>
#include <string>
#include <unordered_map>
#include <vector>

namespace {

enum Space { SPACE_MEMORY = 0, SPACE_IO = 1, SPACE_CONFIG = 2 };
constexpr uint32_t VRAM_BYTES = 4u << 20;
constexpr uint32_t NEW_MMIO = 0x0100'0000;
#ifndef S3D_FIFO
#define S3D_FIFO 4096
#endif
constexpr int S3D_ENTRIES = S3D_FIFO;                 // as built, see the Makefile

std::mt19937_64 rng;
uint64_t rnd(uint64_t n) { return n ? rng() % n : 0; }
bool chance(double p) { return std::uniform_real_distribution<double>(0, 1)(rng) < p; }
// The memory model draws from its own generator, so the test's accesses
// stay the same whatever the timing does.
std::mt19937_64 mem_rng;
uint64_t mem_rnd(uint64_t n) { return n ? mem_rng() % n : 0; }
bool mem_chance(double p) { return std::uniform_real_distribution<double>(0, 1)(mem_rng) < p; }

int failures;
#define CHECK(cond, ...)                                                    \
    do {                                                                    \
        if (!(cond)) {                                                      \
            std::fprintf(stderr, "FAIL %s:%d: ", __FILE__, __LINE__);       \
            std::fprintf(stderr, __VA_ARGS__);                              \
            std::fprintf(stderr, "\n");                                     \
            if (++failures >= 20) std::exit(1);                             \
        }                                                                   \
    } while (0)

// ------------------------------------------------------------- DDR3 model
// In-order controller: requests are accepted unless stalled and answered in
// order after a random latency. Writes take effect when acknowledged.
[[noreturn]] void dump_engine();

struct Ddr3 {
    std::vector<uint8_t> mem = std::vector<uint8_t>(VRAM_BYTES, 0);
    struct Req {
        bool we, system;
        uint32_t line;
        uint16_t sel;
        uint8_t data[16];
        uint64_t due;
    };
    std::deque<Req> queue;
    uint64_t last_due = 0, stall_until = 0;
    int lat_min = 20, lat_max = 60;
    double long_latency = 0.0, stall = 0.0, turn = 0.0;
    uint64_t reads = 0, writes = 0, write_bytes = 0, partial_writes = 0;

    void configure(const std::string &mode) {
        if (mode == "fast") { lat_min = 1; lat_max = 4; }
        else if (mode == "typical") { lat_min = 20; lat_max = 60; stall = 0.05; turn = 0.01; }
        else if (mode == "slow") { lat_min = 40; lat_max = 400; long_latency = 0.2; stall = 0.2; turn = 0.03; }
        else { std::fprintf(stderr, "unknown latency mode %s\n", mode.c_str()); std::exit(2); }
    }
};

// System memory, where the command DMA's ring is. Reads return what is there
// when the request is accepted.
constexpr uint32_t VRAM_PAGE = 0x3e;
struct SystemMemory {
    uint8_t *mem = (uint8_t *) std::calloc(1, 224u << 20);
    std::deque<std::pair<uint32_t, uint32_t>> buffered;     // the CPU's writes on their way
    double leak = 0.02;                                     // chance per clock that one arrives
    bool syncing = false, fault = false;
    size_t sync_left = 0;                                   // writes the core waits for
    uint64_t sync_due = 0, reads = 0, syncs = 0;
    // The bytes that the core may read: length from first on, inside the ring.
    uint32_t ring = 0, size = 4096, first = 0, length = 0;
    bool any = false;                                       // not checked: a ring is being replaced

    void write(uint32_t addr, uint32_t v) { buffered.push_back({addr, v}); }
    void arrive() {
        std::memcpy(mem + buffered.front().first, &buffered.front().second, 4);
        buffered.pop_front();
        if (sync_left) sync_left--;
    }
};

// -------------------------------------------------------------- testbench
// The video modes of the HDMI output that the pictures are compared in.
struct VideoMode {
    const char *name;
    double mhz;
    int horizontal[4], vertical[4];     // active, front porch, sync, total
    int vic;
};
const VideoMode VIDEO_MODES[] = {
    {"1280x720", 74.25, {1280, 110, 40, 1650}, {720, 5, 5, 750}, 4},
    {"1920x1080", 148.5, {1920, 88, 44, 2200}, {1080, 4, 5, 1125}, 16},
    {"1920x1200", 154.0, {1920, 48, 32, 2080}, {1200, 3, 6, 1235}, 0},
    {"640x480", 25.2, {640, 16, 96, 800}, {480, 10, 2, 525}, 1},
    // Real lines, but only some of them, to be fast. The VIC makes the screen 16:9.
    // Steps of more than 7 rows would be too many for the display.
    {"480p-short", 25.2, {640, 16, 96, 800}, {180, 10, 2, 210}, 3},
    {"720p-short", 74.25, {1280, 110, 40, 1650}, {180, 5, 5, 210}, 3},
    {"1080p-short", 148.5, {1920, 88, 44, 2200}, {216, 4, 5, 260}, 3},
    {"1200p-short", 154.0, {1920, 48, 32, 2080}, {240, 3, 6, 275}, 3},
};
const VideoMode *video = &VIDEO_MODES[0];
int HDMI_LINE, HDMI_LINES, VIEW_W, VIEW_H;

#define FRAME_COUNTER virge__DOT__scanout__DOT__core__DOT__pixels__DOT__frame
bool slow_memory;

struct Tb {
    Vvirge *top;
    Ddr3 ddr;
    SystemMemory sys;
    uint64_t cycle = 0;
    // The pixel clock runs against the 100 MHz core clock only while a test
    // asks for pictures.
    bool pixels = false;
    double pixel_phase = 0;
    int px = 0, py = 0;
    uint64_t frames = 0;
    std::vector<uint32_t> picture;
    // The display's own port to memory, with the same latencies.
    struct DisplayRead { uint32_t line; uint64_t due; };
    std::deque<DisplayRead> display_queue;
    uint64_t display_due = 0;
    std::vector<uint8_t> rom;
    uint32_t rom_word = 0;
    bool ack_now = false;
    uint64_t launches = 0;
    bool host_accepted = false, host_rvalid = false, host_hit = false;
    uint32_t host_rdata = 0;
    // Called every clock before the edge, and for every memory request.
    std::function<void()> probe;

    explicit Tb(const std::string &latency) {
        top = new Vvirge;
        ddr.configure(latency);
        unsigned __int128 mode = 0;
        auto add = [&](int value, int bits) { mode = mode << bits | (unsigned) value; };
        for (int field : video->horizontal) add(field, 13);
        for (int field : video->vertical) add(field, 12);
        add(3, 2);                      // sync polarities
        add(video->vic, 7);
        add(0, 3);
        for (int w = 0; w < 4; w++) top->video_mode[w] = (uint32_t) (mode >> 32 * w);
        VIEW_W = video->horizontal[0]; HDMI_LINE = video->horizontal[3];
        VIEW_H = video->vertical[0]; HDMI_LINES = video->vertical[3];
        picture.assign(VIEW_W * VIEW_H, 0);
        top->display_restart = top->pixel_reset = 1;
        top->reset = 1;
        for (int i = 0; i < 8; i++) tick();
        top->reset = 0;
        tick();
    }

    void drive_memory() {
        if (cycle >= ddr.stall_until && mem_chance(ddr.turn))
            ddr.stall_until = cycle + 16 + mem_rnd(32);    // another master's turn
        top->mem_stall = cycle < ddr.stall_until || mem_chance(ddr.stall);
        ack_now = !ddr.queue.empty() && ddr.queue.front().due <= cycle;
        top->mem_ack = ack_now;
        if (ack_now) {
            Ddr3::Req &r = ddr.queue.front();
            uint8_t *line = r.system ? r.data : &ddr.mem[r.line * 16];
            if (r.we) {
                for (int b = 0; b < 16; b++)
                    if (r.sel >> b & 1) line[b] = r.data[b];
            }
            for (int w = 0; w < 4; w++)
                top->mem_rdata[w] = r.we ? 0xdeadbeef : line[w*4] | line[w*4+1] << 8 |
                                                        line[w*4+2] << 16 | (uint32_t) line[w*4+3] << 24;
        }
        // A sync: all that the CPU wrote before it arrives, then the answer.
        if (!sys.buffered.empty() && mem_chance(sys.leak)) sys.arrive();
        top->ring_synced = top->ring_fault = 0;
        if (sys.syncing && cycle >= sys.sync_due) {
            while (sys.sync_left) sys.arrive();
            top->ring_synced = 1;
            top->ring_fault = sys.fault;
        }
        top->display_ready = !mem_chance(0.2);
        top->display_reply = !display_queue.empty() && display_queue.front().due <= cycle;
        if (top->display_reply) std::memcpy(&top->display_data[0], &ddr.mem[display_queue.front().line * 16], 16);
    }

    void observe_memory() {
        if (ack_now) {
            CHECK(top->mem_cyc, "acknowledge outside a cycle");
            ddr.queue.pop_front();
        }
        if (top->ring_synced) sys.syncing = false;
        else if (top->ring_sync && !sys.syncing) {
            sys.syncing = true;
            sys.syncs++;
            sys.sync_left = sys.buffered.size();
            sys.sync_due = cycle + 1 + mem_rnd(mem_chance(0.2) ? 400 : 20);
        }
        CHECK(!sys.syncing || top->ring_sync, "sync request dropped before its answer");
        CHECK(ddr.queue.empty() || top->mem_cyc, "cycle dropped with %zu requests outstanding", ddr.queue.size());
        if (top->mem_stb && !top->mem_stall) {
            CHECK(top->mem_cyc, "strobe outside a cycle");
            Ddr3::Req r{};
            r.we = top->mem_we;
            r.system = top->mem_page != VRAM_PAGE;
            r.line = top->mem_addr;
            r.sel = top->mem_sel;
            for (int w = 0; w < 4; w++)
                for (int b = 0; b < 4; b++) r.data[w*4+b] = top->mem_wdata[w] >> (b * 8);
            int lat = ddr.lat_min + (int) mem_rnd(ddr.lat_max - ddr.lat_min + 1);
            if (mem_chance(ddr.long_latency)) lat = 200 + (int) mem_rnd(201);
            r.due = std::max(cycle + lat, ddr.last_due + 1);
            ddr.last_due = r.due;
            if (r.system) {
                uint32_t a = (uint32_t) top->mem_page << 22 | r.line << 4;
                CHECK(!r.we, "write to system memory at %x", a);
                CHECK(sys.any || (a >= sys.ring && a < sys.ring + sys.size), "read at %x outside the ring at %x", a, sys.ring);
                uint32_t from = (a - sys.ring - (sys.first & ~15u)) & (sys.size - 1);
                CHECK(sys.any || from < (sys.first & 15) + sys.length, "read at %x, ring from %x for %x bytes", a, sys.first, sys.length);
                if (a < 224u << 20) std::memcpy(r.data, sys.mem + a, 16);
                sys.reads++;
            } else if (r.we) {
                static const char *watch = std::getenv("VIRGE_WATCH");
                if (watch && r.line == std::strtoul(watch, nullptr, 0))
                    std::fprintf(stderr, "write line %x sel %04x at %llu\n", r.line, r.sel, (unsigned long long) cycle);
                CHECK(r.sel != 0, "write with no byte enabled at line %x", r.line);
                ddr.writes++;
                ddr.write_bytes += __builtin_popcount(r.sel);
                if (r.sel != 0xffff) ddr.partial_writes++;
            } else {
                CHECK(r.sel == 0xffff, "read with partial select");
                ddr.reads++;
            }
            ddr.queue.push_back(r);
        }
        if (top->display_reply) display_queue.pop_front();
        if (top->display_request && top->display_ready) {
            CHECK(top->display_count >= 1 && top->display_count <= 16 &&
                  (top->display_line & 127) + top->display_count <= 128, "display run %05x+%d", top->display_line, top->display_count);
            int lat = ddr.lat_min + (int) mem_rnd(ddr.lat_max - ddr.lat_min + 1);
            for (int i = 0; i < top->display_count; i++) {
                display_due = std::max(cycle + lat, display_due + 1 + mem_chance(ddr.stall));
                display_queue.push_back({top->display_line + i, display_due});
            }
        }
    }

    // One pixel clock: the raster position goes in, the colour of the one
    // before comes out.
    void pixel_tick() {
        top->cx = px;
        top->cy = py;
        top->pixel_clk = 0;
        top->eval();
        if (px > 0 && px <= VIEW_W && py < VIEW_H) picture[py * VIEW_W + px - 1] = top->rgb;
        top->pixel_clk = 1;
        top->eval();
        if (++px == HDMI_LINE) {
            px = 0;
            if (++py == HDMI_LINES) { py = 0; frames++; }
        }
    }

    void tick() {
        drive_memory();
        top->clk = 0;
        top->eval();
        if (probe) probe();
        observe_memory();
        if (top->host_valid && top->host_ready) host_accepted = true;
        if (top->host_valid) host_hit = top->host_hit;
        if (top->host_rvalid) { host_rvalid = true; host_rdata = top->host_rdata; }
        bool rom_read = top->rom_read;
        uint32_t rom_addr = top->rom_addr;
        if (pixels) {
            for (pixel_phase += video->mhz / 100; pixel_phase >= 1.0; pixel_phase -= 1.0) pixel_tick();
            top->pixel_clk = 0;
            top->eval();
        }
        top->clk = 1;
        top->eval();
        if (top->rootp->virge__DOT__launch) launches++;
        if (rom_read) {
            uint32_t a = rom_addr * 4;
            rom_word = 0xffffffff;
            if (a + 3 < rom.size())
                rom_word = rom[a] | rom[a+1] << 8 | rom[a+2] << 16 | (uint32_t) rom[a+3] << 24;
        }
        top->rom_data = rom_word;
        cycle++;
    }

    void run(int n) { for (int i = 0; i < n; i++) tick(); }

    // Start the pixel clock with a few clocks of reset.
    void start_pixels() {
        if (pixels) return;
        pixels = true;
        run(16);
        top->display_restart = top->pixel_reset = 0;
    }

    // Run to the start of the next HDMI frame.
    void next_frame() {
        uint64_t f = frames;
        while (frames == f) tick();
    }

    // One host access. Returns the read data and whether the core claimed it.
    uint32_t access(Space space, uint32_t addr, uint8_t sel, bool we, uint32_t data, bool *hit = nullptr) {
        top->host_valid = 1;
        top->host_space = space;
        top->host_we = we;
        top->host_addr = addr >> 2;
        top->host_sel = sel;
        top->host_wdata = data;
        host_accepted = false;
        uint64_t start = cycle;
        while (!host_accepted) {
            tick();
            if (cycle - start > 4000000) {
                std::fprintf(stderr, "host access %x not accepted\n", addr);
                dump_engine();
            }
        }
        top->host_valid = 0;
        if (hit) *hit = host_hit;
        if (we) return 0;
        while (!host_rvalid) {
            tick();
            if (cycle - start > 4000000) { std::fprintf(stderr, "host read %x not answered\n", addr); std::exit(1); }
        }
        host_rvalid = false;
        return host_rdata;
    }
};

Tb *tb;

// ------------------------------------------------------- paired accesses
// Every access goes to the core and to the reference.
uint8_t lane_mask(uint32_t addr, int size) { return ((1u << size) - 1) << (addr & 3); }

void outb(uint16_t port, uint8_t v) {
    tb->access(SPACE_IO, port & ~3u, lane_mask(port, 1), true, (uint32_t) v << (port & 3) * 8);
    ref_io_write(port, v);
}

void outw(uint16_t port, uint16_t v) {
    tb->access(SPACE_IO, port & ~3u, lane_mask(port, 2), true, (uint32_t) v << (port & 3) * 8);
    ref_io_write(port, v & 0xff);
    ref_io_write(port + 1, v >> 8);
}

// Read one I/O byte from both; returns the core's.
uint8_t inb_pair(uint16_t port, uint8_t *ref) {
    uint32_t d = tb->access(SPACE_IO, port & ~3u, lane_mask(port, 1), false, 0);
    *ref = ref_io_read(port);
    return d >> (port & 3) * 8;
}

void cfg_write(int addr, uint8_t v) {
    tb->access(SPACE_CONFIG, addr & ~3, lane_mask(addr, 1), true, (uint32_t) v << (addr & 3) * 8);
    ref_cfg_write(addr, v);
}

uint8_t cfg_read_core(int addr) {
    return tb->access(SPACE_CONFIG, addr & ~3, lane_mask(addr, 1), false, 0) >> (addr & 3) * 8;
}

void mem_write(uint32_t addr, int size, uint32_t v, bool reference = true) {
    tb->access(SPACE_MEMORY, addr & ~3u, lane_mask(addr, size), true, v << (addr & 3) * 8);
    if (reference) ref_mem_write(addr, size, v);
}

uint32_t mem_read_core(uint32_t addr, int size, bool *hit = nullptr) {
    uint32_t d = tb->access(SPACE_MEMORY, addr & ~3u, lane_mask(addr, size), false, 0, hit) >> (addr & 3) * 8;
    return size == 4 ? d : d & ((1u << size * 8) - 1);
}

// --------------------------------------------------------- shared state
// What the testbench has set up, so it knows where things are.
struct State {
    uint8_t misc = 0;
    uint8_t sr_index = 0, cr_index = 0;
    uint8_t cr[256] = {};
    bool pci_mem = false, pci_io = false;
    uint8_t adv = 0;                 // MM850C bits the core keeps
    bool rom_enable = false;
    uint16_t rom_base = 0x000c;
    State() {
        cr[0x36] = 0x12;
        cr[0x37] = 0xe1;
        cr[0x53] = 0x08;
        cr[0x59] = 0x70;
        cr[0x6c] = 0x01;
    }
} st;

uint16_t crtc_port(int low) { return (st.misc & 1 ? 0x3d0 : 0x3b0) | low; }

// Write a CRTC register. The copy in st is right only while the locks are
// open, which is how the tests that rely on it run.
void set_cr(uint8_t index, uint8_t v) {
    outb(crtc_port(4), index);
    outb(crtc_port(5), v);
    st.cr_index = index;
    st.cr[index] = index == 0x36 ? (v & 0xfc) | (st.cr[0x36] & 3) : v;
}

uint8_t get_cr(uint8_t index) {
    outb(crtc_port(4), index);
    st.cr_index = index;
    uint8_t r;
    uint8_t c = inb_pair(crtc_port(5), &r);
    CHECK(c == r, "CR%02X core %02x reference %02x", index, c, r);
    return c;
}

void set_misc(uint8_t v) {
    outb(0x3c2, v);
    st.misc = v;
}

void enable_card() {
    cfg_write(4, 0x03);     // I/O and memory decode
    st.pci_mem = true;
    st.pci_io = true;
    // PCI 2.1 6.2.5.2: the expansion ROM BAR is disabled at reset. 86Box
    // maps the ROM at C0000h from power-on; turn that off.
    cfg_write(0x30, 0x00);
    st.rom_enable = false;
    set_misc(0x01);         // colour: CRTC at 3D4h
    set_cr(0x38, 0x48);
    set_cr(0x39, 0xa5);
    // The graphics controller as enhanced modes set it: chain 4 with
    // extended memory, all planes, write mode 0, bit mask FFh. CPU bytes
    // then reach video memory unchanged.
    outb(0x3c4, 0x02);
    outb(0x3c5, 0x0f);
    outb(0x3c4, 0x04);
    outb(0x3c5, 0x0e);
    outb(0x3ce, 0x05);
    outb(0x3cf, 0x40);
    outb(0x3ce, 0x06);
    outb(0x3cf, 0x05);
    outb(0x3ce, 0x08);
    outb(0x3cf, 0xff);
}

// MMIO window base for register accesses: new MMIO at BAR0 + 16 MiB.
uint32_t new_mmio_base() { return ((uint32_t) (st.cr[0x59] & 0xfc) << 24) + NEW_MMIO; }

// ===================================================================== tests

uint32_t merge(uint32_t old, uint32_t v, uint8_t sel) {
    for (int b = 0; b < 4; b++)
        if (sel >> b & 1) old = (old & ~(0xffu << b * 8)) | (v & 0xffu << b * 8);
    return old;
}

// Streams processor registers (databook 20): documented bits only,
// FFFFFFFFh where there is no register, MM81EC from 3000h.
struct StreamsModel {
    uint32_t r[32];
    static uint32_t mask(int i) {
        static const uint32_t m[32] = {
            0x77000000, 0x17ffffff, 0, 0, 0x77000fff, 0x00ffffff, 0x07ff07ff, 0,
            0x07001c1c, 0, 0, 0, 0, 0, 0, 0,
            0x003fffff, 0x003fffff, 0x00000fff, 0x00000077, 0x003fffff, 0x003fffff, 0x00000fff, 0xdff81ff8,
            0x000007ff, 0x000007ff, 0x00000fff, 0x003db000, 0x07ff07ff, 0x07ff07ff, 0x07ff07ff, 0x07ff07ff};
        return m[i];
    }
    static bool defined(int i) { return !(i == 2 || i == 3 || i == 7 || (i >= 9 && i <= 15)); }
    StreamsModel() {
        std::memset(r, 0, sizeof r);
        r[0x1b] = 0x3000;
    }
    void write(uint32_t off, uint8_t sel, uint32_t v) {
        int i = (off & 0x7f) / 4;
        r[i] = merge(r[i], v, sel) & mask(i);
    }
    uint32_t read(uint32_t off) const {
        int i = (off & 0x7f) / 4;
        return defined(i) ? r[i] : 0xffffffff;
    }
} streams;


// Random traffic on the extended VGA registers and PCI configuration space.
void test_regs(int steps) {
    enable_card();
    st.cr[0x59] = 0x70;
    static const uint8_t keys38[] = {0x48, 0x48, 0x4b, 0xc8, 0x00, 0x08, 0x44};
    static const uint8_t keys39[] = {0xa0, 0xa5, 0xa5, 0xbf, 0x00, 0x25, 0x85, 0x9f, 0xe5};
    static const uint8_t keys08[] = {0x06, 0x06, 0x16, 0xf6, 0x00, 0x07, 0x0e, 0x86};
    // The VGA alias in the new MMIO window (CR53 bit 3 stays set here).
    auto alias = [](uint16_t port) { return new_mmio_base() + 0x8000 + port; };
    auto alias_owned = [](uint16_t port) {
        return port == 0x3c4 || port == crtc_port(4) || (port == 0x3c5 && st.sr_index >= 8) ||
               (port == crtc_port(5) && st.cr_index >= 0x19);
    };
    for (int i = 0; i < steps; i++) {
        if (st.pci_mem && chance(0.1)) {
            // Extended registers through the VGA alias, bytes and words.
            int kind = (int) rnd(6);
            uint16_t ip = rnd(2) ? 0x3c4 : crtc_port(4);
            bool seq = ip == 0x3c4;
            uint8_t index = seq ? (chance(0.8) ? 0x08 + rnd(0x18) : 5 + rnd(251))
                                : (chance(0.8) ? 0x19 + rnd(0x90) : rnd(256));
            if (!seq && (index == 0x53 || index == 0x58 || index == 0x59 || index == 0x5a)) continue;
            if (kind < 2) {
                mem_write(alias(ip), 2, (uint16_t) (index | rnd(256) << 8));
            } else if (kind < 3) {
                mem_write(alias(ip), 1, index);
                mem_write(alias(ip + 1), 1, rnd(256));
            } else {
                mem_write(alias(ip), 1, index);
            }
            if (seq) st.sr_index = index; else st.cr_index = index;
            if (kind >= 3) {
                for (uint16_t port : {ip, (uint16_t) (ip + 1)}) {
                    uint32_t r, c = mem_read_core(alias(port), 1);
                    ref_mem_read(alias(port), 1, &r);
                    if (alias_owned(port))
                        CHECK(c == r, "alias %03x (index %02x) core %02x reference %02x", port, index, c, r);
                }
            }
            continue;
        }
        if (st.pci_mem && chance(0.03)) {
            // Streams processor registers (databook 20), against the databook
            // model: 86Box keeps whole dwords for some and reads others as
            // FFFFFFFFh.
            uint32_t off = 0x8180 + 4 * (uint32_t) rnd(32);
            if (chance(0.6)) {
                static const uint8_t sels[] = {0xf, 0xf, 0xf, 0x1, 0x2, 0x4, 0x8, 0x3, 0xc};
                uint8_t sel = sels[rnd(9)];
                uint32_t v = rng();
                tb->access(SPACE_MEMORY, new_mmio_base() + off, sel, true, v);
                streams.write(off, sel, v);
            }
            uint32_t c = mem_read_core(new_mmio_base() + off, 4);
            CHECK(c == streams.read(off), "streams %04x core %08x expected %08x", off, c, streams.read(off));
            continue;
        }
        if (chance(0.005)) {
            // With I/O decode off nothing is claimed and writes are lost.
            uint8_t cmd = (uint8_t) (rnd(2) << 5);
            cfg_write(4, cmd | (st.pci_mem ? 2 : 0));
            st.pci_io = false;
            bool hit;
            uint32_t d = tb->access(SPACE_IO, 0x3c4, 0x3, false, 0, &hit);
            CHECK(!hit && d == 0xffffffff, "3C4h claimed with I/O decode off");
            outb(0x3c4, rnd(256));
            cfg_write(4, cmd | 1 | (st.pci_mem ? 2 : 0));
            st.pci_io = true;
            uint8_t r, c = inb_pair(0x3c4, &r);
            CHECK(c == r && c == st.sr_index, "3C4h after I/O decode off: core %02x reference %02x expected %02x", c,
                  r, st.sr_index);
            continue;
        }
        if (chance(0.02)) {
            // 3B0h-3BFh belong to the card only in mono mode (misc bit 0 clear).
            uint16_t port = 0x3b0 + rnd(16);
            bool hit;
            uint32_t d = tb->access(SPACE_IO, port & ~3u, lane_mask(port, 1), false, 0, &hit);
            if (!st.pci_io)
                CHECK(!hit && d == 0xffffffff, "port %03x claimed with I/O decode off", port);
            else if (st.misc & 1)
                CHECK(!hit && d == 0xffffffff, "port %03x claimed in colour mode", port);
            else {
                // Phase 1 answers only the CRTC index there.
                uint8_t r, c = inb_pair(0x3b4, &r);
                CHECK(c == r && c == st.cr_index, "mono CRTC index core %02x reference %02x expected %02x", c, r, st.cr_index);
            }
            continue;
        }
        int op = (int) rnd(100);
        if (op < 6) {
            set_cr(0x38, keys38[rnd(7)]);
        } else if (op < 12) {
            set_cr(0x39, keys39[rnd(9)]);
        } else if (op < 16) {
            outb(0x3c4, 0x08);
            outb(0x3c5, keys08[rnd(8)]);
            st.sr_index = 8;
        } else if (op < 36) {
            // Any CRTC index. The mapping registers are left to the mapping
            // test; the VGA core answers below CR19.
            uint8_t index = chance(0.8) ? 0x19 + rnd(0x90) : rnd(256);
            if (index == 0x53 || index == 0x58 || index == 0x59 || index == 0x5a) continue;
            if (chance(0.3)) {
                outw(crtc_port(4), index | (uint16_t) rnd(256) << 8);
                st.cr_index = index;
            } else
                set_cr(index, rnd(256));
        } else if (op < 50) {
            uint8_t index = chance(0.8) ? 0x19 + rnd(0x90) : rnd(256);
            outb(crtc_port(4), index);
            st.cr_index = index;
            if (index >= 0x19) {
                uint8_t r, c = inb_pair(crtc_port(5), &r);
                CHECK(c == r, "CR%02X core %02x reference %02x", index, c, r);
            }
        } else if (op < 62) {
            uint8_t index = chance(0.8) ? 0x08 + rnd(0x18) : rnd(256);
            if (index < 5) continue;
            if (chance(0.5)) {
                outb(0x3c4, index);
                outb(0x3c5, rnd(256));
            } else
                outw(0x3c4, index | (uint16_t) rnd(256) << 8);
            st.sr_index = index;
        } else if (op < 72) {
            uint8_t index = chance(0.8) ? 0x05 + rnd(0x1b) : 5 + rnd(251);
            outb(0x3c4, index);
            st.sr_index = index;
            uint8_t r, c = inb_pair(0x3c5, &r);
            CHECK(c == r, "SR%02X core %02x reference %02x", index, c, r);
        } else if (op < 76) {
            uint8_t r, c = inb_pair(0x3c4, &r);
            CHECK(c == r, "3C4 core %02x reference %02x", c, r);
            c = inb_pair(crtc_port(4), &r);
            CHECK(c == r, "CRTC index core %02x reference %02x", c, r);
        } else if (op < 80) {
            set_misc(chance(0.7) ? 0x01 : rnd(2) ? 0x00 : 0x67);
        } else if (op < 90) {
            int addr = (int) rnd(chance(0.7) ? 0x40 : 0x100);
            uint8_t c = cfg_read_core(addr), r = ref_cfg_read(addr);
            CHECK(c == r, "config %02x core %02x reference %02x", addr, c, r);
        } else {
            // Writable configuration bytes; the command keeps I/O and memory
            // decode on most of the time.
            static const int writable[] = {0x04, 0x05, 0x07, 0x0d, 0x30, 0x31, 0x32, 0x33, 0x3c, 0x3d, 0x3f, 0x06};
            int addr = writable[rnd(12)];
            uint8_t v = rnd(256);
            // I/O decode stays on (the port copies here assume it); memory
            // decode goes off now and then.
            if (addr == 0x04) {
                v = chance(0.9) ? (v | 3) : (v | 1);
                st.pci_mem = v & 2;
            }
            cfg_write(addr, v);
        }
    }
    // Every register once more, with all locks open.
    set_cr(0x38, 0x48);
    set_cr(0x39, 0xa0);
    for (int index = 0x19; index < 0x100; index++) get_cr(index);
    for (int index = 5; index < 0x100; index++) {
        outb(0x3c4, index);
        uint8_t r, c = inb_pair(0x3c5, &r);
        CHECK(c == r, "SR%02X core %02x reference %02x", index, c, r);
    }
    for (int addr = 0; addr < 0x100; addr++) {
        uint8_t c = cfg_read_core(addr), r = ref_cfg_read(addr);
        CHECK(c == r, "config %02x core %02x reference %02x", addr, c, r);
    }
}


// ------------------------------------------------------- databook models
// Expected address decode (databook 15.1, 15.2; PCI expansion ROM).
enum Kind { K_NONE, K_LINEAR, K_MMIO, K_ROM };
struct Expect {
    Kind kind;
    uint32_t offset;       // video memory offset, MMIO offset or ROM offset
};

uint32_t linear_size() {
    static const uint32_t sizes[4] = {0x10000, 0x100000, 0x200000, 0x400000};
    return sizes[st.cr[0x58] & 3];
}

Expect expect_decode(uint32_t a) {
    if (!st.pci_mem) return {K_NONE, 0};
    if ((st.cr[0x53] & 0x08) && (a >> 26) == (uint32_t) (st.cr[0x59] >> 2) && ((a >> 16) & 0x3ff) == 0x100)
        return {K_MMIO, a & 0xffff};
    if ((st.cr[0x58] & 0x10) || (st.adv & 0x10)) {
        uint32_t size = linear_size();
        uint32_t base = (((uint32_t) st.cr[0x59] << 24) | ((uint32_t) st.cr[0x5a] << 16)) & ~(size - 1);
        if ((a & ~(size - 1)) == base) {
            if (size == 0x10000)
                return {K_LINEAR, (st.cr[0x31] & 1 ? (st.cr[0x6a] & 0x3fu) << 16 : 0) | (a & 0xffff)};
            return {K_LINEAR, a & 0x3fffff};
        }
    }
    if (st.cr[0x53] & 0x10) {
        bool in = st.cr[0x53] & 0x20 ? a >= 0xb8000 && a < 0xc0000 : a >= 0xa0000 && a < 0xb0000;
        if (in) return {K_MMIO, a & 0xffff};
    }
    if (st.rom_enable && (a >> 16) == st.rom_base) return {K_ROM, a & 0xffff};
    return {K_NONE, 0};
}

enum MmioClass { M_IMAGE, M_PCI, M_STREAMS, M_MPC, M_VGA, M_STATUS, M_S3D, M_LPB, M_HOLE };
MmioClass classify(uint32_t off) {
    if (off < 0x8000 || (off >= 0xd000 && off < 0xf000)) return M_IMAGE;
    if (off < 0x8100) return M_PCI;
    if (off >= 0x8180 && off < 0x8200) return M_STREAMS;
    if (off >= 0x8200 && off < 0x8300) return M_MPC;
    if (off >= 0x83b0 && off < 0x83e0) return M_VGA;
    if ((off & 0xff00) == 0x8500) return M_STATUS;
    if (off >= 0xa000 && off < 0xc000) return M_S3D;
    if (off >= 0xff00 && off < 0xff60) return M_LPB;
    return M_HOLE;
}

// The address of an MMIO offset in the window the configuration enables,
// or 0 if there is none.
uint32_t mmio_addr(uint32_t off) {
    if (!st.pci_mem) return 0;
    if (st.cr[0x53] & 0x08) return new_mmio_base() + off;
    if (st.cr[0x53] & 0x10) {
        if (!(st.cr[0x53] & 0x20)) return 0xa0000 + off;
        if (off >= 0x8000) return 0xb0000 + off;
    }
    return 0;
}

// Memory port controller registers (databook 21).
struct MpcModel {
    uint32_t r[10];
    void reset() {
        std::memset(r, 0, sizeof r);
        r[0] = 0x00010400;
        r[2] = 0x00000808;
        r[3] = 0x08080810;
    }
    MpcModel() { reset(); }
    static uint32_t mask(int i) {
        static const uint32_t m[10] = {0x0001f7df, 0x00000787, 0x0001ffff, 0xffffffff, 0, 0, 0, 0,
                                       0x007ffff8, 0x0ff80ffb};
        return m[i];
    }
} mpc;


// S3d registers (databook 19): one physical register per mnemonic.
struct S3dModel {
    std::map<int, uint32_t> regs;
    uint64_t launches = 0;

    // Physical register id, its documented bits, and whether it is the last
    // register of a command's set. Built from Table 19-1 and 19.2-19.4.
    static bool lookup(uint32_t off, int *id, uint32_t *mask, bool *last) {
        int block = (off >> 10) & 7;          // A0 A4 A8 AC B0 B4
        uint32_t x = off & 0x3fc;
        *last = false;
        if (block == 0) {
            if (x < 0x100 || x > 0x1bc) return false;
            *id = 0x1000 + (x - 0x100) / 4;
            *mask = 0xffffffff;
            return true;
        }
        if (block > 5) return false;
        bool twod = block <= 3;
        const uint32_t BASE = 0x003ffff8, XY = 0x07ff07ff, STRIDE = 0x0ff80ff8, COLOR = 0x00ffffff;
        switch (x) {
            case 0x0d4: *id = twod ? 1 : 2; *mask = BASE; return true;          // SRC_BASE / Z_BASE
            case 0x0d8: *id = 3; *mask = BASE; return true;                      // DEST_BASE
            case 0x0dc: *id = 4; *mask = XY; return true;                        // CLIP_L_R
            case 0x0e0: *id = 5; *mask = XY; return true;                        // CLIP_T_B
            case 0x0e4: *id = 6; *mask = STRIDE; return true;                    // DEST_SRC_STR
            case 0x0e8:
                if (block == 1 || block == 3) { *id = 7; *mask = 0xffffffff; return true; }   // MONO_PAT_0
                if (!twod) { *id = 8; *mask = 0xff8; return true; }                           // Z_STRIDE
                return false;
            case 0x0ec:
                if (block == 1 || block == 3) { *id = 9; *mask = 0xffffffff; return true; }   // MONO_PAT_1
                if (block == 5) { *id = 10; *mask = BASE; return true; }                       // TEX_BASE
                return false;
            case 0x0f0:
                if (block == 1 || block == 3) { *id = 11; *mask = COLOR; return true; }       // PAT_BG_CLR
                if (block == 5) { *id = 12; *mask = COLOR; return true; }                      // TEX_BDR_CLR
                return false;
            case 0x0f4: *id = twod ? 13 : 14; *mask = COLOR; return true;        // PAT_FG_CLR / FOG_CLR
            case 0x0f8:
                if (block == 1) { *id = 15; *mask = COLOR; return true; }        // SRC_BG_CLR
                if (block == 5) { *id = 16; *mask = COLOR; return true; }        // COLOR0
                return false;
            case 0x0fc:
                if (block == 1) { *id = 17; *mask = COLOR; return true; }        // SRC_FG_CLR
                if (block == 5) { *id = 18; *mask = COLOR; return true; }        // COLOR1
                return false;
            case 0x100: *id = 19; *mask = 0xffffffff; return true;               // CMD_SET
        }
        switch (block) {
            case 1:
                if (x == 0x104 || x == 0x108 || x == 0x10c) {
                    *id = 0x100 + x; *mask = XY; *last = x == 0x10c; return true;
                }
                return false;
            case 2:
                if (x < 0x16c || x > 0x17c) return false;
                *id = 0x200 + x;
                *mask = x == 0x16c ? 0x07ff07ff : x == 0x178 ? 0x7ff : x == 0x17c ? 0x800007ff : 0xffffffff;
                *last = x == 0x17c;
                return true;
            case 3:
                if (x < 0x168 || x > 0x17c) return false;
                *id = 0x300 + x;
                *mask = x == 0x178 ? 0x7ff : x == 0x17c ? 0x300007ff : 0xffffffff;
                *last = x == 0x17c;
                return true;
            case 4:
                if (x < 0x144 || x > 0x17c || x == 0x154 || x == 0x160 || x == 0x164 || x == 0x168) return false;
                *id = 0x400 + x;
                *mask = x == 0x16c ? 0x07ff07ff : x == 0x178 ? 0x7ff : x == 0x17c ? 0x800007ff : 0xffffffff;
                *last = x == 0x17c;
                return true;
            default:
                if (x < 0x104 || x > 0x17c) return false;
                *id = 0x500 + x;
                *mask = x == 0x104 || x == 0x108 ? 0xfffff : x == 0x178 ? 0x7ff : x == 0x17c ? 0x87ff07ff
                                                                                          : 0xffffffff;
                *last = x == 0x17c;
                return true;
        }
    }

    void write(uint32_t off, uint8_t sel, uint32_t v) {
        int id;
        uint32_t mask;
        bool last;
        if (!lookup(off, &id, &mask, &last)) return;
        uint32_t cmd = regs[19];
        regs[id] = merge(regs[id], v, sel) & mask;
        if (id == 19 ? !(regs[19] & 1) : last && (cmd & 1)) {
            launches++;
            // 3D commands: the databook model draws into the reference's
            // video memory (86Box's own renderer is switched off).
            if (regs[19] >> 31) draw3d();
        }
    }

    void draw3d() {
        s3d_model_regs r = {};
        r.z_base = regs[2];
        r.dest_base = regs[3];
        r.clip_lr = regs[4];
        r.clip_tb = regs[5];
        r.stride = regs[6];
        r.z_stride = regs[8];
        r.tex_base = regs[10];
        r.tex_bdr = regs[12];
        r.fog = regs[14];
        r.color0 = regs[16];
        r.color1 = regs[18];
        r.cmd = regs[19];
        for (int i = 1; i < 16; i++) r.l3d[i] = regs[0x400 + 0x140 + 4 * i];
        for (int i = 1; i < 32; i++) r.tri[i] = regs[0x500 + 0x100 + 4 * i];
        if (std::getenv("VIRGE_TEXDBG")) {
            s3d_model_trace = (uint32_t) std::strtoul(std::getenv("VIRGE_TEXDBG"), nullptr, 16);
            std::fprintf(stderr, "regs: z %08x dest %08x clip %08x %08x stride %08x zs %08x tex %08x bdr %08x fog %08x "
                         "c0 %08x c1 %08x cmd %08x\n  tri", r.z_base, r.dest_base, r.clip_lr, r.clip_tb, r.stride,
                         r.z_stride, r.tex_base, r.tex_bdr, r.fog, r.color0, r.color1, r.cmd);
            for (int i = 1; i < 32; i++) std::fprintf(stderr, " %08x", r.tri[i]);
            std::fprintf(stderr, "\n");
        }
        uint8_t *v = ref_vram();
        static std::vector<uint8_t> before;
        before.assign(v, v + VRAM_BYTES);
        s3d_model_draw(v, &r);
        uint64_t n = 0;
        for (uint32_t a = 0; a < VRAM_BYTES; a++) n += v[a] != before[a];
        if (const char *e = std::getenv("VIRGE_TEXPROBE")) {
            uint32_t pa = (uint32_t) std::strtoul(e, nullptr, 16);
            if (std::memcmp(v + pa, before.data() + pa, 4))
                std::fprintf(stderr, "probe: 3D command %08x at %llu wrote %06x: %08x -> %08x\n", r.cmd,
                             (unsigned long long) tb->cycle, pa, *(uint32_t *) (before.data() + pa), *(uint32_t *) (v + pa));
        }
        changed3d += n;
        if (n) drew3d++;
    }
    uint64_t changed3d = 0, drew3d = 0;

    uint32_t read(uint32_t off) {
        int id;
        uint32_t mask;
        bool last;
        return lookup(off, &id, &mask, &last) ? regs[id] : 0xffffffff;
    }
} s3d;

// Wait until the S3d FIFO is empty and the engine idle, as a driver polls
// MM8504 (bits 13-8 = 110000b).
void wait_s3d_idle() {
    uint32_t a = mmio_addr(0x8504);
    for (int i = 0; i < 1000; i++) {
        if (((mem_read_core(a, 4) >> 8) & 0x3f) == 0x30) return;
    }
    CHECK(false, "S3d engine never idle");
}

void open_locks() {
    set_cr(0x38, 0x48);
    set_cr(0x39, 0xa5);
    outb(0x3c4, 0x08);
    outb(0x3c5, 0x06);
}

// A recognisable pattern in all of video memory, loaded into the DDR3 model
// and the reference directly; every dword differs.
void preload_vram() {
    uint8_t *ref = ref_vram();
    for (uint32_t a = 0; a < VRAM_BYTES; a += 4) {
        uint32_t v = 0x01000193u * (a / 4 + 7) ^ a;
        for (int b = 0; b < 4; b++) tb->ddr.mem[a + b] = ref[a + b] = (uint8_t) (v >> 8 * b);
    }
}

uint32_t ddr_dword(uint32_t offset) {
    uint32_t v = 0;
    for (int b = 3; b >= 0; b--) v = v << 8 | tb->ddr.mem[offset + b];
    return v;
}

// Read one probe address from both sides and compare as far as the
// reference can be compared.
void probe(uint32_t a, bool mmio_dev) {
    Expect e = expect_decode(a);
    bool hit;
    uint32_t c = mem_read_core(a, 4, &hit);
    CHECK(hit == (e.kind != K_NONE), "%08x: core claim %d, expected kind %d", a, hit, e.kind);
    if (e.kind == K_NONE) {
        CHECK(c == 0xffffffff, "%08x: unclaimed read %08x", a, c);
        // PCI 2.1 6.2.5.2: the ROM decodes only with memory space enabled;
        // 86Box ignores the command register for it.
        bool rom_off = st.rom_enable && !st.pci_mem && (a >> 16) == st.rom_base;
        if (!rom_off)
            CHECK(ref_mem_target(a) != REF_MAPPED, "%08x: the reference maps it (CR53 %02x CR58 %02x CR59 %02x CR5A %02x adv %02x mem %d)",
                  a, st.cr[0x53], st.cr[0x58], st.cr[0x59], st.cr[0x5a], st.adv, st.pci_mem);
        return;
    }
    uint32_t r;
    int rt = ref_mem_read(a, 4, &r);
    switch (e.kind) {
        case K_LINEAR:
            if (linear_size() == 0x10000) {
                // 86Box sends this window through its VGA path; compare
                // with video memory directly.
                CHECK(c == ddr_dword(e.offset), "%08x: 64 KiB window (bank %02x, CR31 %02x) core %08x memory[%06x] %08x",
                      a, st.cr[0x6a], st.cr[0x31], c, e.offset, ddr_dword(e.offset));
                return;
            }
            CHECK(rt == REF_MAPPED, "%08x: linear, the reference does not map it (CR53 %02x CR58 %02x CR59 %02x CR5A %02x adv %02x)",
                  a, st.cr[0x53], st.cr[0x58], st.cr[0x59], st.cr[0x5a], st.adv);
            CHECK(c == r, "%08x: linear core %08x reference %08x", a, c, r);
            return;
        case K_ROM:
            if (e.offset < 0x8000) {
                CHECK(rt == REF_MAPPED, "%08x: ROM, the reference does not map it", a);
                CHECK(c == r, "%08x: ROM core %08x reference %08x", a, c, r);
            } else {
                // The 32 KiB image repeats in the 64 KiB window.
                uint32_t m;
                ref_mem_read(a - 0x8000, 4, &m);
                CHECK(c == m, "%08x: ROM mirror core %08x expected %08x", a, c, m);
            }
            return;
        default:
            break;
    }
    if (!mmio_dev) CHECK(rt == REF_MAPPED, "%08x: MMIO, the reference does not map it", a);
    switch (classify(e.offset)) {
        case M_IMAGE:
        case M_HOLE:
            CHECK(c == 0xffffffff, "%08x: MMIO %04x reads %08x", a, e.offset, c);
            break;
        case M_VGA: {
            // Phase 1 answers the index registers and the extended registers;
            // the rest of the VGA belongs to the VGA core (phase 2).
            uint32_t mask = 0;
            for (int b = 0; b < 4; b++) {
                uint32_t port = 0x300 + (e.offset & 0xfc) + b;
                bool own = port == 0x3c4 || port == 0x3d4 || (port == 0x3c5 && st.sr_index >= 8) ||
                           (port == 0x3d5 && st.cr_index >= 0x19);
                if (own) mask |= 0xffu << 8 * b;
            }
            if (!mmio_dev) CHECK((c & mask) == (r & mask), "%08x: VGA alias %04x core %08x reference %08x", a, e.offset, c, r);
            break;
        }
        case M_STREAMS:
            CHECK(c == streams.read(e.offset), "%08x: streams %04x core %08x expected %08x", a, e.offset, c,
                  streams.read(e.offset));
            break;
        case M_PCI: {
            uint32_t want = tb->access(SPACE_CONFIG, e.offset & 0xfc, 0xf, false, 0);
            CHECK(c == want, "%08x: PCI mirror %04x core %08x config %08x", a, e.offset, c, want);
            break;
        }
        case M_MPC: {
            int i = (e.offset & 0xff) / 4;
            uint32_t want = i < 10 ? mpc.r[i] : 0xffffffff;
            CHECK(c == want, "%08x: MPC %04x core %08x expected %08x", a, e.offset, c, want);
            break;
        }
        case M_S3D:
            CHECK(c == s3d.read(e.offset), "%08x: S3d %04x core %08x expected %08x", a, e.offset, c,
                  s3d.read(e.offset));
            break;
        default:
            break;
    }
}

// Random window configurations, probed at their edges and inside.
void test_mapping(int iterations) {
    enable_card();
    open_locks();
    preload_vram();
    static const uint8_t bases[] = {0x70, 0x40, 0xe0, 0xf4, 0x08, 0xfc};
    for (int it = 0; it < iterations; it++) {
        // Mostly aligned bases; sometimes CR59 bits 1-0 or CR5A, where the
        // new MMIO window is the databook's BAR0 + 16 MiB and 86Box's is
        // the unaligned linear base + 16 MiB.
        uint8_t b59 = bases[rnd(6)];
        uint8_t b5a = 0;
        if (chance(0.25)) b59 |= rnd(4);
        if (chance(0.25)) b5a = rnd(256);
        if (chance(0.3)) {
            cfg_write(0x13, b59);             // BAR0 sets CR59 bits 7-2
            st.cr[0x59] = (b59 & 0xfc) | (st.cr[0x59] & 3);
        } else
            set_cr(0x59, b59);
        set_cr(0x5a, b5a);
        bool mmio_dev = (st.cr[0x59] & 3) || st.cr[0x5a];
        // CR58: size, enable, and the bits without a decode effect.
        set_cr(0x58, (rnd(4)) | (chance(0.7) ? 0x10 : 0) | (rnd(2) << 3) | (rnd(2) << 7));
        set_cr(0x53, (rnd(4) << 3) | (rnd(2) << 5));
        set_cr(0x31, rnd(2));
        set_cr(0x6a, rnd(256));
        if (chance(0.1)) {
            bool mem = chance(0.5);
            cfg_write(4, mem ? 3 : 1);
            st.pci_mem = mem;
        } else if (!st.pci_mem) {
            cfg_write(4, 3);
            st.pci_mem = true;
        }
        if (chance(0.3)) {
            st.rom_enable = chance(0.7);
            st.rom_base = chance(0.5) ? 0x000c : 0x00e0 | rnd(16);
            cfg_write(0x32, st.rom_base & 0xff);
            cfg_write(0x33, st.rom_base >> 8);
            cfg_write(0x30, st.rom_enable);
        }
        // Only where 86Box sees the same window, so both keep the same bits.
        if (uint32_t a = mmio_addr(0x850c); a && !mmio_dev && chance(0.3)) {
            // A dword write, as drivers do: 86Box's byte path ignores MM850C.
            uint32_t v = (uint32_t) rng() & ~0x20u;   // bit 5: 86Box's old MMIO enable, reserved
            mem_write(a, 4, v);
            st.adv = v & 0x13;
        }

        std::vector<uint32_t> probes;
        uint32_t size = linear_size();
        uint32_t base = (((uint32_t) st.cr[0x59] << 24) | ((uint32_t) st.cr[0x5a] << 16)) & ~(size - 1);
        for (int i = 0; i < 6; i++) probes.push_back(base + (rnd(size) & ~3u));
        probes.push_back(base);
        probes.push_back(base + size - 4);
        probes.push_back(base + size);
        probes.push_back(base - 4);
        uint32_t nm = ((uint32_t) (st.cr[0x59] & 0xfc) << 24) + NEW_MMIO;
        static const uint32_t offsets[] = {0x0000, 0x7ffc, 0x8000, 0x8004, 0x803c, 0x8180, 0x81c8, 0x81fc,
                                           0x8200, 0x8204, 0x820c, 0x8224, 0x8228, 0x83c4, 0x83d4, 0x83d8,
                                           0x8504, 0x850c, 0xa4d4, 0xa8f4, 0xad7c, 0xb4ec, 0xb57c, 0xb600,
                                           0xd000, 0xeffc, 0xf000, 0xff00, 0xff60, 0xfffc, 0x8100, 0x8400};
        for (uint32_t off : offsets) {
            if (classify(off) == M_LPB || classify(off) == M_STATUS) continue;
            probes.push_back(nm + off);
            probes.push_back(0xa0000 + off);
            probes.push_back(0xb0000 + off);
        }
        probes.push_back(nm - 4);
        probes.push_back(nm + 0x10000);
        probes.push_back(((uint32_t) st.rom_base << 16) + (rnd(0x10000) & ~3u));
        probes.push_back(((uint32_t) st.rom_base << 16) + 0xfffc);
        for (int i = 0; i < 4; i++) probes.push_back(rng() & ~3u);
        for (uint32_t a : probes) {
            probe(a, mmio_dev);
        }
    }
}

uint8_t inb_core(uint16_t port) {
    return tb->access(SPACE_IO, port & ~3u, lane_mask(port, 1), false, 0) >> (port & 3) * 8;
}

// A short CRTC frame for the interrupt tests: 5 characters a line, 18 lines,
// vertical retrace from line 5 to 7, or never (start at line 3FFh).
void crtc_retrace(bool on) {
    set_cr(0x00, 0x00);
    set_cr(0x06, 0x10);
    set_cr(0x07, on ? 0x00 : 0x84);
    set_cr(0x10, on ? 0x05 : 0xff);
}

// MM8504, MM850C, the interrupt, the engine reset and the DMA registers.
void test_status() {
    enable_card();
    open_locks();
    tb->top->emulate_refresh = 1;                   // the short frames' own rate
    uint32_t s = mmio_addr(0x8504);
    auto status = [&] { return mem_read_core(s, 4); };
    auto expect_irq = [&](bool want, const char *what) {
        tb->run(4);
        CHECK(tb->top->irq == want, "irq %d, expected %d: %s", tb->top->irq, want, what);
    };
    // One vertical retrace from the CRTC, seen in MM8504 bit 0.
    auto pulse_vsync = [&] {
        crtc_retrace(true);
        int n = 0;
        while (!(status() & 1) && n++ < 200) tb->run(50);
        CHECK(status() & 1, "no vertical sync from the CRTC");
        crtc_retrace(false);
        tb->run(1000);
    };
    crtc_retrace(false);
    tb->run(1000);
    mem_write(s, 4, 0x7f, false);                    // clear everything, all disabled
    tb->run(8);
    CHECK(status() == 0x3000, "MM8504 after clearing: %08x", status());

    // Command FIFO empty (bit 3): set when a command-path write drains.
    outb(0x3c4, 0x08);
    tb->run(8);
    CHECK((status() & 0xff) == 0x08, "bit 3 after a port write: %08x", status());
    // S3d FIFO empty (bit 6): set when an S3d write drains.
    mem_write(mmio_addr(0xa4d4), 4, 0x1238, false);
    tb->run(8);
    CHECK((status() & 0xff) == 0x48, "bit 6 after an S3d write: %08x", status());
    // Vertical sync (bit 0).
    pulse_vsync();
    CHECK((status() & 0xff) == 0x49, "bit 0 after vsync: %08x", status());
    mem_write(s, 4, 0x41, false);                    // clear bits 6 and 0
    CHECK((status() & 0xff) == 0x08, "after clearing 6 and 0: %08x", status());

    // Interrupt enables at their databook positions; CR32 bit 4 gates INTA#.
    set_cr(0x32, 0x10);
    mem_write(s, 4, 0x08, false);                    // clear bit 3 (the CR32 write set it)
    tb->run(8);
    CHECK((status() & 0xff) == 0x00, "status before the enables: %08x", status());
    expect_irq(false, "nothing pending");
    // Each enable bit against its status bit: VSY 8/0, 3DD 9/1, OVF 10/2,
    // EMP 11/3, HDD 7/4, CDD 12/5, 3DF 13/6.
    pulse_vsync();                                   // bit 0, and bit 3 from the CRTC writes
    mem_write(s, 4, 0x0800 | 0x08, false);           // FIFO EMP enable, clear bit 3
    expect_irq(false, "EMP enabled but clear, vsync pending but not enabled");
    mem_write(s, 4, 0x0100, false);                  // VSY enable only
    expect_irq(true, "vsync pending and enabled");
    set_cr(0x32, 0x00);
    expect_irq(false, "CR32 bit 4 clear");
    set_cr(0x32, 0x10);
    mem_write(s, 4, 0x0100 | 0x08, false);           // keep VSY enabled, clear bit 3 (CR32 write)
    expect_irq(true, "CR32 bit 4 set again");
    mem_write(s, 4, 0x0100 | 0x01, false);
    expect_irq(false, "vsync cleared");
    mem_write(s, 4, 0x2000, false);                  // 3DF enable
    mem_write(mmio_addr(0xa4d8), 4, 0x88, false);
    expect_irq(true, "S3d FIFO empty enabled");
    mem_write(s, 4, 0x0080 | 0x40, false);           // HDD enable only, clear 6
    expect_irq(false, "host DMA done never sets");
    mem_write(s, 4, 0x1000 | 0x0400 | 0x0200, false);  // CDD, OVF, 3DD
    expect_irq(false, "command DMA, overflow and engine done pending without a cause");
    mem_write(s, 4, 0x0800 | 0x08, false);           // EMP enable, clear 3
    outb(0x3c4, 0x08);
    expect_irq(true, "command FIFO empty enabled");
    mem_write(s, 4, 0x0000 | 0x7f, false);
    expect_irq(false, "all clear");
    CHECK(tb->top->irq == 0, "irq after disabling");

    // The VGA vertical retrace interrupt: CR11 bit 4 clear holds it
    // cleared, bit 5 clear puts it on INTA# (through CR32 bit 4); input
    // status 0 bit 7 shows it either way.
    set_cr(0x11, 0x02);
    crtc_retrace(true);
    tb->run(3000);
    CHECK(!(inb_core(0x3c2) & 0x80), "3C2 bit 7 with CR11 bit 4 clear");
    expect_irq(false, "CR11 bit 4 clear");
    set_cr(0x11, 0x12);
    for (int n = 0; n < 200 && !(inb_core(0x3c2) & 0x80); n++) tb->run(50);
    crtc_retrace(false);
    CHECK(inb_core(0x3c2) & 0x80, "3C2 bit 7 after a retrace with CR11 bit 4 set");
    expect_irq(true, "VGA vertical interrupt");
    set_cr(0x11, 0x32);
    expect_irq(false, "CR11 bit 5 set");
    CHECK(inb_core(0x3c2) & 0x80, "3C2 bit 7 with CR11 bit 5 set");
    set_cr(0x11, 0x12);
    expect_irq(true, "CR11 bit 5 clear again");
    set_cr(0x32, 0x00);
    expect_irq(false, "VGA interrupt with CR32 bit 4 clear");
    set_cr(0x32, 0x10);
    set_cr(0x11, 0x02);
    expect_irq(false, "CR11 bit 4 cleared it");
    CHECK(!(inb_core(0x3c2) & 0x80), "3C2 bit 7 after clearing");
    mem_write(s, 4, 0x7f, false);

    // The CRTC's speed: the short frame has 18 lines of 5 characters of 8
    // dots at 25.175 MHz, 2860 clocks at 100 MHz. At 15 and 16 bpp, as at
    // S3's BIOS modes, a character takes 4 dots.
    auto frame_clocks = [&] {
        auto vsync = [&] {
            mem_write(s, 4, 0x01, false);
            for (int n = 0; n < 2000 && !(status() & 1); n++) {}
            return tb->cycle;
        };
        auto begin = vsync();
        for (int i = 0; i < 20; i++) vsync();
        return double(tb->cycle - begin) / 20;
    };
    auto expect_frame = [&](double want, const char *what) {
        double clocks = frame_clocks();
        CHECK(std::fabs(clocks - want) < want * 0.02, "%s: a frame of %.0f clocks, expected %.0f", what, clocks, want);
    };
    set_misc(0x23);
    outb(0x3c4, 0x01); outb(0x3c5, 0x01);
    crtc_retrace(true);
    const double frame = 18 * 5 * 8 / 25.175e6 * 100e6;
    expect_frame(frame, "VGA");
    outb(0x3ce, 0x06); outb(0x3cf, 0x05);            // graphics
    set_cr(0x3a, 0x10);                              // enhanced
    expect_frame(frame, "8 bpp");
    for (int v : {0x30, 0x50}) {
        set_cr(0x67, v);
        expect_frame(frame / 2, v == 0x30 ? "15 bpp" : "16 bpp");
    }
    set_cr(0x67, 0x70);
    expect_frame(frame, "24 bpp");
    set_cr(0x67, 0xd0);
    expect_frame(frame, "32 bpp");
    for (int format : {0, 3, 5, 6, 7}) {             // the primary stream
        mem_write(mmio_addr(0x8180), 4, uint32_t(format) << 24, false);
        set_cr(0x67, 0x0c);
        expect_frame(format == 3 || format == 5 ? frame / 2 : frame, "primary stream");
    }
    set_cr(0x67, 0x00);
    set_cr(0x3a, 0x00);
    outb(0x3ce, 0x06); outb(0x3cf, 0x00);
    crtc_retrace(false);
    mem_write(s, 4, 0x7f, false);

    // MM850C: bits 4 and 1-0 kept, 9-6 the free command slots.
    for (int i = 0; i < 16; i++) {
        uint32_t v = rng() & ~0x20u;
        mem_write(mmio_addr(0x850c), 4, v, false);
        uint32_t c = mem_read_core(mmio_addr(0x850c), 4);
        CHECK(c == ((v & 0x13) | 8u << 6), "MM850C wrote %08x read %08x", v, c);
    }
    mem_write(mmio_addr(0x850c), 4, 0, false);

    // DMA registers. The PCI bus master bit is off, so the command DMA stays
    // put; the write pointer's update bit waits, once the DMA is enabled.
    uint32_t dma[8];
    for (int round = 0; round < 40; round++) {
        for (int i = 0; i < 8; i++) {
            uint8_t sel = round ? 1 + rnd(15) : 0xf;
            uint32_t v = rng();
            tb->access(SPACE_MEMORY, mmio_addr(0x8580 + 4 * i), sel, true, v);
            dma[i] = round ? merge(dma[i], v, sel) : v;
        }
        bool big = dma[4] & 2;
        uint32_t pointer = big ? 0xfffc : 0xffc;
        dma[4] &= 0xfffff002;
        dma[5] &= 0xfffc;
        dma[6] &= pointer;
        dma[7] &= 1;
        for (int i = 0; i < 8; i++) {
            uint32_t c = mem_read_core(mmio_addr(0x8580 + 4 * i), 4);
            if (i == 5) c &= 0xfffeffff;
            CHECK(c == dma[i], "DMA register %x: %08x expected %08x", 0x8580 + 4 * i, c, dma[i]);
        }
        CHECK(status() >> 8 == 0x30, "MM8504 with the command DMA held: %08x", status());
    }
    mem_write(mmio_addr(0x859c), 4, 0, false);

    // MPC registers, then both engine resets restore them.
    for (int round = 0; round < 2; round++) {
        for (int i = 0; i < 10; i++) {
            uint32_t v = rng();
            uint8_t sel = chance(0.5) ? 0xf : 1 + rnd(15);
            tb->access(SPACE_MEMORY, mmio_addr(0x8200 + 4 * i), sel, true, v);
            mpc.r[i] = merge(mpc.r[i], v, sel) & MpcModel::mask(i);
        }
        for (int i = 0; i < 10; i++) {
            uint32_t c = mem_read_core(mmio_addr(0x8200 + 4 * i), 4);
            CHECK(c == mpc.r[i], "MPC %x: %08x expected %08x", 0x8200 + 4 * i, c, mpc.r[i]);
        }
        // An S3d write left in the FIFO by the reset is dropped.
        if (round == 0) {
            mem_write(s, 4, 0x8000, false);          // MM8504 bits 15-14 = 10b: reset
            mem_write(s, 4, 0x4000, false);          // 01b: enable
        } else {
            set_cr(0x66, 0x02);
            set_cr(0x66, 0x00);
        }
        mpc.reset();
        for (int i = 0; i < 10; i++) {
            uint32_t c = mem_read_core(mmio_addr(0x8200 + 4 * i), 4);
            CHECK(c == mpc.r[i], "MPC %x after reset %d: %08x expected %08x", 0x8200 + 4 * i, round, c, mpc.r[i]);
        }
    }
    // While held in reset, S3d writes are dropped.
    mem_write(s, 4, 0x8000, false);
    mem_write(mmio_addr(0xa4d4), 4, 0x5550, false);
    mem_write(s, 4, 0x4000, false);
    wait_s3d_idle();
    CHECK(mem_read_core(mmio_addr(0xa4d4), 4) == 0x1238, "S3d write during engine reset took effect");

    // The PCI configuration mirror writes configuration space.
    mem_write(mmio_addr(0x803c), 1, 0x5a, false);
    CHECK(cfg_read_core(0x3c) == 0x5a, "interrupt line through the MMIO mirror");
}

// S3d register file: shared registers, documented bits, byte enables,
// launches. Dword writes to the 2D registers are compared with 86Box too.
void test_s3d(int steps) {
    enable_card();
    open_locks();
    uint64_t launches0 = tb->launches;
    auto random_offset = [&](bool twod_only) {
        static const uint32_t blocks[] = {0xa000, 0xa400, 0xa800, 0xac00, 0xb000, 0xb400};
        uint32_t block = blocks[twod_only ? 1 + rnd(3) : rnd(6)];
        if (block == 0xa000) return block + 0x100 + 4 * (uint32_t) rnd(48);
        return block + 0xd4 + 4 * (uint32_t) rnd(43);
    };
    // Commands stay NOP (1111b) or keep AE set so nothing draws in 86Box.
    auto command_value = [&]() {
        uint32_t v = rng();
        return (v & ~(0xfu << 27)) | (0xfu << 27);
    };
    // Phase A: dword writes to the 2D blocks, compared with 86Box. Colours
    // are compared on their documented 24 bits, line endpoints on 11.
    for (int i = 0; i < steps / 2; i++) {
        uint32_t off = random_offset(true);
        if (chance(0.6)) {
            uint32_t v = (off & 0x3fc) == 0x100 ? command_value() : (uint32_t) rng();
            mem_write(mmio_addr(off), 4, v);
            s3d.write(off, 0xf, v);
        } else {
            wait_s3d_idle();
            uint32_t c = mem_read_core(mmio_addr(off), 4), want = s3d.read(off);
            CHECK(c == want, "S3d %04x core %08x expected %08x", off, c, want);
            int id;
            uint32_t mask;
            bool last;
            if (S3dModel::lookup(off, &id, &mask, &last) && (off & 0xfc00) != 0xa000) {
                uint32_t r;
                ref_mem_read(mmio_addr(off), 4, &r);
                uint32_t x = off & 0x3fc;
                // Registers 86Box cannot read back give FFFFFFFFh there.
                bool readable = !((off & 0xfc00) == 0xa800 && (x == 0xe8 || x == 0xec || x == 0xf0)) &&
                                !((off & 0xfc00) != 0xa400 && (x == 0xf8 || x == 0xfc)) &&
                                !((off & 0xfc00) != 0xa400 && x >= 0x104 && x <= 0x10c);
                if (readable) CHECK((c & mask) == (r & mask), "S3d %04x core %08x 86Box %08x", off, c, r & mask);
            }
        }
    }
    // Phase B: every block, byte enables, model only.
    for (int i = 0; i < steps / 2; i++) {
        uint32_t off = chance(0.05) ? 0xa000 + (rnd(0x800) & ~3u) : random_offset(false);
        if (chance(0.6)) {
            static const uint8_t sels[] = {0xf, 0xf, 0x1, 0x2, 0x4, 0x8, 0x3, 0xc, 0x6};
            uint8_t sel = sels[rnd(9)];
            uint32_t v = rng();
            // CMD_SET keeps a NOP command (bits 30-27), so nothing draws.
            if ((off & 0x3fc) == 0x100) {
                sel |= 0x8;
                v |= 0xfu << 27;
            }
            tb->access(SPACE_MEMORY, mmio_addr(off), sel, true, v);
            s3d.write(off, sel, v);
        } else {
            wait_s3d_idle();
            uint32_t c = mem_read_core(mmio_addr(off), 4), want = s3d.read(off);
            CHECK(c == want, "S3d %04x core %08x expected %08x", off, c, want);
        }
    }
    wait_s3d_idle();
    CHECK(tb->launches - launches0 == s3d.launches, "launches %llu, expected %llu",
          (unsigned long long) (tb->launches - launches0), (unsigned long long) s3d.launches);
    std::printf("  %llu launches\n", (unsigned long long) s3d.launches);
}

// ------------------------------------------------------------ 2D engine
// Random 2D commands (BitBLT from the screen or from image transfers,
// rectangle fill, line, polygon) on both sides; all of video memory is
// compared whenever the engine has gone idle.
bool blit_trace = std::getenv("VIRGE_TRACE") != nullptr;
void s3d_reg(uint32_t off, uint32_t v) {
    if (blit_trace) std::fprintf(stderr, "    %04x <- %08x\n", off, v);
    mem_write(mmio_addr(off), 4, v);
    s3d.write(off, 0xf, v);
}

// Wait for the engine as a driver does, polling back to back, however long
// the command runs.
// cpu_writes: the CPU wrote memory meanwhile, so requests may still be
// out that are not the engine's; wait for memory to go quiet instead.
void wait_engine(bool cpu_writes = false) {
    uint32_t a = mmio_addr(0x8504);
    for (uint64_t limit = tb->cycle + 20'000'000; tb->cycle < limit;)
        if (((mem_read_core(a, 4) >> 8) & 0x3f) == 0x30) {
            // Idle means memory holds the result and nothing is still due
            // (the display is off in these tests).
            if (cpu_writes) {
                int quiet = 0;
                for (uint64_t end = tb->cycle + 1000000; quiet < 256 && tb->cycle < end; tb->tick())
                    quiet = tb->top->mem_cyc || !tb->ddr.queue.empty() ? 0 : quiet + 1;
                CHECK(quiet == 256, "memory never went quiet after the S3d engine");
                return;
            }
            CHECK(!tb->top->mem_cyc && tb->ddr.queue.empty(), "S3d engine idle with memory requests outstanding");
            return;
        }
    std::fprintf(stderr, "S3d engine never went idle\n");
    dump_engine();
}

#ifdef DISPLAY_TB
[[noreturn]] void dump_engine() { std::exit(1); }
#else
[[noreturn]] void dump_engine() {
    auto *r = tb->top->rootp;
    std::fprintf(stderr, "S3d engine: CMD_SET %08x, walker %d, span drawn %d, next %d, "
                 "image data active %d, %d reads and %d writes outstanding\n",
                 r->virge__DOT__s2d__DOT__cmd, r->virge__DOT__s2d__DOT__walk, r->virge__DOT__s2d__DOT__p_act,
                 r->virge__DOT__s2d__DOT__nx_valid, r->virge__DOT__s2d__DOT__img_active,
                 r->virge__DOT__s2d__DOT__reads_out, r->virge__DOT__s2d__DOT__writes_out);
    std::fprintf(stderr, "  3D unit: walker %d, spans %d, span drawn %d, next %d, pixels queued %d, "
                 "%d reads and %d writes outstanding\n",
                 r->virge__DOT__s3d_unit__DOT__walk, r->virge__DOT__s3d_unit__DOT__span_count,
                 r->virge__DOT__s3d_unit__DOT__p_act, r->virge__DOT__s3d_unit__DOT__nx_valid,
                 r->virge__DOT__s3d_unit__DOT__pf_count, r->virge__DOT__s3d_unit__DOT__reads_out,
                 r->virge__DOT__s3d_unit__DOT__writes_out);
    std::fprintf(stderr, "  3D unit: busy %d, registers busy %d, slot %d, slot use %d %d %d %d, looking up %d "
                 "(blocked %d %d), flights empty %d, back dry %d, combiners empty %d %d\n",
                 r->virge__DOT__s3d_unit__DOT__busy, r->virge__DOT__s3d_unit__DOT__regs_busy,
                 r->virge__DOT__s3d_unit__DOT__wslot, r->virge__DOT__s3d_unit__DOT__use_count[0],
                 r->virge__DOT__s3d_unit__DOT__use_count[1], r->virge__DOT__s3d_unit__DOT__use_count[2],
                 r->virge__DOT__s3d_unit__DOT__use_count[3], r->virge__DOT__s3d_unit__DOT__cs_valid, r->virge__DOT__s3d_unit__DOT__z_blocked,
                 r->virge__DOT__s3d_unit__DOT__d_blocked,
                 r->virge__DOT__s3d_unit__DOT__flight_empty, r->virge__DOT__s3d_unit__DOT__back_dry,
                 r->virge__DOT__s3d_unit__DOT__z_empty, r->virge__DOT__s3d_unit__DOT__c_empty);
#define U(x) (unsigned) r->virge__DOT__s3d_unit__DOT__##x
    std::fprintf(stderr, "  3D fetch: head %d (hazard %d), lines left Z %u D %u, fills Z %u/%u D %u/%u (done empty %d %d), "
                 "head ready %d, Z and D waiting to decide %d %d\n",
                 U(hd_valid), U(hazard), U(cs_z_left), U(cs_d_left), U(z_fill_total), U(z_done_head), U(d_fill_total),
                 U(d_done_head), U(z_done_empty), U(d_done_empty), U(head_ready), U(z_tags__DOT__b_valid),
                 U(d_tags__DOT__b_valid));
    std::fprintf(stderr, "  3D lookups: Z queue empty %u, D queue empty %u, D line %05x set %03x seq %u (in use %u, pending %u), "
                 "retired Z %u D %u, next seq %u, cs seq %u, z done count %u d done count %u\n",
                 U(z_tags__DOT__q_empty), U(d_tags__DOT__q_empty), U(d_tags__DOT__b_line), U(d_tags__DOT__b_set),
                 U(d_tags__DOT__b_seq), U(d_tags__DOT__in_use), U(d_probe_hit), U(z_ret_seq), U(d_ret_seq), U(seq_next),
                 U(cs_seq), U(z_done__DOT__count), U(d_done__DOT__count));
#undef U
    std::exit(1);
}

int vram_mismatches(const char *what) {
    const uint8_t *ref = ref_vram();
    int bad = 0;
    for (uint32_t a = 0; a < VRAM_BYTES; a++)
        if (tb->ddr.mem[a] != ref[a]) {
            if (bad < 6) std::fprintf(stderr, "  %s: VRAM %06x core %02x reference %02x\n", what, a,
                                      tb->ddr.mem[a], ref[a]);
            bad++;
        }
    return bad;
}

// Doublewords an image transfer takes (databook 19.3, ITA and FDO): pixels
// use the bits in order, a colour pixel may straddle two doublewords, and
// at the end of each row the rest is dropped to the ITA boundary; the next
// row starts with what is left.
int image_dwords(int w, int h, int bytes, bool mono, int ita, int fdo) {
    int pb = mono ? 1 : bytes * 8;
    int mask = ita == 0 ? ~7 : ita == 1 ? ~15 : ~31;
    int bits = 0, carried = 0, dwords = 0;
    bool first = true;
    for (int y = 0; y < h; y++) {
        for (int x = 0; x < w; x++) {
            while (mono ? bits == 0 : carried + bits < pb) {
                if (!mono && bits) { carried += bits; bits = 0; }
                bits = 32 - (first ? fdo * 8 : 0);
                first = false;
                dwords++;
            }
            bits -= mono ? 1 : pb - carried;
            carried = 0;
        }
        bits &= mask;
    }
    return dwords;
}

// A destination stride: mostly anything, sometimes shorter than a row, so
// rows overlap and each must see the one drawn before it.
uint32_t random_stride() { return 8 * (1 + (uint32_t) rnd(chance(0.15) ? 8 : 511)); }

uint32_t random_rop() {
    static const uint8_t common[] = {0xcc, 0xcc, 0xf0, 0xf0, 0x00, 0xff, 0x55, 0x5a, 0x66, 0x88, 0xee,
                                     0xbb, 0xc0, 0xaa, 0x33, 0x0f, 0xb8, 0xe2};
    return chance(0.5) ? common[rnd(sizeof common)] : (uint32_t) rnd(256);
}

// Bytes a coordinate pair of rows covers, for overlap checks.
struct Range { uint32_t lo, hi; };
bool disjoint(Range a, Range b) { return a.hi <= b.lo || b.hi <= a.lo; }

void test_blit(int commands) {
    enable_card();
    open_locks();
    preload_vram();
    // Status and register reads may sit behind the engine: give the S3d
    // FIFO a clean start with a NOP.
    s3d_reg(0xa500, 0x78000000);
    wait_engine();
    struct Poly { bool valid = false; int64_t l, r; } poly;   // edges as left by the last polygon
    int counts[6] = {};
    int batch = 0, resets = 0;
    bool prev_ae = false;
    for (int c = 0; c < commands; c++) {
        if (blit_trace) std::fprintf(stderr, "command %d\n", c);
        int bpp_sel = (int) rnd(3), bytes = bpp_sel + 1;
        int kind = (int) rnd(100);
        bool hc = chance(0.3), de = !chance(0.05), ae = chance(0.2);
        uint32_t rop = random_rop() << 17;
        uint32_t fmt = (uint32_t) bpp_sel << 2;
        if (bpp_sel == 2 && chance(0.1)) fmt = (uint32_t) (3 + rnd(5)) << 2;   // reserved: 24 bpp
        // Clip rectangle (always written; HC decides).
        uint32_t cl = rnd(1024), cr = cl + rnd(1100), ct = rnd(1024), cb = ct + rnd(1100);
        s3d_reg(0xa4dc, (std::min<uint32_t>(cl, 2047) << 16) | std::min<uint32_t>(cr, 2047));
        s3d_reg(0xa4e0, (std::min<uint32_t>(ct, 2047) << 16) | std::min<uint32_t>(cb, 2047));
        uint32_t base_cmd = (hc ? 2u : 0) | fmt | (de ? 0x20u : 0) | rop | (ae ? 1u : 0);
        // With AE left set, the next command's last register would launch
        // the old command again: a NOP with AE clear ends it, as a driver
        // must.
        if (prev_ae && !ae) s3d_reg(0xa500, 0x78000000);
        prev_ae = ae;
        if (kind < 50) {
            // BitBLT. Width and height: mostly small, sometimes long rows.
            bool image = chance(0.4);
            int w = chance(0.1) ? 1 + (int) rnd(2048) : 1 + (int) rnd(chance(0.5) ? 16 : 200);
            // Some wide ones run long enough to fill the line buffers.
            int h = 1 + (int) rnd(w > 400 ? (chance(0.3) ? 16 : 4) : chance(0.3) ? 4 : 48);
            if (chance(0.02)) h = 0;
            bool xp = chance(0.5), yp = chance(0.5);
            uint32_t dstr = 8 * (1 + (uint32_t) rnd(511)), sstr = 8 * (1 + (uint32_t) rnd(511));
            if (image) dstr = random_stride();
            bool scroll = !image && chance(0.3);
            uint32_t dx = rnd(2048), dy = rnd(1400), sx = rnd(2048), sy = rnd(1400);
            uint32_t dbase = 0x4000 + 8 * (uint32_t) rnd(0x40000), sbase = 0x4000 + 8 * (uint32_t) rnd(0x40000);
            if (scroll) {
                // One surface: source and destination in the same rows, the
                // directions a driver picks so nothing is read after it is
                // overwritten. Coordinates are the first pixel drawn.
                // Each row stays inside its stride, as on any real
                // surface: a row running into the next would overlap its
                // own source within one span.
                sbase = dbase;
                int xroom = std::min(2048, 4000 / bytes) - w;
                if (xroom < 1) { c--; continue; }
                uint32_t x0 = rnd(xroom), y0 = rnd(1200);
                uint32_t x1 = std::min<uint32_t>(xroom, x0 + rnd(64) - std::min<uint32_t>(x0, 32));
                dstr = sstr = 8 * (uint32_t) (((std::max(x0, x1) + w) * bytes + 7) / 8 + rnd(64));
                if (dstr > 4088) dstr = sstr = 4088;
                uint32_t y1 = y0 + rnd(64) - std::min<uint32_t>(y0, 32);
                xp = x1 <= x0;
                yp = y1 <= y0;
                sx = xp ? x0 : x0 + w - 1;
                dx = xp ? x1 : x1 + w - 1;
                sy = yp ? y0 : y0 + h - 1;
                dy = yp ? y1 : y1 + h - 1;
            } else {
                if (!yp) { dy += h; sy += h; }
            }
            // Keep every row inside memory: the reference does not wrap a
            // pixel at the end of it.
            auto rows = [&](uint32_t base, uint32_t y, uint32_t str) {
                uint32_t top = yp ? y : y - (h ? h - 1 : 0);
                return Range{base + top * str, base + (top + h) * str + 2048 * 3};
            };
            Range d = rows(dbase, dy, dstr), s = rows(sbase, sy, sstr);
            if (d.hi > VRAM_BYTES || s.hi > VRAM_BYTES) { c--; continue; }
            uint32_t cmd = base_cmd | (xp ? 1u << 25 : 0) | (yp ? 1u << 26 : 0);
            bool mono = image && chance(0.5);
            int ita = (int) rnd(4), fdo = (int) rnd(4);
            bool tp = chance(0.3);
            if (image) cmd |= 0x80 | (mono ? 0x40 : 0) | (uint32_t) ita << 10 | (uint32_t) fdo << 12;
            else if (chance(0.1)) cmd |= 0x40;   // MS without IDS: colour (as 86Box)
            if (tp) cmd |= 0x200;
            // A screen source must not overlap the destination unless it is
            // the scroll case above.
            if (!image && !scroll && !disjoint(d, s)) { c--; continue; }
            bool mp = chance(0.4);
            if (mp) cmd |= 0x100;
            // Pattern, colours.
            if (mp) {
                s3d_reg(0xa4e8, rng());
                s3d_reg(0xa4ec, rng());
            } else {
                for (int k = 0; k < 16 * bytes; k++) s3d_reg(0xa100 + 4 * k, rng());
            }
            s3d_reg(0xa4f0, rng() & 0xffffff);
            s3d_reg(0xa4f4, rng() & 0xffffff);
            uint32_t key = rng() & 0xffffff;
            if (bytes == 1) key = (key & ~0xff00u) | (key & 0xff) << 8;   // DATA 1 = DATA 2 (19.3)
            s3d_reg(0xa4f8, rng() & 0xffffff);
            s3d_reg(0xa4fc, key);
            s3d_reg(0xa4d4, sbase);
            s3d_reg(0xa4d8, dbase);
            s3d_reg(0xa4e4, dstr << 16 | sstr);
            s3d_reg(0xa504, (uint32_t) (w - 1) << 16 | (uint32_t) h);
            s3d_reg(0xa508, sx << 16 | (sy & 0x7ff));
            if (ae) {
                s3d_reg(0xa500, cmd);
                s3d_reg(0xa50c, dx << 16 | (dy & 0x7ff));
            } else {
                s3d_reg(0xa50c, dx << 16 | (dy & 0x7ff));
                s3d_reg(0xa500, cmd);
            }
            if (image) {
                // Image data: random, with the key's bytes common so the
                // colour key matches now and then.
                int n = h ? image_dwords(w, h, bytes, mono, ita, fdo) : 0;
                if (blit_trace) std::fprintf(stderr, "    %d image dwords\n", n);
                for (int k = 0; k < n; k++) {
                    uint32_t v = rng();
                    if (!mono && tp)
                        for (int b = 0; b < 4; b++)
                            if (chance(0.4)) {
                                uint32_t kb = (key >> 8 * (b % bytes)) & 0xff;
                                v = (v & ~(0xffu << 8 * b)) | kb << 8 * b;
                            }
                    if (blit_trace && k < 3) std::fprintf(stderr, "    image %08x\n", v);
                    mem_write(mmio_addr(4 * (uint32_t) (k & 0x1fff)), 4, v);
                }
                counts[mono ? 1 : 2]++;
            } else
                counts[0]++;
        } else if (kind < 65) {
            // Rectangle fill (MP set, as 19.3 asks for).
            int w = 1 + (int) rnd(chance(0.1) ? 2048 : 300), h = 1 + (int) rnd(w > 400 ? 4 : 64);
            uint32_t dstr = random_stride();
            uint32_t dx = rnd(2048), dy = rnd(1400), dbase = 0x4000 + 8 * (uint32_t) rnd(0x40000);
            bool xp = chance(0.5), yp = chance(0.5);
            if (!yp) dy += h;
            uint32_t top = yp ? dy : dy - (h - 1);
            if (dbase + (top + h) * dstr + 6144 > VRAM_BYTES) { c--; continue; }
            s3d_reg(0xa4f4, rng() & 0xffffff);
            s3d_reg(0xa4d8, dbase);
            s3d_reg(0xa4e4, dstr << 16 | 8);
            s3d_reg(0xa504, (uint32_t) (w - 1) << 16 | (uint32_t) h);
            uint32_t cmd = base_cmd | 0x100 | 2u << 27 | (xp ? 1u << 25 : 0) | (yp ? 1u << 26 : 0);
            if (ae) {
                s3d_reg(0xa500, cmd);
                s3d_reg(0xa50c, dx << 16 | dy);
            } else {
                s3d_reg(0xa50c, dx << 16 | dy);
                s3d_reg(0xa500, cmd);
            }
            counts[3]++;
        } else if (kind < 85) {
            // Line, drawn from the bottom (LYSTART) up, LYCNT scan lines.
            int cnt = 1 + (int) rnd(chance(0.2) ? 600 : 64);
            int y0 = cnt - 1 + (int) rnd(2048 - cnt);
            int x0 = (int) rnd(2048), x1 = (int) rnd(2048);
            if (chance(0.5)) x1 = std::clamp(x0 + (int) rnd(129) - 64, 0, 2047);
            bool dir = x1 >= x0;
            int64_t ldx = cnt > 1 ? ((int64_t) (x1 - x0) << 20) / (cnt - 1) : (int64_t) (x1 - x0) << 20;
            int64_t xs = ((int64_t) x0 << 20) + (cnt > 1 ? ldx / 2 : 0) + (int64_t) rnd(1 << 19);
            uint32_t e0 = x0, e1 = x1;
            if (chance(0.3)) {
                // Arbitrary values, X kept inside 12 bits signed.
                ldx = (int64_t) rnd(1u << 24) - (1 << 23);
                if (chance(0.3)) ldx = ((int64_t) rnd(4096) - 2048) << 20;
                xs = ((int64_t) rnd(4096) - 2048) << 20 | (int64_t) rnd(1 << 20);
                e0 = rnd(2048);
                e1 = rnd(2048);
                dir = chance(0.5);
            }
            // The X accumulator stays inside 12 bits signed (LXSTART's
            // integer part) on every scan line it is used for.
            int64_t last = xs + ldx * (cnt - 1);
            if (std::min(xs, last) < -((int64_t) 2048 << 20) || std::max(xs, last) >= ((int64_t) 2048 << 20)) {
                c--;
                continue;
            }
            uint32_t dstr = random_stride(), dbase = 0x4000 + 8 * (uint32_t) rnd(0x40000);
            if (dbase + (uint32_t) (y0 + 1) * dstr + 6144 > VRAM_BYTES) { c--; continue; }
            s3d_reg(0xa8f4, rng() & 0xffffff);
            s3d_reg(0xa8d8, dbase);
            s3d_reg(0xa8e4, dstr << 16 | 8);
            s3d_reg(0xa96c, e0 << 16 | e1);
            s3d_reg(0xa970, (uint32_t) ldx);
            s3d_reg(0xa974, (uint32_t) xs);
            s3d_reg(0xa978, (uint32_t) y0);
            uint32_t cmd = base_cmd | 3u << 27;
            uint32_t lycnt = (dir ? 0x80000000u : 0) | (uint32_t) cnt;
            if (chance(0.03)) lycnt &= 0x80000000u;    // no scan lines
            if (ae) {
                s3d_reg(0xa900, cmd);
                s3d_reg(0xa97c, lycnt);
            } else {
                s3d_reg(0xa97c, lycnt);
                s3d_reg(0xa900, cmd);
            }
            counts[4]++;
        } else {
            // Polygon (trapezoid), drawn from PYSTART up. Edges may carry
            // over from the polygon before when they stay in range.
            int cnt = 1 + (int) rnd(chance(0.2) ? 300 : 40);
            // Edges stay at X 1-2046: 86Box's span loop never ends for a
            // span ending at 2047 going right or at 0 going left.
            auto in_range = [&](int64_t e, int64_t de) {
                int64_t end = e + de * (cnt - 1), lo = (int64_t) 1 << 20, hi = (int64_t) 2047 << 20;
                return e >= lo && e < hi && end >= lo && end < hi;
            };
            int64_t pl = (int64_t) (1 + rnd(2046)) << 20 | (int64_t) rnd(1 << 20);
            int64_t pr = (int64_t) (1 + rnd(2046)) << 20 | (int64_t) rnd(1 << 20);
            int64_t dl = (int64_t) rnd(1u << 24) - (1 << 23), dr = (int64_t) rnd(1u << 24) - (1 << 23);
            if (chance(0.2)) dl = 0;
            bool rl = !poly.valid || chance(0.6) || !in_range(poly.l, dl);
            bool rr = !poly.valid || chance(0.6) || !in_range(poly.r, dr);
            if ((rl && !in_range(pl, dl)) || (rr && !in_range(pr, dr))) { c--; continue; }
            // PYSTART wraps at 2048 in both; all 2048 rows fit in memory.
            uint32_t dstr = chance(0.15) ? random_stride() : 8 * (1 + (uint32_t) rnd(200));
            if (dstr > 1600) dstr = 1600;
            uint32_t dbase = 0x4000 + 8 * (uint32_t) rnd((VRAM_BYTES - 0x4000 - 2048 * dstr - 6144) / 8);
            s3d_reg(0xacf4, rng() & 0xffffff);
            s3d_reg(0xacd8, dbase);
            s3d_reg(0xace4, dstr << 16 | 8);
            s3d_reg(0xad68, (uint32_t) dr);
            s3d_reg(0xad6c, (uint32_t) pr);
            s3d_reg(0xad70, (uint32_t) dl);
            s3d_reg(0xad74, (uint32_t) pl);
            // PYSTART carries over from the polygon before at times.
            // Sometimes low enough that Y wraps from 0 to 2047.
            if (!poly.valid || chance(0.7)) s3d_reg(0xad78, chance(0.15) ? rnd(cnt) : rnd(2048));
            uint32_t cmd = base_cmd | 5u << 27;
            uint32_t pycnt = (rl ? 1u << 29 : 0) | (rr ? 1u << 28 : 0) | (uint32_t) cnt;
            if (ae) {
                s3d_reg(0xad00, cmd);
                s3d_reg(0xad7c, pycnt);
            } else {
                s3d_reg(0xad7c, pycnt);
                s3d_reg(0xad00, cmd);
            }
            int64_t l = rl ? pl : poly.l, r = rr ? pr : poly.r;
            poly = {true, l + dl * cnt, r + dr * cnt};
            counts[5]++;
        }
        // Several commands queue behind each other before the check.
        if (++batch >= 1 + (int) rnd(4) || c == commands - 1) {
            batch = 0;
            uint32_t status = mmio_addr(0x8504);
            if (chance(0.04)) {
                // Reset the engine (MM8504 bits 15-14 = 10b, then 01b),
                // in the middle of a command. Queued S3d writes are lost and
                // reads still due are dropped. Once MM8504 reads idle, every
                // write has reached memory: the reference takes the core's
                // video memory, and the next commands, started at once, must
                // match again.
                // Aim for a moment with reads in flight.
                for (int k = 0; k < 20000 && !tb->top->rootp->virge__DOT__s2d__DOT__reads_out; k++) tb->tick();
                tb->run((int) rnd(8));
                tb->access(SPACE_MEMORY, status, 0x2, true, 0x8000);
                tb->run((int) rnd(64));
                tb->access(SPACE_MEMORY, status, 0x2, true, 0x4000);
                s3d_reg(0xa500, 0x78000000);
                // A polygon cut short leaves PYSTART where it stopped.
                s3d_reg(0xad78, rnd(2048));
                prev_ae = false;
                poly.valid = false;
                wait_engine();
                std::memcpy(ref_vram(), tb->ddr.mem.data(), VRAM_BYTES);
                resets++;
                tb->access(SPACE_MEMORY, status, 0x1, true, 0x02);
                continue;
            }
            wait_engine();
            // MM8504 bit 1: an S3d command finished (cleared by writing 1).
            uint32_t st = mem_read_core(status, 4);
            CHECK(st & 0x02, "MM8504 %08x: S3d done not set after command %d", st, c);
            tb->access(SPACE_MEMORY, status, 0x1, true, 0x02);
            CHECK(!(mem_read_core(status, 4) & 0x02), "MM8504 bit 1 does not clear");
            char what[32];
            std::snprintf(what, sizeof what, "command %d", c);
            int bad = vram_mismatches(what);
            CHECK(bad == 0, "after command %d (kind %d): %d bytes differ", c, kind, bad);
            if (bad) break;
            // PYSTART is left one above the last scan line drawn.
            uint32_t core = mem_read_core(mmio_addr(0xad78), 4), ref;
            ref_mem_read(mmio_addr(0xad78), 4, &ref);
            CHECK(core == (ref & 0x7ff), "PYSTART core %x reference %x", core, ref);
        }
    }
    std::printf("  %d screen BitBLTs, %d mono and %d colour image transfers, %d rectangles, %d lines, %d polygons, "
                "%d engine resets\n", counts[0], counts[1], counts[2], counts[3], counts[4], counts[5], resets);
}

// The S3d FIFO: the free slots MM8504 shows at every level, a reset at any
// level, and thousands of queued writes that must arrive in order.
void test_queue(int rounds) {
    enable_card();
    open_locks();
    preload_vram();
    uint32_t status = mmio_addr(0x8504);
    s3d_reg(0xa500, 0x78000000);
    wait_engine();
    auto levels = [&]() { return (mem_read_core(status, 4) >> 8) & 0x3f; };
    // An image transfer. The writes only go to the core where the queue is
    // thrown away again.
    auto start_transfer = [&](bool reference, uint32_t base, int w, int h) {
        auto reg = [&](uint32_t off, uint32_t v) { if (reference) s3d_reg(off, v); else mem_write(mmio_addr(off), 4, v, false); };
        reg(0xa4d8, base);
        reg(0xa4e4, 1024u << 16 | 1024);
        reg(0xa504, (uint32_t) (w - 1) << 16 | (uint32_t) h);
        reg(0xa50c, 0);
        reg(0xa500, 0xccu << 17 | 3u << 25 | 0x80 | 0x20 | 2u << 10);   // 8 bpp, dword aligned
    };
    // A transfer without its data holds the register writes behind it, so
    // the level is known.
    for (int target : {1, 2, 14, 15, 16, 17, 18, 31, 33, S3D_ENTRIES - 16, S3D_ENTRIES - 15, S3D_ENTRIES - 1, S3D_ENTRIES}) {
        if (target < 1 || target > S3D_ENTRIES) continue;
        start_transfer(false, 0x100000, 64, 64);
        for (int i = 0; i < 2000 && levels() != 0x10; i++) {}
        CHECK(levels() == 0x10, "waiting for image data, FIFO empty: %02x", levels());
        for (int n = 1; n <= target; n++) {
            mem_write(mmio_addr(0xa4f0), 4, n, false);
            if (n > 40 && n < S3D_ENTRIES - 40 && !chance(0.02)) continue;
            uint32_t want = (uint32_t) std::min(S3D_ENTRIES - n, 15);
            CHECK(levels() == want, "%d writes queued: %02x expected %02x", n, levels(), want);
        }
        tb->run((int) rnd(4));
        tb->access(SPACE_MEMORY, status, 0x2, true, 0x8000);
        tb->access(SPACE_MEMORY, status, 0x2, true, 0x4000);
        // The first write after the reset is the only one to arrive.
        s3d_reg(0xa4f0, 0x5a5a00u + (uint32_t) target);
        s3d_reg(0xa500, 0x78000000);
        wait_engine();
        uint32_t c = mem_read_core(mmio_addr(0xa4f0), 4);
        CHECK(c == 0x5a5a00u + (uint32_t) target, "after a reset with %d queued: %06x", target, c);
    }
    std::memcpy(ref_vram(), tb->ddr.mem.data(), VRAM_BYTES);
    // A reset while entries move from the block RAM to the short FIFO.
    for (int i = 0; i < 40; i++) {
        start_transfer(false, 0x100000, 1024, 64);
        for (int n = 0; n < 64; n++) mem_write(mmio_addr(4 * n), 4, n, false);
        tb->run((int) rnd(40));
        tb->access(SPACE_MEMORY, status, 0x2, true, 0x8000);
        tb->access(SPACE_MEMORY, status, 0x2, true, 0x4000);
        s3d_reg(0xa500, 0x78000000);
        wait_engine();
        CHECK(levels() == 0x30, "idle after a reset: %02x", levels());
    }
    std::memcpy(ref_vram(), tb->ddr.mem.data(), VRAM_BYTES);
    // Writes that end just as the engine catches up with them: once MM8504
    // says idle, the last one has arrived.
    for (int i = 0; i < 400; i++) {
        s3d_reg(0xa4d8, 0x200000);
        s3d_reg(0xa4e4, 1024u << 16 | 1024);
        s3d_reg(0xa504, (uint32_t) rnd(256) << 16 | (1 + (uint32_t) rnd(2)));
        s3d_reg(0xa50c, 0);
        s3d_reg(0xa500, 0xf0u << 17 | 2u << 27 | 3u << 25 | 0x100 | 0x20);
        uint32_t v = 0;
        // One write every one to three clocks; the engine takes one a clock.
        int gap = (int) rnd(3);
        for (int n = 1 + (int) rnd(120); n > 0; n--) {
            s3d_reg(0xa4f0, v = rng() & 0xffffff);
            tb->run(n > 1 ? gap : 0);
        }
        uint32_t level = levels();
        for (int k = 0; k < 100000 && !(level & 0x20); k++) level = levels();
        CHECK(level == 0x30, "idle with writes queued: %02x", level);
        uint32_t c = mem_read_core(mmio_addr(0xa4f0), 4);
        CHECK(c == v, "idle before the last write arrived: %06x expected %06x", c, v);
    }
    // A fill keeps the engine busy while transfers with random data pile up
    // behind it, past a full queue. Pauses let the queue run low.
    int most = 0;
    for (int round = 0; round < rounds; round++) {
        s3d_reg(0xa4f4, rng() & 0xffffff);
        s3d_reg(0xa4d8, 0x200000);
        s3d_reg(0xa4e4, 1024u << 16 | 1024);
        s3d_reg(0xa504, 1023u << 16 | (1 + (uint32_t) rnd(2000)));
        s3d_reg(0xa50c, 0);
        s3d_reg(0xa500, 0xf0u << 17 | 2u << 27 | 3u << 25 | 0x100 | 0x20);
        int written = 0, pause = 0;
        for (int t = 0, transfers = 1 + (int) rnd(12); t < transfers; t++) {
            int w = 1 + (int) rnd(1024), h = 1 + (int) rnd(16);
            for (int k = (int) rnd(20); k > 0; k--) s3d_reg(0xa100 + 4 * (uint32_t) rnd(48), rng());
            start_transfer(true, 0x40000 + 0x8000 * (uint32_t) rnd(40), w, h);
            if (chance(0.3)) pause = chance(0.5) ? 0 : 1 + (int) rnd(12);
            for (int k = 0, n = image_dwords(w, h, 1, false, 2, 0); k < n; k++, written++) {
                mem_write(mmio_addr(4 * (uint32_t) (k & 0x1fff)), 4, rng());
                if (pause) tb->run((int) rnd(pause));
                if (chance(0.01)) {
                    tb->run((int) rnd(64));
                    CHECK(!(levels() & 0x20) || (levels() & 0x10), "idle with writes queued: %02x", levels());
                }
            }
        }
        most = std::max(most, written);
        wait_engine();
        char what[32];
        std::snprintf(what, sizeof what, "queue round %d", round);
        int bad = vram_mismatches(what);
        CHECK(bad == 0, "queue round %d: %d bytes differ", round, bad);
        if (bad) break;
        for (int i = 0; i < 48; i++) {
            uint32_t c = mem_read_core(mmio_addr(0xa100 + 4 * i), 4), want = s3d.read(0xa100 + 4 * i);
            CHECK(c == want, "pattern %d: %08x expected %08x", i, c, want);
        }
    }
    std::printf("  %d entries, up to %d image writes in a round\n", S3D_ENTRIES, most);
}

// ------------------------------------------------------------- command DMA
// A driver's side of the ring: blocks go into system memory, the reference
// gets the writes they stand for.
struct Ring {
    uint32_t base = 0, size = 4096, wp = 0, published = 0, seen = 0;    // seen: the read pointer as last read
    uint32_t space() const { return size - 4 - ((wp - seen) & (size - 1)); }

    void window() {
        tb->sys.ring = base;
        tb->sys.size = size;
        tb->sys.first = seen;
        tb->sys.length = (published - seen) & (size - 1);
    }
    uint32_t read_pointer() {
        uint32_t p = mem_read_core(mmio_addr(0x8598), 4);
        CHECK(((p - seen) & (size - 1)) <= ((published - seen) & (size - 1)) && !(p & ~(size - 4)),
              "read pointer %x, was %x, write pointer %x", p, seen, published);
        seen = p;
        window();
        return p;
    }
    void setup(uint32_t at, bool big, uint32_t pointer) {
        base = at;
        size = big ? 0x10000 : 0x1000;
        wp = published = seen = pointer & (size - 4);
        window();
        mem_write(mmio_addr(0x8590), 4, base | (big ? 2 : 0) | (rng() & (big ? 0xfffd : 0xffd)), false);
        mem_write(mmio_addr(0x8598), 4, wp, false);
        mem_write(mmio_addr(0x8594), 4, wp | (chance(0.5) ? 0x10000 : 0), false);
        if (at < 224u << 20) for (uint32_t i = 0; i < size; i += 4) tb->sys.write(base + i, rng());
    }
    void enable(bool on) { mem_write(mmio_addr(0x859c), 4, on, false); }
    void publish() {
        published = wp;
        window();
        mem_write(mmio_addr(0x8594), 4, wp | 0x10000, false);
    }
    void put(uint32_t v) {
        if (space() == 0) {
            if (published != wp) publish();
            uint64_t limit = tb->cycle + 2'000'000;
            for (uint32_t want = 4 * (1 + (uint32_t) rnd(size / 8)); space() < want;) {
                read_pointer();
                if (tb->cycle > limit) { std::fprintf(stderr, "read pointer stuck at %x\n", seen); dump_engine(); }
            }
        }
        tb->sys.write(base + wp, v);
        wp = (wp + 4) & (size - 4);
        if (chance(0.002)) publish();
    }
    // Registers or image data, in blocks cut at random.
    void block(bool image, uint32_t off, const std::vector<uint32_t> &data, bool reference = true) {
        for (size_t i = 0; i < data.size();) {
            size_t n = chance(0.7) ? data.size() - i : 1 + rnd(data.size() - i);
            if (chance(0.05)) put((uint32_t) rng() << 16);              // an empty block
            put((image ? 0x8000'0000u | (uint32_t) rnd(0x8000) << 16 : (off >> 2) << 16) |
                (chance(0.5) ? 0x4000'0000u : 0) | (uint32_t) n);
            for (size_t k = 0; k < n; k++, i++, off += 4) {
                put(data[i]);
                if (!reference) continue;
                if (image) ref_mem_write(mmio_addr(4 * (uint32_t) (i & 0x1fff)), 4, data[i]);
                else {
                    ref_mem_write(mmio_addr(off), 4, data[i]);
                    s3d.write(off, 0xf, data[i]);
                }
            }
        }
    }
    void reg(uint32_t off, uint32_t v) { block(false, off, {v}); }
    void drain() {
        if (published != wp) publish();
        wait_engine();
        CHECK(read_pointer() == wp, "idle with the read pointer at %x, write pointer %x", seen, wp);
    }
};

void test_dma(int rounds) {
    enable_card();
    open_locks();
    preload_vram();
    uint32_t status = mmio_addr(0x8504);
    s3d_reg(0xa500, 0x78000000);
    wait_engine();
    auto random_base = [&](bool big) {
        uint32_t at = (uint32_t) rnd((224u << 20) / 0x1000) * 0x1000;
        if (big) at &= ~0xffffu;
        return at;
    };
    auto pattern = [&] {
        std::vector<uint32_t> v(48);
        for (auto &x : v) x = (uint32_t) rng();
        return v;
    };
    auto check_registers = [&](const char *what) {
        for (int i = 0; i < 48; i++) {
            uint32_t c = mem_read_core(mmio_addr(0xa100 + 4 * i), 4), want = s3d.read(0xa100 + 4 * i);
            CHECK(c == want, "%s: pattern %d is %08x, expected %08x", what, i, c, want);
        }
    };
    Ring ring;

    // Without the PCI bus master bit nothing moves, and nothing is busy.
    ring.setup(random_base(false), false, 0x40);
    ring.enable(true);
    ring.block(false, 0xa100, pattern());
    ring.publish();
    tb->run(3000);
    CHECK(tb->sys.reads == 0 && tb->sys.syncs == 0, "memory read without bus mastering");
    CHECK(ring.read_pointer() == 0x40, "read pointer moved without bus mastering");
    CHECK((mem_read_core(mmio_addr(0x8594), 4) >> 16 & 1) == 1, "update bit lost");
    cfg_write(0x04, 0x07);
    // Now it runs, and the done bit raises the interrupt.
    set_cr(0x32, 0x10);
    ring.drain();
    check_registers("bus mastering enabled");
    CHECK(mem_read_core(status, 4) & 0x20, "command DMA done not set: %08x", mem_read_core(status, 4));
    CHECK((mem_read_core(mmio_addr(0x8594), 4) >> 16 & 1) == 0, "update bit still set");
    CHECK(!tb->top->irq, "interrupt while disabled");
    mem_write(status, 4, 0x1000, false);
    tb->run(4);
    CHECK(tb->top->irq, "no command DMA interrupt");
    mem_write(status, 4, 0x1000 | 0x20, false);
    tb->run(4);
    CHECK(!tb->top->irq && !(mem_read_core(status, 4) & 0x20), "command DMA done not cleared");
    // It comes with the last doubleword, not before.
    tb->sys.leak = 0;
    ring.block(false, 0xa100, pattern());
    CHECK(!tb->top->irq, "interrupt before the update");
    ring.publish();
    for (int i = 0; i < 100000 && !tb->top->irq; i++) tb->tick();
    CHECK(tb->top->irq && ring.read_pointer() == ring.wp, "interrupt with the read pointer at %x of %x", ring.seen, ring.wp);
    mem_write(status, 4, 0x7f, false);
    set_cr(0x32, 0x00);
    // The write pointer only counts with its update bit.
    ring.block(false, 0xa100, pattern());
    uint32_t before = ring.published;
    mem_write(mmio_addr(0x8594), 4, ring.wp, false);
    tb->run(2000);
    CHECK(ring.read_pointer() == before, "write pointer taken without its update bit");
    ring.drain();
    check_registers("update bit");
    // Blocks to other offsets with the same low bits go nowhere.
    for (uint32_t off : {0x8100u, 0x9100u, 0xc100u, 0xf100u}) ring.block(false, off, pattern(), false);
    ring.drain();
    check_registers("offsets outside the S3d windows");
    // A new read pointer or base ends a block that waits for more.
    for (int again = 0; again < 4; again++) {
        ring.put(0xa100u >> 2 << 16 | 200);
        ring.drain();
        if (again & 1) mem_write(mmio_addr(0x8598), 4, ring.wp, false);
        else mem_write(mmio_addr(0x8590), 4, ring.base, false);
        ring.block(false, 0xa100, pattern());
        ring.drain();
        check_registers("partial block dropped");
    }
    tb->sys.leak = 0.02;

    // A ring outside of memory: nothing is read and the engine is idle.
    ring.enable(false);
    tb->sys.fault = true;
    ring.setup(0xe0000000, false, 0);
    ring.enable(true);
    ring.wp = 0x80;
    ring.publish();
    uint64_t reads = tb->sys.reads;
    tb->run(3000);
    CHECK(tb->sys.reads == reads && ring.read_pointer() == 0, "read from a ring outside of memory");
    CHECK((mem_read_core(status, 4) >> 8 & 0x3f) == 0x30, "busy with a ring outside of memory");
    tb->sys.fault = false;

    // 2D commands and image data, in rings of both sizes that wrap.
    uint64_t words = 0;
    for (int round = 0; round < rounds; round++) {
        ring.enable(false);
        ring.setup(random_base(round & 1), round & 1, (uint32_t) rnd(0x10000));
        if (chance(0.3)) ring.enable(false);
        ring.enable(true);
        bool transfers = chance(0.7);
        for (int t = 0, commands = 1 + (int) rnd(12); t < commands; t++) {
            auto data = pattern();
            int from = (int) rnd(48);
            ring.block(false, 0xa100 + 4 * from, {data.begin() + from, data.end()});
            // Writes to other offsets go nowhere.
            if (chance(0.2)) ring.block(false, chance(0.5) ? 0x8504 : 0xff20, {0x8000, 0, 0x8000}, false);
            ring.reg(0xa4d8, 0x40000 + 0x8000 * (uint32_t) rnd(40));
            ring.reg(0xa4e4, 1024u << 16 | 1024);
            int w = 1 + (int) rnd(1024), h = 1 + (int) rnd(16);
            if (transfers && chance(0.7)) {
                ring.block(false, 0xa504, {(uint32_t) (w - 1) << 16 | (uint32_t) h, 0, 0});
                ring.reg(0xa500, 0xccu << 17 | 3u << 25 | 0x80 | 0x20 | 2u << 10);
                std::vector<uint32_t> image(image_dwords(w, h, 1, false, 2, 0));
                for (auto &x : image) x = (uint32_t) rng();
                ring.block(true, 0, image);
                words += image.size();
            } else {
                ring.reg(0xa4f4, (uint32_t) rng() & 0xffffff);
                ring.block(false, 0xa504, {(uint32_t) (w - 1) << 16 | (uint32_t) h, 0, 0});
                ring.reg(0xa500, 0xf0u << 17 | 2u << 27 | 3u << 25 | 0x100 | 0x20);
                // The CPU's own writes come between the DMA's.
                if (!transfers) for (int k = (int) rnd(20); k > 0; k--) s3d_reg(0xad00 + 4 * (uint32_t) (26 + rnd(3)), rng());
            }
            if (chance(0.5)) ring.publish();
            if (chance(0.3)) tb->run((int) rnd(500));
            // A pause loses nothing.
            if (chance(0.3)) {
                ring.enable(false);
                tb->run(4 + (int) rnd(chance(0.5) ? 4 : 600));
                uint32_t p = ring.read_pointer();
                tb->run((int) rnd(600));
                CHECK(ring.read_pointer() == p, "read pointer moved while disabled");
                ring.enable(true);
            }
            if (chance(0.5) && (mem_read_core(status, 4) & 0x2000))
                CHECK(ring.read_pointer() == ring.published, "idle with the read pointer at %x of %x", ring.seen, ring.published);
        }
        ring.drain();
        char what[32];
        std::snprintf(what, sizeof what, "dma round %d", round);
        int bad = vram_mismatches(what);
        CHECK(bad == 0, "%s: %d bytes differ", what, bad);
        check_registers(what);
        if (bad || failures) break;
            }

    // Software throws a ring away while it is read, and starts another. Only
    // registers are in the first one, and the second sets all of them.
    for (int i = 0; i < 300 && !failures; i++) {
        ring.enable(false);
        bool big = chance(0.5);
        ring.setup(random_base(big), big, (uint32_t) rnd(0x10000));
        ring.enable(true);
        for (int k = 1 + (int) rnd(4); k > 0; k--) ring.block(false, 0xa100, pattern(), false);
        ring.publish();
        tb->run((int) rnd(chance(0.5) ? 60 : 1000));
        ring.enable(false);
        // The old ring's reads may still be on their way to the memory port.
        tb->sys.any = true;
        Ring old = ring;
        big = chance(0.5);
        ring.setup(chance(0.5) ? random_base(big) : big ? old.base & ~0xffffu : old.base, big, (uint32_t) rnd(0x10000));
        ring.enable(true);
        ring.block(false, 0xa100, pattern());
        ring.drain();
        tb->sys.any = false;
        check_registers("restart");
    }

    // An engine reset drops what arrives meanwhile; the ring runs on.
    for (int i = 0; i < 40 && !failures; i++) {
        for (int k = 0; k < 3; k++) ring.block(false, 0xa100, pattern(), false);
        ring.publish();
        tb->run((int) rnd(100));
        mem_write(status, 4, 0x8000, false);
        for (uint64_t end = tb->cycle + 100000; ring.read_pointer() != ring.wp && tb->cycle < end;) {}
        CHECK(ring.seen == ring.wp, "the ring stopped in an engine reset");
        tb->run(20);
        mem_write(status, 4, 0x4000, false);
        ring.block(false, 0xa100, pattern());
        ring.drain();
        check_registers("engine reset");
    }
    std::printf("  %llu image doublewords, %llu lines read, %llu syncs\n", (unsigned long long) words,
                (unsigned long long) tb->sys.reads, (unsigned long long) tb->sys.syncs);
}

// The CPU's linear path to video memory under random traffic, with S3d and
// register traffic on the other paths.
// ------------------------------------------------------------ 3D engine
// Random 3D commands against the databook model (virge_s3d_model.c), all
// of video memory compared whenever the engine has gone idle. Triangles
// come set up from vertices as a driver does, or as raw register values;
// lines as the 2D test draws them, with colour and Z.
//
// Destination rows stay in the low 2 MiB and Z rows in the high 2 MiB, so
// a scan line's Z words never share bytes with its own pixels (MUX
// buffering keeps Z in the destination, at 16 bpp as 15.4.7 requires).
// Rows do not wrap at the end of memory.

// A plane through three vertices as registers: the start at vertex 0, the
// X delta in the drawing direction, the Y delta along edge 02 one scan
// line up.
struct Plane { double a, dx, dy; };
Plane plane3(const double *x, const double *y, const double *a, bool ltr) {
    double det = (x[1] - x[0]) * (y[2] - y[0]) - (x[2] - x[0]) * (y[1] - y[0]);
    double ddx = ((a[1] - a[0]) * (y[2] - y[0]) - (a[2] - a[0]) * (y[1] - y[0])) / det;
    double ddy = ((x[1] - x[0]) * (a[2] - a[0]) - (x[2] - x[0]) * (a[1] - a[0])) / det;
    double slope02 = (x[2] - x[0]) / (y[0] - y[2]);
    return {a[0], ltr ? ddx : -ddx, ddx * slope02 - ddy};
}
uint32_t fixed(double v, int frac) {
    double f = std::ldexp(v, frac);
    return std::isfinite(f) && std::fabs(f) < 9e18 ? (uint32_t) (int64_t) std::llround(f) : 0;
}

// A Gouraud triangle's registers (B53Ch-B57Ch) from three vertices,
// vertex 0 at the bottom (y[0] >= y[1] > y[2]); colours 0 blue, 1 green,
// 2 red, 3 alpha.
std::vector<std::pair<uint32_t, uint32_t>> vertex_triangle(const double *x, const double *y, const double col[4][3],
                                                         const double *z) {
    double x02_at_1 = x[0] + (x[2] - x[0]) * (y[0] - y[1]) / (y[0] - y[2]);
    bool ltr = x02_at_1 < x[1];
    Plane pc[4], pz = plane3(x, y, z, ltr);
    for (int k = 0; k < 4; k++) pc[k] = plane3(x, y, col[k], ltr);
    auto pair = [&](double hi, double lo) { return fixed(hi, 7) << 16 | (fixed(lo, 7) & 0xffff); };
    return {
        {0x53c, pair(pc[1].dx, pc[0].dx)},
        {0x540, pair(pc[3].dx, pc[2].dx)},
        {0x544, pair(pc[1].dy, pc[0].dy)},
        {0x548, pair(pc[3].dy, pc[2].dy)},
        {0x54c, pair(pc[1].a, pc[0].a)},
        {0x550, pair(pc[3].a, pc[2].a)},
        {0x554, fixed(pz.dx, 15)},
        {0x558, fixed(pz.dy, 15)},
        {0x55c, fixed(pz.a, 15)},
        {0x560, y[1] > y[2] ? fixed((x[2] - x[1]) / (y[1] - y[2]), 20) : 0u},
        {0x564, fixed(x[1], 20)},
        {0x568, y[0] > y[1] ? fixed((x[1] - x[0]) / (y[0] - y[1]), 20) : 0u},
        {0x56c, fixed(x[0], 20)},
        {0x570, fixed((x[2] - x[0]) / (y[0] - y[2]), 20)},
        {0x574, fixed(x[0], 20)},
        {0x578, (uint32_t) y[0]},
        {0x57c, (ltr ? 0x80000000u : 0) | (uint32_t) (y[0] - y[1]) << 16 | (uint32_t) (y[1] - y[2])},
    };
}

// Rows base + y * stride for y in [y_lo, y_hi], X anywhere in 12 bits
// signed, inside [lo, hi).
bool rows_fit(uint32_t base, uint32_t stride, int y_lo, int y_hi, int bytes, uint32_t lo, uint32_t hi) {
    int64_t first = (int64_t) base + (int64_t) y_lo * stride - 2049 * bytes;
    int64_t last = (int64_t) base + (int64_t) y_hi * stride + 2049 * bytes;
    return y_lo >= 0 && first >= lo && last < hi;
}

// Textures live in the top 512 KiB, which the 3D unit never draws into
// (its texture cache does not see the unit's own writes in order).
constexpr uint32_t TEX_LO = 0x380000;
struct TexSetup {
    int fmt, filter, s, wrap, bmode, fog;
    uint32_t base, fstride, bdr, c0, c1, tbu, tbv;
};
int tex_bytes(int fmt) { static const int b[8] = {4, 2, 2, 1, 1, 1, 1, 2}; return b[fmt]; }
TexSetup random_tex() {
    TexSetup t = {};
    t.fmt = (int) rnd(8);
    t.filter = (int) rnd(8);
    int bytes = tex_bytes(t.fmt);
    uint32_t extent;
    for (;;) {
        t.s = (int) rnd(chance(0.3) ? 4 : 10);
        t.fstride = 8 * (1 + (uint32_t) rnd(chance(0.5) ? 32 : 511));
        if (t.filter & 4)
            extent = ((1u << t.s) - 1) * t.fstride + (bytes << t.s);
        else
            extent = (uint32_t) bytes * ((1u << (2 * t.s + 2)) - 1) / 3;
        if (extent <= VRAM_BYTES - TEX_LO) break;
    }
    t.base = TEX_LO + 8 * (uint32_t) rnd((VRAM_BYTES - TEX_LO - extent) / 8 + 1);
    t.wrap = chance(0.6);
    t.bmode = (int) rnd(4);
    t.fog = chance(0.3);
    t.bdr = rng() & 0xffffff;
    t.c0 = rng() & 0xffffff;
    t.c1 = rng() & 0xffffff;
    t.tbu = chance(0.5) ? 0 : rng() & 0xfffff;
    t.tbv = chance(0.5) ? 0 : rng() & 0xfffff;
    return t;
}
uint32_t tex_cmd(const TexSetup &t) {
    return (uint32_t) t.wrap << 26 | (uint32_t) t.fog << 17 | (uint32_t) t.bmode << 15 | (uint32_t) t.filter << 12 |
           (uint32_t) t.s << 8 | (uint32_t) t.fmt << 5;
}
void write_tex(uint32_t blk, const TexSetup &t, uint32_t dstr) {
    s3d_reg(blk + 0xe4, dstr << 16 | t.fstride);
    s3d_reg(blk + 0xec, t.base);
    s3d_reg(blk + 0xf0, t.bdr);
    s3d_reg(blk + 0xf8, t.c0);
    s3d_reg(blk + 0xfc, t.c1);
    s3d_reg(0xb504, t.tbv);
    s3d_reg(0xb508, t.tbu);
}
// A textured triangle's U, V, W and D registers (B50Ch-B538h) from per
// vertex texture coordinates (1.0 = the whole texture), W and D. With
// perspective the hardware divides U and V by W (U * 2^46 / W >> (8 + s)),
// so they are given premultiplied.
std::vector<std::pair<uint32_t, uint32_t>> texture_planes(const double *x, const double *y, const double *tu,
                                                          const double *tv, const double *w, const double *d,
                                                          bool persp, int s) {
    double x02_at_1 = x[0] + (x[2] - x[0]) * (y[0] - y[1]) / (y[0] - y[2]);
    bool ltr = x02_at_1 < x[1];
    double u[3], v[3];
    for (int i = 0; i < 3; i++) {
        double k = persp ? (w[i] > 0 ? w[i] : 1 << 20) / std::ldexp(1.0, 38 - s) : 1.0;
        u[i] = std::ldexp(tu[i], 27) * k;
        v[i] = std::ldexp(tv[i], 27) * k;
    }
    Plane pu = plane3(x, y, u, ltr), pv = plane3(x, y, v, ltr), pw = plane3(x, y, w, ltr), pd = plane3(x, y, d, ltr);
    return {
        {0x50c, fixed(pw.dx, 0)}, {0x510, fixed(pw.dy, 0)}, {0x514, fixed(pw.a, 0)},
        {0x518, fixed(pd.dx, 0)}, {0x51c, fixed(pv.dx, 0)}, {0x520, fixed(pu.dx, 0)},
        {0x524, fixed(pd.dy, 0)}, {0x528, fixed(pv.dy, 0)}, {0x52c, fixed(pu.dy, 0)},
        {0x530, fixed(pd.a, 0)}, {0x534, fixed(pv.a, 0)}, {0x538, fixed(pu.a, 0)},
    };
}

// Every Z word and destination pixel the 3D unit reads must hold what the
// pixels before it, in drawing order, wrote there: the caches, forwarding
// and interlocks are checked at each read, not only by what memory ends up
// holding. Pixels are numbered as they pass P1 (Z) and B1 (destination),
// which take them in the same order; each written byte keeps its writes by
// pixel number, and a read sees the newest write by an earlier pixel, or
// memory as it was before the first. The history clears whenever the unit
// is idle (nothing else writes memory while it is busy).
struct Reads3d {
    struct Byte {
        uint8_t base;
        std::vector<std::pair<uint64_t, uint8_t>> w;
    };
    std::unordered_map<uint32_t, Byte> hist;
    uint64_t front = 0, back = 0, out = 0, p2 = 0;   // pixel numbers
    uint64_t checked = 0, stale = 0;
    template <typename W> static uint32_t bits(const W &w, int lsb, int n) {
        uint32_t v = 0;
        for (int i = 0; i < n; i++) v |= ((w[(lsb + i) / 32] >> ((lsb + i) % 32)) & 1u) << i;
        return v;
    }
    void write(uint32_t a, uint8_t v, uint64_t n) {
        a &= VRAM_BYTES - 1;
        auto it = hist.find(a);
        if (it == hist.end()) it = hist.emplace(a, Byte{tb->ddr.mem[a], {}}).first;
        it->second.w.push_back({n, v});
    }
    uint8_t expect(uint32_t a, uint64_t n) {
        a &= VRAM_BYTES - 1;
        auto it = hist.find(a);
        if (it == hist.end()) return tb->ddr.mem[a];
        uint8_t v = it->second.base;
        uint64_t best = 0;
        bool any = false;
        for (auto [k, b] : it->second.w)
            if (k < n && (!any || k >= best)) { best = k; v = b; any = true; }
        return v;
    }
    void check(const char *what, uint32_t a, int bytes, uint32_t got, uint64_t n) {
        checked++;
        for (int k = 0; k < bytes; k++) {
            uint8_t e = expect(a + k, n), g = (uint8_t) (got >> 8 * k);
            if (e != g) {
                if (++stale <= 5)
                    std::fprintf(stderr, "stale %s read at %06x+%d by pixel %llu at %llu: %02x, not %02x\n", what, a, k,
                                 (unsigned long long) n, (unsigned long long) tb->cycle, g, e);
                return;
            }
        }
    }
    void sample(Vvirge___024root *u) {
#define S3D(x) u->virge__DOT__s3d_unit__DOT__##x
        if (!S3D(busy)) {
            hist.clear();
            return;
        }
        // Writes first: a pixel's read must already see a write made in
        // the same clock by an earlier pixel.
        if (S3D(adv_f) && S3D(p2_valid) && S3D(p2_zw)) {
            uint32_t a = S3D(p2_zaddr) & ~1u;
            write(a, (uint8_t) S3D(p2_zdata), p2);
            write(a + 1, (uint8_t) (S3D(p2_zdata) >> 8), p2);
        }
        if (S3D(adv_b) && S3D(b3_valid)) {
            if (S3D(b3_draw))
                for (int k = 0; k < (int) S3D(b3_bpp); k++)
                    write(S3D(b3_daddr) + k, (uint8_t) (S3D(b3_data) >> 8 * k), out);
            out++;
        }
        // ctx_t from its least significant bit: pixel_d (288 bits), six
        // 13-bit clip and end values, line_dir, hc, is_line, blend,
        // color_write, z_write, z_read.
        if (S3D(adv_f) && S3D(p1_valid)) {
            if (!S3D(p1_mask) && bits(S3D(p1x), 372, 1)) {
                uint32_t a = S3D(p1_zaddr) & ~1u;
                int w = (a >> 1) & 7;
                check("Z", a, 2, (S3D(z_now)[w / 2] >> 16 * (w & 1)) & 0xffff, front);
            }
            p2 = front++;
        }
        // pixel_t from its least significant bit: blend, bpp (2), slot (2),
        // pair (18), last, a, b, g, r, daddr (22), draw.
        if (S3D(adv_b) && S3D(b1_valid)) {
            const auto &b1 = S3D(b1);
            if (bits(b1, 0, 1) && bits(b1, 78, 1))
                check("destination", bits(b1, 56, 22), (int) bits(b1, 1, 2), S3D(dpix), back);
            back++;
        }
#undef S3D
    }
};

// Two of the 3D unit's rules checked where they are decided, since the
// races they guard against seldom change what memory ends up holding:
//   - a cache lookup decides on the set's current entry (the one an
//     earlier lookup in the clock before may just have written);
//   - a span is taken only when its Z reads meet no colour write still on
//     its way, and its blend reads no Z write: from a span taken earlier
//     whose last pixel has not reached the combiner, or held or queued in
//     the combiner. Lines are tracked exactly here; the unit uses ranges.
struct Rules3d {
    struct Span {
        uint32_t z, zn, d, dn;
        bool z_write, color_write;
    };
    std::deque<Span> spans;              // taken, until both ends retire
    uint64_t base = 0, z_done = 0, c_done = 0;   // span numbers
    // Lines with bytes in a combiner (held or queued): entry clock per
    // write, and the lines entering the queue with their clock.
    std::multimap<uint32_t, uint64_t> pend[2];
    std::deque<std::pair<uint32_t, uint64_t>> queue[2];
    uint64_t broken = 0;
    void fail(const char *fmt, uint32_t a, uint32_t b) {
        if (++broken <= 5) {
            std::fprintf(stderr, "3D rule broken at %llu: ", (unsigned long long) tb->cycle);
            std::fprintf(stderr, fmt, a, b);
            std::fprintf(stderr, "\n");
        }
    }
    static bool meets(uint32_t a, uint32_t an, uint32_t l) {
        return ((l - a) & 0x3ffff) < an;
    }
    // Whether a line has a write of kind k (0 Z, 1 colour) on its way.
    bool pending(int k, uint32_t l) {
        for (uint64_t i = std::max(base, k ? c_done : z_done); i < base + spans.size(); i++) {
            const Span &sp = spans[i - base];
            if (k ? sp.color_write && meets(sp.d, sp.dn, l) : sp.z_write && meets(sp.z, sp.zn, l)) return true;
        }
        return pend[k].count(l) != 0;
    }
    template <typename T> void tags(const char *which, T &go, T &vbit, uint32_t ent, uint32_t set,
                                    const VlUnpacked<IData, 1024> &arr, const VlWide<32> &valid) {
        if (!go) return;
        if (ent != arr[set]) fail("%s lookup decided on an old entry of set %03x", which[0], set);
        if (vbit != ((valid[set / 32] >> (set % 32)) & 1)) fail("%s lookup decided on an old valid bit of set %03x", which[0], set);
    }
    void sample(Vvirge___024root *u) {
#define S3D(x) u->virge__DOT__s3d_unit__DOT__##x
        if (!S3D(busy)) {
            spans.clear();
            base = z_done = c_done = 0;
            for (int k = 0; k < 2; k++) { pend[k].clear(); queue[k].clear(); }
            return;
        }
        tags("Z", S3D(z_tags__DOT__go), S3D(z_tags__DOT__b_vbit), S3D(z_tags__DOT__ent), S3D(z_tags__DOT__b_set),
             S3D(z_tags__DOT__tags), S3D(z_tags__DOT__valid));
        tags("D", S3D(d_tags__DOT__go), S3D(d_tags__DOT__b_vbit), S3D(d_tags__DOT__ent), S3D(d_tags__DOT__b_set),
             S3D(d_tags__DOT__tags), S3D(d_tags__DOT__valid));
        bool take = S3D(take_span) && S3D(hd_valid);
        if (take) {
            for (uint32_t i = 0; i < S3D(look_z); i++)
                if (pending(1, (S3D(head_z_line) + i) & 0x3ffff))
                    fail("Z read of line %05x taken before a colour write to it (+%u)", S3D(head_z_line) + i, i);
            if (S3D(hd_blend))
                for (uint32_t i = 0; i < S3D(look_d); i++)
                    if (pending(0, (S3D(head_d_line) + i) & 0x3ffff))
                        fail("blend read of line %05x taken before a Z write to it (+%u)", S3D(head_d_line) + i, i);
        }
        // This clock's events.
        uint64_t now = tb->cycle;
        if (S3D(adv_f) && S3D(p2_valid)) {
            if (S3D(p2_zw)) pend[0].insert({(S3D(p2_zaddr) >> 4) & 0x3ffff, now});
            if (S3D(p2_last)) z_done++;
        }
        if (S3D(adv_b) && S3D(b3_valid)) {
            if (S3D(b3_draw)) {
                uint32_t a = S3D(b3_daddr);
                pend[1].insert({(a >> 4) & 0x3ffff, now});
                if (((a + S3D(b3_bpp) - 1) >> 4) != (a >> 4)) pend[1].insert({((a >> 4) + 1) & 0x3ffff, now});
            }
            if (S3D(b3_last)) c_done++;
        }
        if (S3D(z_line_valid)) queue[0].push_back({S3D(z_line_line), now});
        if (S3D(c_line_valid)) queue[1].push_back({S3D(c_line_line), now});
        for (int k = 0; k < 2; k++)
            if (k ? S3D(cq_pop) : S3D(zq_pop)) {
                if (queue[k].empty()) {
                    fail("%c queue popped empty%c", k ? 'C' : 'Z', ' ');
                    continue;
                }
                auto [l, t] = queue[k].front();
                queue[k].pop_front();
                auto r = pend[k].equal_range(l);
                for (auto it = r.first; it != r.second;)
                    it = it->second <= t ? pend[k].erase(it) : std::next(it);
            }
        if (take)
            spans.push_back({S3D(head_z_line), S3D(look_z), S3D(head_d_line), S3D(look_d), (bool) S3D(hd_z_write),
                             (bool) S3D(hd_color_write)});
        while (!spans.empty() && base < z_done && base < c_done) {
            spans.pop_front();
            base++;
        }
#undef S3D
    }
};

// Cases the 3D unit's caches must get right, counted while the test runs:
// a pixel waiting for the one before to write its Z word or destination
// pixel, a read that takes bytes from the combiner instead of the cache,
// lookups waiting for a set in use or for a write to it, a line taken
// without data that a later span reads, and a cache cleared by a write of
// the other kind.
struct Cover3d {
    uint64_t z_lock = 0, d_lock = 0, z_fwd = 0, d_fwd = 0, in_use = 0, pending = 0, nodata = 0, flush = 0;
    uint64_t cross[2] = {};
    bool was_cross[2] = {};
    uint64_t tag_fwd = 0, held_only = 0, queued_only = 0;
    void sample(Vvirge___024root *r) {
        auto *u = r;
#define S3D(x) u->virge__DOT__s3d_unit__DOT__##x
        bool cz = S3D(hd_valid) && S3D(look_z) && S3D(hazard_z), cd = S3D(hd_valid) && S3D(hd_blend) && S3D(hazard_d);
        {
            auto *zt = &u->virge__DOT__s3d_unit__DOT__z_tags__DOT__b_fwd, *dt = &u->virge__DOT__s3d_unit__DOT__d_tags__DOT__b_fwd;
            tag_fwd += (*zt && u->virge__DOT__s3d_unit__DOT__z_tags__DOT__go) +
                       (*dt && u->virge__DOT__s3d_unit__DOT__d_tags__DOT__go);
        }
        if (S3D(hd_valid) && S3D(look_z)) {
            // Z reads stopped only by a held or a queued colour line.
            bool pd = false, held = false, queued = false;
            for (int k = 0; k < 4; k++)
                if ((S3D(pd_valid) >> k) & 1)
                    pd |= S3D(head_z_line) <= S3D(pd_hi)[k] && S3D(pd_lo)[k] <= (S3D(head_z_hi) & 0x3ffff);
            for (int k = 0; k < 2; k++)
                if ((S3D(c_held_valid) >> k) & 1)
                    held |= S3D(head_z_line) <= S3D(c_held)[k] && S3D(c_held)[k] <= (S3D(head_z_hi) & 0x3ffff);
            if (S3D(c_queued_valid))
                queued = S3D(head_z_line) <= S3D(c_queued_hi) && S3D(c_queued_lo) <= (S3D(head_z_hi) & 0x3ffff);
            held_only += held && !pd;
            queued_only += queued && !pd && !held;
        }
        cross[0] += cz && !was_cross[0];
        cross[1] += cd && !was_cross[1];
        was_cross[0] = cz;
        was_cross[1] = cd;
        z_lock += S3D(p_act) && S3D(adv_f) && S3D(z_lock);
        d_lock += S3D(adv_b) && S3D(d_lock);
        if (S3D(adv_f) && S3D(p1_valid)) {
            int w = (S3D(p1_zaddr) >> 1) & 7;
            z_fwd += S3D(z_now)[w / 2] != S3D(z_q)[w / 2];
        }
        if (S3D(adv_b) && S3D(b1_valid) && (S3D(b1)[0] & 1)) {
            for (int k = 0; k < 4; k++)
                if (S3D(d_even_now)[k] != S3D(d_even_q)[k] || S3D(d_odd_now)[k] != S3D(d_odd_q)[k]) {
                    d_fwd++;
                    break;
                }
        }
        for (int c = 0; c < 2; c++) {
            bool blocked = c ? u->virge__DOT__s3d_unit__DOT__d_tags__DOT__blocked
                             : u->virge__DOT__s3d_unit__DOT__z_tags__DOT__blocked;
            bool used = c ? u->virge__DOT__s3d_unit__DOT__d_tags__DOT__in_use
                          : u->virge__DOT__s3d_unit__DOT__z_tags__DOT__in_use;
            bool go = c ? u->virge__DOT__s3d_unit__DOT__d_tags__DOT__go : u->virge__DOT__s3d_unit__DOT__z_tags__DOT__go;
            bool match = c ? u->virge__DOT__s3d_unit__DOT__d_tags__DOT__match
                           : u->virge__DOT__s3d_unit__DOT__z_tags__DOT__match;
            bool hit = c ? u->virge__DOT__s3d_unit__DOT__d_tags__DOT__hit : u->virge__DOT__s3d_unit__DOT__z_tags__DOT__hit;
            if (blocked && used) in_use++;
            else if (blocked) pending++;
            if (go && match && !hit) nodata++;
        }
        flush += (S3D(z_flush) || S3D(d_flush)) && !S3D(drained) && !S3D(ext_write);
#undef S3D
    }
};

// What the texture unit went through.
struct CoverTex {
    uint64_t fetch = 0, border = 0, q_zero = 0, q_max = 0, second_level = 0, split = 0, lookups[2] = {},
             hits[2] = {}, set_waits[2] = {}, runs = 0, run_lines = 0, long_runs = 0, flushes = 0, read_waits = 0;
    // A texture cache must not hit on a line taken before another client
    // last wrote it (allowing the few clocks a write takes to reach the
    // caches). Lines taken lately, for the test to write.
    std::unordered_map<uint32_t, uint64_t> taken[4], written;
    uint32_t recent[64] = {};
    uint64_t n_recent = 0, ext_writes = 0, stale = 0, stale_checked = 0;
    void track(int k, bool go, bool hit, uint32_t line) {
        if (!go) return;
        if (!hit) {
            taken[k][line] = tb->cycle;
            recent[n_recent++ % 64] = line;
            return;
        }
        auto w = written.find(line);
        auto t = taken[k].find(line);
        if (w == written.end() || t == taken[k].end()) return;
        stale_checked++;
        if (t->second < w->second && tb->cycle > w->second + 8 && ++stale <= 5)
            std::fprintf(stderr, "texture cache %d hit at %llu on line %05x taken at %llu, written at %llu\n", k,
                         (unsigned long long) tb->cycle, line, (unsigned long long) t->second,
                         (unsigned long long) w->second);
    }
    template <class R> void sample(R *r) {
        if (r->virge__DOT__s3d_ext_write) {
            written[r->virge__DOT__snoop_line] = tb->cycle;
            ext_writes++;
        }
#define X(x) r->virge__DOT__s3d_unit__DOT__tex__DOT__##x
        if ((X(a_v) >> 21) & 1) {
            fetch += (X(l_out)[5] >> 1) & 1;    // bit 161
            border += X(l_out)[5] & 1;          // bit 160
        }
        if ((X(a_v) >> 15) & 1) {
            q_zero += X(dv_zero)[15];
            q_max += !X(dv_zero)[15] && X(dv_q)[15] == 0x7fffffff;
        }
        second_level += X(pg_issue) && X(pg_p);
        split += X(r_go) && X(rk);
        read_waits += !X(r_go) && X(rq__DOT__count) != 0;
#define B(k, x) X(g_bank__BRA__##k##__KET____DOT__tag__DOT__##x)
#define C(k)                                                                                                         \
    lookups[k >> 1] += B(k, dec_valid);                                                                              \
    hits[k >> 1] += B(k, dec_valid) && B(k, dec_hit);                                                                \
    set_waits[k >> 1] += B(k, blocked);                                                                              \
    track(k, B(k, dec_valid), B(k, dec_hit), B(k, b_line));
        C(0) C(1) C(2) C(3)
#undef C
#undef B
        flushes += X(t_flush);
#undef X
        if (r->virge__DOT__s3d_unit__DOT__t_run_pop) {
            runs++;
            run_lines += r->virge__DOT__s3d_unit__DOT__t_run_count;
            long_runs += r->virge__DOT__s3d_unit__DOT__t_run_count > 1;
        }
    }
    void print() const {
        std::printf("  texture: %llu pixels read texels, %llu took the border; Q 0 %llu, Q clamped %llu; second "
                    "levels %llu, second groups %llu; lookups %llu/%llu, hits %llu/%llu, set waits %llu/%llu; fill runs "
                    "%llu (%llu lines, %llu longer than one), flushes %llu, read waits %llu\n",
                    (unsigned long long) fetch, (unsigned long long) border, (unsigned long long) q_zero,
                    (unsigned long long) q_max, (unsigned long long) second_level, (unsigned long long) split,
                    (unsigned long long) lookups[0], (unsigned long long) lookups[1], (unsigned long long) hits[0],
                    (unsigned long long) hits[1], (unsigned long long) set_waits[0], (unsigned long long) set_waits[1],
                    (unsigned long long) runs, (unsigned long long) run_lines, (unsigned long long) long_runs,
                    (unsigned long long) flushes, (unsigned long long) read_waits);
        std::printf("  texture caches: %llu writes by other clients, %llu hits on lines written since\n",
                    (unsigned long long) ext_writes, (unsigned long long) stale_checked);
    }
};

// VIRGE_TEXDBG=<destination byte address>: what the texture unit takes
// and gives for that pixel, and every 3D command's registers.
struct TexDbg {
    int window = 0;
    long addr = std::getenv("VIRGE_TEXDBG") ? std::strtol(std::getenv("VIRGE_TEXDBG"), nullptr, 16) : -1;
    template <class R> void sample(R *r) {
        if (addr < 0) return;
#define T(x) r->virge__DOT__s3d_unit__DOT__##x
#define X0(x) r->virge__DOT__s3d_unit__DOT__tex__DOT__##x
        if (T(t_in_valid) && (long) ((T(t_in) >> 24) & 0x3fffff) == addr)
            std::fprintf(stderr, "texdbg %llu in: u %08x v %08x w %08x d %08x rgba %08x pay %012llx\n",
                         (unsigned long long) tb->cycle, T(t_in_u), T(t_in_v), T(t_in_w), T(t_in_d), T(t_in_rgba),
                         (unsigned long long) T(t_in));
        if (T(t_in_valid) && (long) ((T(t_in) >> 24) & 0x3fffff) == addr) window = 70;
        if (window > 0) {
            window--;
#define X(x) r->virge__DOT__s3d_unit__DOT__tex__DOT__##x
            std::fprintf(stderr, "  %llu: s %08x %08x | g1 %d ui %x vi %x lv %d taps %d | g3 %d %06x %06x %06x %06x | "
                         "pq_go %d r1 %d k %d last %d | f0 %d | f4 %08x | out %d %08x\n",
                         (unsigned long long) tb->cycle, X(s_u), X(s_v), X(g1_valid), X(g1_ui), X(g1_vi), X(g1_lv),
                         X(g1_taps), X(g3_valid), X(g3_a)[0], X(g3_a)[1], X(g3_a)[2], X(g3_a)[3], X(pq_go),
                         X(r1_valid), X(r1_k), X(r1_last), X(f0_v), X(f4_o), X(out_valid), X(out_rgba));
#undef X
        }
        if (T(t_in_valid) && (long) ((T(t_in) >> 24) & 0x3fffff) == addr)
            for (int k = 0; k < 4; k++) {
                auto &c = r->virge__DOT__s3d_unit__DOT__tex__DOT__ctx[k];
                std::fprintf(stderr, "  ctx %d: top %08x tbu %08x tbv %08x\n", k, c[6], c[4], c[3]);
            }
        if (X0(f0_v)) {
            auto &fi = X0(f0_i);
            long da = (long) ((fi[0] >> 24) | (fi[1] & 0x3fff) << 8);
            if (da == addr)
                std::fprintf(stderr, "texdbg %llu f0: taps %09llx %09llx %09llx %09llx; memory at %06lx %08x (reference "
                             "%08x)\n", (unsigned long long) tb->cycle, (unsigned long long) X0(f0_t)[0],
                             (unsigned long long) X0(f0_t)[1], (unsigned long long) X0(f0_t)[2],
                             (unsigned long long) X0(f0_t)[3], tex_probe, ddr_dword((uint32_t) tex_probe),
                             *(uint32_t *) (ref_vram() + tex_probe));
        }
        if (T(launch))
            std::fprintf(stderr, "  %llu launch slot %d cmd %08x tri1 %08x tri2 %08x\n", (unsigned long long) tb->cycle,
                         (T(wslot) + 1) & 3, r->virge__DOT__s3d_unit__DOT__regs[0], 0, 0);
        if (T(t_out_valid) && (long) ((T(t_out) >> 24) & 0x3fffff) == addr)
            std::fprintf(stderr, "texdbg %llu out: rgba %08x\n", (unsigned long long) tb->cycle, T(t_out_rgba));
#undef T
#undef X0
    }
    long tex_probe = std::getenv("VIRGE_TEXPROBE") ? std::strtol(std::getenv("VIRGE_TEXPROBE"), nullptr, 16) : 0;
};

void test_tri(int commands) {
    enable_card();
    open_locks();
    // The linear window, for the CPU's writes into textures.
    const uint32_t lfb = 0x70000000;
    set_cr(0x58, 0x13);
    preload_vram();
    s3d_reg(0xb500, 0xf8000000);
    wait_engine();
    Cover3d cover;
    Reads3d reads;
    Rules3d rules;
    TexDbg texdbg;
    CoverTex ctex;
    tb->probe = [&] {
        texdbg.sample(tb->top->rootp);
        ctex.sample(tb->top->rootp);
        cover.sample(tb->top->rootp);
        reads.sample(tb->top->rootp);
        rules.sample(tb->top->rootp);
    };
    int counts[3] = {};
    int batch = 0, batch_size = 1;
    bool prev_ae = false;
    // Bursts: runs of small triangles drawn over each other in the same
    // buffers, launched back to back, so a command reads what the ones
    // just before it write.
    // Some bursts are of triangles a few pixels wide on one spot, so a
    // pixel follows one of the command before on the same pixel; some are
    // polylines, 3D lines each starting where the one before ended; some
    // at 16 bpp alternate MUX buffering's Z and draw passes, so Z words and
    // colour (or blending) take turns on the same pixels, mostly all at one
    // Z, so a draw pass colours what a Z pass marked and a second draw pass
    // finds colour there. Some other bursts are at one Z too (decals), so
    // Z compares meet equal values. Within a burst a
    // 2D rectangle fill now and then clears part of the Z buffer or the
    // destination, as drivers do, queued behind the 3D commands.
    struct {
        bool on;
        int left, fmt;
        uint32_t dbase, zbase, dstr, zstr;
        double cx, cy;
        bool tiny, poly, mux;
        int px, py;                    // the polyline's end
        int z;                         // the burst's Z (when flat: coplanar, decals)
        bool flat;
        int zmode;                     // the burst's state
        uint32_t zcomp, abc;
        bool zup;
        bool tex;                      // textured, all with one texture
        int command;
        TexSetup tx;
    } burst = {};
    int textured = 0;
    int fills = 0;
    uint32_t last_blk = 0, last_bufs[4] = {};
    bool regs_dirty = true, last_tex = false, tex_filled = false, cpu_wrote = false;
    int rewrites = 0;
    TexSetup last_tx = {};
    uint32_t status = mmio_addr(0x8504);
    for (int c = 0; c < commands; c++) {
        int kind = (int) rnd(100);
        if (burst.on && --burst.left < 0) burst.on = false;
        if (burst.on) kind = burst.poly ? 99 : 0;
        bool line = kind >= 70, raw = kind >= 45 && kind < 70;
        uint32_t blk = line ? 0xb000 : 0xb400;
        int fmt = (int) rnd(3);
        if (chance(0.04)) fmt = 3 + (int) rnd(5);     // reserved: nothing drawn
        if (burst.on) fmt = burst.fmt;
        int bytes = fmt + 1 > 3 ? 3 : fmt + 1;
        int zmode = chance(0.5) ? 0 : chance(0.5) ? 3 : fmt == 1 ? 1 + (int) rnd(2) : 0;
        if (burst.on && burst.mux) zmode = chance(0.1) ? 0 : 1 + (int) rnd(2);
        uint32_t zcomp = (uint32_t) rnd(8);
        if (zmode == 0 && chance(0.4)) zcomp = 6;
        bool zup = chance(0.75), hc = chance(0.3), ae = chance(0.2);
        uint32_t abc = (uint32_t) rnd(4);
        if (burst.on && chance(0.8)) {
            // Mostly the burst's own state, as a driver draws a mesh.
            if (!burst.mux) zmode = burst.zmode;
            zcomp = burst.zcomp;
            zup = burst.zup;
            // (Outside MUX bursts blending comes and goes more often, so
            // lines drawn without reading them are read by a blend.)
            if (burst.mux || chance(0.6)) abc = burst.abc;
        }
        if (burst.on && burst.flat && !burst.mux) {
            // Decals: equal Z meets every compare.
            zmode = 0;
            zcomp = 1 + (uint32_t) rnd(7);
            zup = chance(0.9);
        }
        static const int tex_commands[4] = {1, 2, 5, 6};
        bool tex = !line && chance(0.4);
        TexSetup tx = random_tex();
        int command = line ? 8 : tex ? tex_commands[rnd(4)] : 0;
        if (burst.on && !line) {
            tex = burst.tex;
            tx = burst.tx;
            command = tex ? (chance(0.9) ? burst.command : tex_commands[rnd(4)]) : 0;
        }
        bool persp = command == 5 || command == 6;
        // Texture fields of untextured commands are left random: Gouraud
        // shading and lines ignore them.
        uint32_t cmd = 0x80000000u | (uint32_t) command << 27 | (uint32_t) zmode << 24 | (zup ? 1u << 23 : 0) |
                       zcomp << 20 | abc << 18 | (uint32_t) (fmt & 7) << 2 | (hc ? 2u : 0) | (ae ? 1u : 0) |
                       (tex ? tex_cmd(tx) : (uint32_t) (rng() & 0x0402ffe0u));
        if (prev_ae && !ae) s3d_reg(0xb500, 0xf8000000);
        prev_ae = ae;

        // Scan lines and buffers.
        int line_x[2] = {-1, -1};      // a line's leftmost and rightmost X
        int y_top, y_bottom;           // the topmost and bottommost scan line
        std::vector<std::pair<uint32_t, uint32_t>> set;   // registers of the command's own block
        if (line) {
            int cnt = 1 + (int) rnd(chance(0.2) ? 400 : 48);
            int y0 = cnt - 1 + (int) rnd(2048 - cnt);
            int x0 = (int) rnd(2048), x1 = (int) rnd(2048);
            if (chance(0.5)) x1 = std::clamp(x0 + (int) rnd(129) - 64, 0, 2047);
            if (burst.on) {
                // The next segment of the polyline, up from its end.
                if (burst.py < burst.cy - 20) burst.py = (int) burst.cy + 20;
                cnt = 1 + (int) rnd(chance(0.3) ? 1 : 4);
                y0 = burst.py;
                x0 = burst.px;
                x1 = std::clamp(x0 + (int) rnd(chance(0.5) ? 9 : 81) - (chance(0.5) ? 4 : 40), 0, 2047);
                burst.px = x1;
                burst.py = y0 - cnt + 1;
            }
            bool dir = x1 >= x0;
            int64_t ldx = cnt > 1 ? ((int64_t) (x1 - x0) << 20) / (cnt - 1) : (int64_t) (x1 - x0) << 20;
            int64_t xs = ((int64_t) x0 << 20) + (cnt > 1 ? ldx / 2 : 0) + (int64_t) rnd(1 << 19);
            uint32_t e0 = x0, e1 = x1;
            if (!burst.on && chance(0.3)) {
                ldx = (int64_t) rnd(1u << 24) - (1 << 23);
                if (chance(0.3)) ldx = ((int64_t) rnd(4096) - 2048) << 20;
                xs = ((int64_t) rnd(4096) - 2048) << 20 | (int64_t) rnd(1 << 20);
                e0 = rnd(2048);
                e1 = rnd(2048);
                dir = chance(0.5);
            }
            int64_t last = xs + ldx * (cnt - 1);
            if (std::min(xs, last) < -((int64_t) 2048 << 20) || std::max(xs, last) >= ((int64_t) 2048 << 20)) {
                c--;
                continue;
            }
            // Colour and Z per pixel along the line.
            int steps = std::max(cnt, std::abs(x1 - x0) + 1);
            for (int k = 0; k < 2; k++) {
                uint32_t start = 0, delta = 0;
                for (int h = 0; h < 2; h++) {
                    int a0 = (int) rnd(256 << 7), a1 = (int) rnd(256 << 7);
                    int d = (a1 - a0) / steps;
                    if (chance(0.2)) { a0 = (int) rnd(1 << 16); d = (int) rnd(1 << 16); }
                    start |= (uint32_t) (a0 & 0xffff) << 16 * h;
                    delta |= (uint32_t) (d & 0xffff) << 16 * h;
                }
                set.push_back({0x14c + 4 * k, start});
                set.push_back({0x144 + 4 * k, delta});
            }
            uint32_t z0 = (uint32_t) rnd(1u << 31), z1 = (uint32_t) rnd(1u << 31);
            bool flat = burst.on && burst.flat;
            if (flat) z0 = z1 = (uint32_t) burst.z << 15;
            set.push_back({0x15c, chance(0.2) && !flat ? (uint32_t) rng() : z0});
            set.push_back({0x158, chance(0.2) && !flat ? (uint32_t) rng() : (uint32_t) (((int64_t) z1 - z0) / steps)});
            set.push_back({0x16c, e0 << 16 | e1});
            set.push_back({0x170, (uint32_t) ldx});
            set.push_back({0x174, (uint32_t) xs});
            set.push_back({0x178, (uint32_t) y0});
            uint32_t ycnt = (dir ? 0x80000000u : 0) | (uint32_t) cnt;
            if (chance(0.03)) ycnt &= 0x80000000u;
            set.push_back({0x17c, ycnt});
            y_top = y0 - cnt + 1;
            line_x[0] = std::min(x0, x1);
            line_x[1] = std::max(x0, x1);
            y_bottom = y0;
            counts[2]++;
        } else if (raw) {
            // Raw registers: any edges and attributes, a few scan lines.
            int y01 = (int) rnd(chance(0.2) ? 40 : 10), y12 = (int) rnd(chance(0.2) ? 40 : 10);
            int y0 = y01 + y12 + (int) rnd(2048 - y01 - y12);
            for (uint32_t off = 0x50c; off <= 0x570; off += 4) set.push_back({off, (uint32_t) rng()});
            // Edges: X anywhere, slopes from none to several pixels a line.
            for (uint32_t off : {0x564u, 0x56cu, 0x574u})
                set.push_back({off, (uint32_t) (((int64_t) rnd(4096) - 2048) << 20 | (int64_t) rnd(1 << 20))});
            for (uint32_t off : {0x560u, 0x568u, 0x570u})
                set.push_back({off, chance(0.2) ? 0u : (uint32_t) ((int64_t) rnd(1u << 26) - (1 << 25))});
            set.push_back({0x578, (uint32_t) y0});
            set.push_back({0x57c, (chance(0.5) ? 0x80000000u : 0) | (uint32_t) y01 << 16 | (uint32_t) y12});
            y_top = y0 - y01 - y12 + 1;
            y_bottom = y0;
            counts[1]++;
        } else {
            // From three vertices, integer Y, X in 1/1024 pixel; 0 at the
            // bottom.
            double x[3], y[3];
            y[0] = 70 + rnd(1900);
            y[1] = y[0] - rnd(64);
            y[2] = y[1] - 1 - rnd(64);
            for (int i = 0; i < 3; i++) x[i] = rnd(1500 * 1024) / 1024.0;
            if (burst.on) {
                y[0] = burst.cy + rnd(24);
                y[1] = y[0] - rnd(16);
                y[2] = y[1] - 1 - rnd(16);
                for (int i = 0; i < 3; i++) x[i] = burst.cx + rnd(40 * 1024) / 1024.0;
                if (burst.tiny) {
                    y[0] = burst.cy + rnd(2);
                    y[1] = y[0] - rnd(2);
                    y[2] = y[1] - 1 - rnd(2);
                    for (int i = 0; i < 3; i++) x[i] = burst.cx + rnd(4 * 1024) / 1024.0;
                }
            }
            double col[4][3], z[3];
            for (int i = 0; i < 3; i++) {
                for (int k = 0; k < 4; k++) col[k][i] = chance(0.1) ? (double) rnd(300) - 20 : (double) rnd(256);
                z[i] = burst.on && burst.flat ? burst.z : (double) rnd(70000) - 2000;
            }
            set = vertex_triangle(x, y, col, z);
            if (tex) {
                // Texture coordinates over a few repeats (or the border),
                // W from far to near (now and then none or tiny), D across
                // the levels (now and then below the largest).
                double tu[3], tv[3], w[3], d[3];
                double span = chance(0.3) ? 4.0 : chance(0.5) ? 1.0 : 0.2;
                double ou = (double) rnd(1000) / 500.0 - 1.0, ov = (double) rnd(1000) / 500.0 - 1.0;
                for (int i = 0; i < 3; i++) {
                    tu[i] = ou + span * (double) rnd(1000) / 1000.0;
                    tv[i] = ov + span * (double) rnd(1000) / 1000.0;
                    w[i] = std::ldexp(1.0 + (double) rnd(1000) / 1000.0, 16 + (int) rnd(14));
                    if (chance(0.06)) w[i] = (double) rnd(44000) - 4000;   // none, or Q clamped
                    d[i] = std::ldexp((double) rnd(1000) / 1000.0, 27) * (1 + (int) rnd(tx.s + 2));
                    if (chance(0.05)) d[i] = -(double) rnd(1 << 20);
                }
                // Now and then one W all over: 0 (Q is 0) or at most 2^15
                // (Q is clamped).
                if (persp && chance(0.1)) {
                    double c = chance(0.5) ? 0.0 : (double) (1 + rnd(32768));
                    for (double &wi : w) wi = c;
                }
                for (auto r : texture_planes(x, y, tu, tv, w, d, persp, tx.s)) set.push_back(r);
            }
            y_top = (int) y[2] + 1;
            y_bottom = (int) y[0];
            counts[0]++;
        }

        // Buffers: destination in the low 2 MiB, Z in the high 2 MiB.
        uint32_t dstr = chance(0.1) ? 8 * (1 + (uint32_t) rnd(8)) : 8 * (1 + (uint32_t) rnd(511));
        uint32_t zstr = chance(0.1) ? 8 * (1 + (uint32_t) rnd(8)) : 8 * (1 + (uint32_t) rnd(511));
        uint32_t dbase = 8 * (uint32_t) rnd(0x40000), zbase = 0x200000 + 8 * (uint32_t) rnd(0x40000);
        if (burst.on) {
            dbase = burst.dbase;
            zbase = burst.zbase;
            dstr = burst.dstr;
            zstr = burst.zstr;
        }
        bool fit = rows_fit(dbase, dstr, y_top, y_bottom, bytes, 0, 0x200000) &&
                   rows_fit(zbase, zstr, y_top, y_bottom, 2, 0x200000, TEX_LO);
        for (int k = 0; k < 20 && !fit && !burst.on; k++) {
            dstr = 8 * (1 + (uint32_t) rnd(std::max<uint32_t>(1, 0x1f0000 / 8 / (uint32_t) (y_bottom + 1))));
            zstr = 8 * (1 + (uint32_t) rnd(std::max<uint32_t>(1, 0x1f0000 / 8 / (uint32_t) (y_bottom + 1))));
            dstr = std::min<uint32_t>(dstr, 4088);
            zstr = std::min<uint32_t>(zstr, 4088);
            int64_t droom = 0x200000 - 2 * 2049 * bytes - (int64_t) y_bottom * dstr;
            int64_t zroom = TEX_LO - 0x200000 - 2 * 2049 * 2 - (int64_t) y_bottom * zstr;
            if (droom <= 0 || zroom <= 0) continue;
            dbase = 2049 * 3 + 8 * (uint32_t) rnd((uint64_t) droom / 8);
            zbase = 0x200000 + 2049 * 2 + 8 * (uint32_t) rnd((uint64_t) zroom / 8);
            fit = rows_fit(dbase, dstr, y_top, y_bottom, bytes, 0, 0x200000) &&
                  rows_fit(zbase, zstr, y_top, y_bottom, 2, 0x200000, TEX_LO);
        }
        if (!fit) {
            counts[line ? 2 : raw ? 1 : 0]--;
            c--;
            burst.on = false;
            continue;
        }
        if (!burst.on && !line && !raw && fmt <= 2 && chance(0.3)) {
            // The next ones draw over this one.
            burst = {true, 4 + (int) rnd(24), fmt, dbase, zbase, dstr, zstr, (double) rnd(1400),
                     std::max(80.0, (double) (y_bottom - 8)), chance(0.3), chance(0.25), fmt == 1 && chance(0.75)};
            if (chance(0.4)) {
                // A long MUX burst at 16 bpp (rows narrower than the first
                // triangle's at 8 bpp may not fit, which ends it).
                burst.fmt = 1;
                burst.mux = true;
                burst.left = 8 + (int) rnd(32);
            }
            burst.z = (int) rnd(65536);
            burst.flat = chance(burst.mux ? 0.6 : 0.4);
            burst.zmode = zmode == 1 || zmode == 2 ? 0 : zmode;
            burst.zcomp = zmode == 0 && zcomp == 0 ? 6 : zcomp;
            burst.zup = chance(0.9);
            burst.abc = burst.mux && chance(0.7) ? 2 + (uint32_t) rnd(2) : abc;   // MUX: mostly blending
            burst.px = (int) burst.cx + 20;
            burst.py = (int) burst.cy + 20;
            burst.tex = tex;
            burst.tx = tx;
            burst.command = command;
        }
        uint32_t cl = rnd(2048), cr = rnd(2048), ct = rnd(2048), cb = rnd(2048);
        if (chance(0.8)) {
            cl = rnd(1500);
            cr = std::min<uint32_t>(2047, cl + rnd(1000));
            ct = (uint32_t) std::max(0, y_top - 20 + (int) rnd(60));
            cb = std::min<uint32_t>(2047, ct + rnd(200));
        }
        if (line_x[0] >= 0 && chance(0.4)) {
            // The edges on the line's own pixels.
            cl = (uint32_t) std::clamp(line_x[0] + (int) rnd(5) - 2, 0, 2047);
            cr = (uint32_t) std::clamp(line_x[1] + (int) rnd(5) - 2, 0, 2047);
            ct = (uint32_t) std::clamp(y_top + (int) rnd(5) - 2, 0, 2047);
            cb = (uint32_t) std::clamp(y_bottom + (int) rnd(5) - 2, 0, 2047);
            hc = true;
            cmd |= 2;
        }
        // Within a burst only what changes is written, as drivers do, so
        // the commands follow each other closely (the 2D and 3D blocks
        // share these registers, so a 2D fill makes the next one write
        // them all).
        // (Lean only once the registers hold this command's buffers and
        // texture: the first command of a burst writes them.)
        uint32_t bufs[4] = {dbase, zbase, dstr, zstr};
        bool lean = burst.on && blk == last_blk && !regs_dirty && !std::memcmp(bufs, last_bufs, sizeof bufs) &&
                    (!tex || (last_tex && !std::memcmp(&tx, &last_tx, sizeof tx)));
        if (!lean) {
            s3d_reg(blk + 0xd4, zbase);
            s3d_reg(blk + 0xd8, dbase);
            s3d_reg(blk + 0xe4, dstr << 16 | (uint32_t) (8 * rnd(512)));
            s3d_reg(blk + 0xe8, zstr);
            s3d_reg(blk + 0xf4, rng() & 0xffffff);
            if (tex) write_tex(blk, tx, dstr);
            std::memcpy(last_bufs, bufs, sizeof bufs);
            last_tex = tex;
            last_tx = tx;
        }
        if (tex) textured++;
        if (!lean || chance(0.3)) {
            s3d_reg(blk + 0xdc, cl << 16 | cr);
            s3d_reg(blk + 0xe0, ct << 16 | cb);
        }
        last_blk = blk;
        regs_dirty = false;
        // The last register of the set launches with AE.
        if (blit_trace)
            std::fprintf(stderr,
                         "command %d at %llu: %s %d, zmode %d zcomp %u zup %d abc %u fmt %d%s%s%s%s, rows %d-%d, "
                         "destination %06x/%u, Z %06x/%u\n",
                         c, (unsigned long long) tb->cycle, line ? "line" : raw ? "raw triangle" : "triangle", command, zmode,
                         zcomp, zup, abc, fmt, burst.on ? ", burst" : "", burst.on && burst.tiny ? " tiny" : "",
                         burst.on && burst.poly ? " polyline" : "", burst.on && burst.mux ? " MUX" : "", y_top,
                         y_bottom, dbase, dstr, zbase, zstr);
        if (ae) s3d_reg(blk + 0x100, cmd);
        for (auto [off, v] : set) s3d_reg(0xb000 + off, v);
        if (!ae) s3d_reg(blk + 0x100, cmd);

        if (burst.on && chance(0.12)) {
            // A 2D rectangle fill (PATCOPY) over the burst, in the Z buffer
            // (16 bpp) or the destination, or into the burst's texture
            // (its cached lines must go).
            bool zfill = !burst.mux && chance(0.5), tfill = burst.tex && chance(0.4);
            uint32_t base = zfill ? burst.zbase : burst.dbase, str = zfill ? burst.zstr : burst.dstr;
            int fbytes = zfill ? 2 : burst.fmt + 1, top = (int) burst.cy - 24 + (int) rnd(24);
            int w = 1 + (int) rnd(64), h = 1 + (int) rnd(40);
            int x = std::max(0, (int) burst.cx - 8 + (int) rnd(48));
            uint32_t lo = zfill ? 0x200000 : 0, hi = zfill ? TEX_LO : 0x200000, ffmt = zfill ? 1 : (uint32_t) burst.fmt;
            if (tfill) {
                zfill = false;
                ffmt = (uint32_t) rnd(3);
                fbytes = (int) ffmt + 1;
                str = 8 * (1 + (uint32_t) rnd(64));
                top = (int) rnd(16);
                x = (int) rnd(32);
                base = burst.tx.base + 8 * (uint32_t) rnd(64);
                lo = TEX_LO;
                hi = VRAM_BYTES;
            }
            if (rows_fit(base, str, top, top + h - 1, fbytes, lo, hi)) {
                s3d_reg(0xa4e8, chance(0.5) ? 0xffffffffu : (uint32_t) rng());
                s3d_reg(0xa4ec, chance(0.5) ? 0xffffffffu : (uint32_t) rng());
                s3d_reg(0xa4f0, rng() & 0xffffff);
                s3d_reg(0xa4f4, rng() & 0xffffff);
                s3d_reg(0xa4d8, base);
                s3d_reg(0xa4e4, str << 16 | 8);
                s3d_reg(0xa504, (uint32_t) (w - 1) << 16 | (uint32_t) h);
                s3d_reg(0xa50c, (uint32_t) x << 16 | (uint32_t) top);
                s3d_reg(0xa500, 0x20 | ffmt << 2 | 0x100 | 0xf0u << 17 | 2u << 27 | 3u << 25);
                fills++;
                regs_dirty = true;
                tex_filled = tex_filled || tfill;
            }
        }
        if (burst.on && burst.tex && !tex_filled && ctex.n_recent && chance(0.15)) {
            // The CPU writes a texture line the caches took lately, with
            // what memory holds there (so no command can see a difference,
            // whenever it samples): the caches must let the line go.
            uint32_t line = ctex.recent[rnd(std::min<uint64_t>(ctex.n_recent, 64))];
            uint32_t a = line * 16 + 4 * (uint32_t) rnd(4);
            if (a >= TEX_LO) {
                const uint8_t *ref = ref_vram();
                mem_write(lfb + a, 4, (uint32_t) ref[a] | (uint32_t) ref[a + 1] << 8 | (uint32_t) ref[a + 2] << 16 |
                                          (uint32_t) ref[a + 3] << 24);
                rewrites++;
                cpu_wrote = true;
            }
        }

        if (++batch >= batch_size || c == commands - 1) {
            batch = 0;
            batch_size = burst.on ? 4 + (int) rnd(20) : 1 + (int) rnd(4);
            wait_engine(cpu_wrote);
            tex_filled = false;
            cpu_wrote = false;
            uint32_t st = mem_read_core(status, 4);
            CHECK(st & 0x02, "MM8504 %08x: S3d done not set after command %d", st, c);
            tb->access(SPACE_MEMORY, status, 0x1, true, 0x02);
            char what[32];
            std::snprintf(what, sizeof what, "command %d", c);
            int bad = vram_mismatches(what);
            CHECK(bad == 0, "after command %d (%s): %d bytes differ", c, line ? "line" : raw ? "raw triangle" : "triangle", bad);
            if (bad) break;
        }
    }
    if (prev_ae) s3d_reg(0xb500, 0xf8000000);
    tb->probe = nullptr;
    CHECK(reads.stale == 0, "%llu of %llu reads of the 3D unit stale", (unsigned long long) reads.stale,
          (unsigned long long) reads.checked);
    std::printf("  reads checked: %llu\n", (unsigned long long) reads.checked);
    CHECK(rules.broken == 0, "the 3D unit broke its cache rules %llu times", (unsigned long long) rules.broken);
    std::printf("  %d triangles from vertices, %d from raw registers (%d textured), %d lines, %d 2D fills; %llu changed "
                "memory, %llu bytes\n",
                counts[0], counts[1], textured, counts[2], fills, (unsigned long long) s3d.drew3d, (unsigned long long) s3d.changed3d);
    ctex.print();
    CHECK(ctex.stale == 0, "texture caches hit %llu times on lines written since they took them",
          (unsigned long long) ctex.stale);
    std::printf("  %d texture dwords written by the CPU during bursts\n", rewrites);
    std::printf("  caches: Z waits %llu, colour waits %llu, Z forwarded %llu, colour forwarded %llu, set in use %llu, "
                "write pending %llu, write-only line read %llu, cleared by the other cache %llu, Z reads waiting for "
                "colour %llu, blends waiting for Z %llu; tag forwarded %llu, Z reads held by a held line %llu, by "
                "a queued one %llu\n",
                (unsigned long long) cover.z_lock, (unsigned long long) cover.d_lock, (unsigned long long) cover.z_fwd,
                (unsigned long long) cover.d_fwd, (unsigned long long) cover.in_use, (unsigned long long) cover.pending,
                (unsigned long long) cover.nodata, (unsigned long long) cover.flush, (unsigned long long) cover.cross[0],
                (unsigned long long) cover.cross[1], (unsigned long long) cover.tag_fwd,
                (unsigned long long) cover.held_only, (unsigned long long) cover.queued_only);
}

// 3D throughput: fixed commands timed from the first register write to
// MM8504 idle, checked against the model. The pixel counts are those the
// model reaches (inside the clipping rectangle, drawn or not). Each case
// also shows where the 3D unit's clocks went and how its caches did.
struct Probe3d {
    // Clocks of the timed window: drawing a pixel, drawing held back (the
    // combiners, the pixel FIFO, a pixel waiting for the one before to
    // write its Z word), waiting for fills, a lookup waiting for a cache
    // set or a span for a write it must read across the caches, other
    // fetch waits, the walker setting up or walking, and the unit idle or
    // only draining (the host still writing registers).
    uint64_t draw = 0, texture = 0, back = 0, latency = 0, blocked = 0, raw = 0, fetch = 0, walker = 0, idle = 0;
    // Cache lookups and hits, Z, destination and texture.
    uint64_t look[3] = {}, hit[3] = {};
    void sample(Vvirge___024root *r) {
        auto *u = r;
        if (u->virge__DOT__s3d_unit__DOT__z_tags__DOT__go) {
            look[0]++;
            hit[0] += u->virge__DOT__s3d_unit__DOT__z_tags__DOT__hit;
        }
        if (u->virge__DOT__s3d_unit__DOT__d_tags__DOT__go) {
            look[1]++;
            hit[1] += u->virge__DOT__s3d_unit__DOT__d_tags__DOT__hit;
        }
#define B(k, x) r->virge__DOT__s3d_unit__DOT__tex__DOT__g_bank__BRA__##k##__KET____DOT__tag__DOT__##x
        look[2] += B(0, dec_valid) + B(1, dec_valid) + B(2, dec_valid) + B(3, dec_valid);
        hit[2] += (B(0, dec_valid) && B(0, dec_hit)) + (B(1, dec_valid) && B(1, dec_hit)) +
                  (B(2, dec_valid) && B(2, dec_hit)) + (B(3, dec_valid) && B(3, dec_hit));
#undef B
        if (r->virge__DOT__s3d_unit__DOT__issue) draw++;
        else if (r->virge__DOT__s3d_unit__DOT__p_act && !r->virge__DOT__s3d_unit__DOT__t_room) texture++;
        else if (r->virge__DOT__s3d_unit__DOT__p_act) back++;
        else if (!r->virge__DOT__s3d_unit__DOT__flight_empty && !r->virge__DOT__s3d_unit__DOT__head_ready) latency++;
        else if (r->virge__DOT__s3d_unit__DOT__z_blocked || r->virge__DOT__s3d_unit__DOT__d_blocked) blocked++;
        else if (r->virge__DOT__s3d_unit__DOT__hd_valid && r->virge__DOT__s3d_unit__DOT__hazard) raw++;
        else if (r->virge__DOT__s3d_unit__DOT__hd_valid || r->virge__DOT__s3d_unit__DOT__cs_valid) fetch++;
        else if (r->virge__DOT__s3d_unit__DOT__walk != 0) walker++;
        else idle++;
    }
};

void test_perf3d() {
    enable_card();
    open_locks();
    preload_vram();
    s3d_reg(0xb500, 0xf8000000);
    wait_engine();
    const uint32_t dbase = 0x10000, zbase = 0x200000, zstride = 2048;
    auto timed = [&](const char *what, int tris, auto &&launch) {
        uint64_t r0 = tb->ddr.reads, w0 = tb->ddr.writes, p0 = s3d_model_pixels;
        Probe3d probe;
        tb->probe = [&] { probe.sample(tb->top->rootp); };
        uint64_t t0 = tb->cycle;
        launch();
        wait_engine();
        tb->probe = nullptr;
        uint64_t t = tb->cycle - t0, pixels = s3d_model_pixels - p0;
        std::printf("  %-38s %4d tri %6llu px %7llu clk %6.3f px/clk %7.1f clk/tri %5.2f Mtri/s %6llu rd %6llu wr\n",
                    what, tris, (unsigned long long) pixels, (unsigned long long) t, (double) pixels / t,
                    (double) t / tris, 100.0 * tris / t, (unsigned long long) (tb->ddr.reads - r0),
                    (unsigned long long) (tb->ddr.writes - w0));
        auto pct = [&](uint64_t v) { return 100.0 * v / t; };
        std::printf("  %38s clocks: draw %4.1f%%  texture %4.1f%%  held back %4.1f%%  read latency %4.1f%%  set wait "
                    "%4.1f%%  read after write %4.1f%%  fetch %4.1f%%  walker %4.1f%%  idle %4.1f%%\n", "",
                    pct(probe.draw), pct(probe.texture), pct(probe.back), pct(probe.latency), pct(probe.blocked), pct(probe.raw), pct(probe.fetch),
                    pct(probe.walker), pct(probe.idle));
        std::printf("  %38s cache lookups: Z %llu, %.1f%% hits; destination %llu, %.1f%% hits; texture %llu, %.1f%% "
                    "hits\n", "",
                    (unsigned long long) probe.look[0], probe.look[0] ? 100.0 * probe.hit[0] / probe.look[0] : 0.0,
                    (unsigned long long) probe.look[1], probe.look[1] ? 100.0 * probe.hit[1] / probe.look[1] : 0.0,
                    (unsigned long long) probe.look[2], probe.look[2] ? 100.0 * probe.hit[2] / probe.look[2] : 0.0);
        int bad = vram_mismatches(what);
        CHECK(bad == 0, "%s: %d bytes differ", what, bad);
    };
    // Colours: 0 blue, 1 green, 2 red, 3 alpha.
    const double col[4][3] = {{10, 250, 128}, {200, 30, 90}, {60, 120, 240}, {255, 40, 160}};
    char name_buf[96];
    auto triangle = [&](const double *x, const double *y, const double *z) {
        for (auto [off, v] : vertex_triangle(x, y, col, z)) s3d_reg(0xb000 + off, v);
    };
    auto clear_z = [&](int y0, int y1) {
        for (int yy = y0; yy <= y1; yy++) {
            uint32_t a = zbase + (uint32_t) yy * zstride;
            std::memset(&tb->ddr.mem[a], 0xff, zstride);
            std::memset(&ref_vram()[a], 0xff, zstride);
        }
    };
    const uint32_t ZLESS = 1u << 23 | 4u << 20, NOZ = 3u << 24, BLEND = 2u << 18;
    // A mesh of quads, two triangles each, drawn as separate commands.
    auto mesh = [&](uint32_t cmd, int cols, int rows, int size, int ox, int oy) {
        for (int j = 0; j < rows; j++)
            for (int i = 0; i < cols; i++) {
                double x0 = ox + i * size, x1 = x0 + size, y0 = oy + j * size, y1 = y0 + size;
                double za = 1000 + 50 * i + 70 * j;
                const double ax[3] = {x0, x1, x0}, ay[3] = {y1, y1, y0}, az[3] = {za + 120, za + 170, za + 50};
                const double bx[3] = {x1, x1, x0}, by[3] = {y1, y0, y0}, bz[3] = {za + 170, za + 100, za + 50};
                triangle(ax, ay, az);
                s3d_reg(0xb500, cmd);
                triangle(bx, by, bz);
                s3d_reg(0xb500, cmd);
            }
    };
    for (int bpp = 0; bpp < 3; bpp++) {
        int bytes = bpp + 1;
        uint32_t stride = 1024 * bytes, fmt = (uint32_t) bpp << 2;
        char name[96];
        s3d_reg(0xb4d4, zbase);
        s3d_reg(0xb4d8, dbase);
        s3d_reg(0xb4dc, 0u << 16 | 1023u);
        s3d_reg(0xb4e0, 0u << 16 | 1023u);
        s3d_reg(0xb4e4, stride << 16);
        s3d_reg(0xb4e8, zstride);
        // A large triangle: 400 pixels wide at the bottom, 300 scan lines.
        const double bx[3] = {100, 500, 300.5}, by[3] = {600, 600, 300}, bz[3] = {1000, 30000, 60000};
        struct { const char *n; uint32_t bits; bool clear_z; } modes[] = {
            {"Gouraud", NOZ, false},
            {"Gouraud Z less, update", ZLESS, true},
            {"Gouraud Z less, no update", 4u << 20, true},
            {"Gouraud alpha blend", NOZ | BLEND, false},
            {"Gouraud Z, blend", ZLESS | BLEND, true},
        };
        for (auto &m : modes) {
            if (m.clear_z) clear_z(290, 610);
            uint32_t cmd = 0x80000000u | m.bits | fmt;
            std::snprintf(name, sizeof name, "400x300 %s %d bpp", m.n, 8 * bytes);
            timed(name, 1, [&] {
                triangle(bx, by, bz);
                s3d_reg(0xb500, cmd);
            });
        }
        // Hardware clipping: the left half of the same triangle.
        {
            s3d_reg(0xb4dc, 0u << 16 | 299u);
            uint32_t cmd = 0x80000000u | NOZ | fmt | 2u;
            std::snprintf(name, sizeof name, "400x300 clipped to half %d bpp", 8 * bytes);
            timed(name, 1, [&] {
                triangle(bx, by, bz);
                s3d_reg(0xb500, cmd);
            });
            s3d_reg(0xb4dc, 0u << 16 | 1023u);
        }
        // MUX buffering at 16 bpp: a Z pass, then a draw pass.
        if (bytes == 2) {
            uint32_t zp = 0x80000000u | 1u << 24 | ZLESS | fmt, dp = 0x80000000u | 2u << 24 | fmt;
            timed("400x300 MUX Z pass 16 bpp", 1, [&] {
                triangle(bx, by, bz);
                s3d_reg(0xb500, zp);
            });
            timed("400x300 MUX draw pass 16 bpp", 1, [&] {
                triangle(bx, by, bz);
                s3d_reg(0xb500, dp);
            });
        }
        // Small separate triangles, each its own command: 256 of 8x8 pixels
        // (half squares) and 64 of 32x32.
        auto small = [&](int n, int size, int per_row, uint32_t cmd) {
            for (int k = 0; k < n; k++) {
                double ox = 100 + (size + 1) * (k % per_row), oy = 650 + (size + 1) * (k / per_row);
                const double x[3] = {ox, ox + size, ox}, y[3] = {oy + size, oy + size, oy}, z[3] = {100, 200, 300};
                triangle(x, y, z);
                s3d_reg(0xb500, cmd);
            }
        };
        timed("256 triangles 8x8: registers only", 256, [&] {
            for (int k = 0; k < 256; k++) {
                double ox = 100 + 9 * (k % 32), oy = 650 + 9 * (k / 32);
                const double x[3] = {ox, ox + 8, ox}, y[3] = {oy + 8, oy + 8, oy}, z[3] = {100, 200, 300};
                triangle(x, y, z);
            }
        });
        clear_z(640, 1000);
        std::snprintf(name, sizeof name, "8x8 Z %d bpp", 8 * bytes);
        timed(name, 256, [&] { small(256, 8, 32, 0x80000000u | ZLESS | fmt); });
        std::snprintf(name, sizeof name, "8x8 %d bpp", 8 * bytes);
        timed(name, 256, [&] { small(256, 8, 32, 0x80000000u | NOZ | fmt); });
        clear_z(640, 1000);
        std::snprintf(name, sizeof name, "32x32 Z %d bpp", 8 * bytes);
        timed(name, 64, [&] { small(64, 32, 16, 0x80000000u | ZLESS | fmt); });
        // Meshes: neighbours share edges, so a triangle reads lines the one
        // before it has just written.
        struct { int size, cols, rows; uint32_t bits; const char *n; } meshes[] = {
            {16, 24, 16, ZLESS, "Z"}, {8, 32, 16, ZLESS, "Z"}, {16, 24, 16, ZLESS | BLEND, "Z, blend"},
            {16, 24, 16, NOZ, "no Z"}};
        for (auto &m : meshes) {
            clear_z(90, 100 + m.rows * m.size + 10);
            std::snprintf(name, sizeof name, "mesh %dx%d quads of %dx%d, %s %d bpp", m.cols, m.rows, m.size, m.size,
                          m.n, 8 * bytes);
            timed(name, 2 * m.cols * m.rows, [&] { mesh(0x80000000u | m.bits | fmt, m.cols, m.rows, m.size, 100, 100); });
        }
        // Lines, Gouraud shaded, with and without Z.
        s3d_reg(0xb0d4, zbase);
        s3d_reg(0xb0d8, dbase);
        s3d_reg(0xb0dc, 0u << 16 | 1023u);
        s3d_reg(0xb0e0, 0u << 16 | 1023u);
        s3d_reg(0xb0e4, stride << 16);
        s3d_reg(0xb0e8, zstride);
        struct { const char *n; int x0, x1, cnt; } lines[] = {
            {"vertical", 300, 300, 480}, {"diagonal", 100, 579, 480}, {"shallow", 100, 739, 48}};
        for (bool z : {false, true})
            for (auto &l : lines) {
                int64_t ldx = ((int64_t) (l.x1 - l.x0) << 20) / (l.cnt - 1);
                int64_t xs = ((int64_t) l.x0 << 20) + ldx / 2;
                uint32_t cmd = 0x80000000u | 8u << 27 | fmt | (z ? 1u << 23 | 7u << 20 : NOZ);
                std::snprintf(name, sizeof name, "line %s%s %d bpp", l.n, z ? " Z" : "", 8 * bytes);
                timed(name, 1, [&] {
                    s3d_reg(0xb144, 0x00100020);
                    s3d_reg(0xb148, 0xfff00010);
                    s3d_reg(0xb14c, 0x10003000);
                    s3d_reg(0xb150, 0x7f804000);
                    s3d_reg(0xb158, 0x8000);
                    s3d_reg(0xb15c, 0x100000);
                    s3d_reg(0xb16c, (uint32_t) l.x0 << 16 | (uint32_t) l.x1);
                    s3d_reg(0xb170, (uint32_t) ldx);
                    s3d_reg(0xb174, (uint32_t) xs);
                    s3d_reg(0xb178, 900);
                    s3d_reg(0xb17c, 0x80000000u | (uint32_t) l.cnt);
                    s3d_reg(0xb100, cmd);
                });
            }
        // 64 short lines (16 pixels), each its own command.
        for (bool z : {false, true}) {
            uint32_t cmd = 0x80000000u | 8u << 27 | fmt | (z ? 1u << 23 | 7u << 20 : NOZ);
            std::snprintf(name, sizeof name, "64 lines of 16 pixels%s %d bpp", z ? " Z" : "", 8 * bytes);
            timed(name, 64, [&] {
                for (int k = 0; k < 64; k++) {
                    int x0 = 50 + 13 * k, y0 = 900 - (k % 8) * 3;
                    s3d_reg(0xb14c, 0x10003000);
                    s3d_reg(0xb150, 0x7f804000);
                    s3d_reg(0xb15c, 0x100000);
                    s3d_reg(0xb16c, (uint32_t) x0 << 16 | (uint32_t) (x0 + 7));
                    s3d_reg(0xb170, (uint32_t) (7 << 20) / 15);
                    s3d_reg(0xb174, (uint32_t) x0 << 20);
                    s3d_reg(0xb178, (uint32_t) y0);
                    s3d_reg(0xb17c, 0x80000000u | 16u);
                    s3d_reg(0xb100, cmd);
                }
            });
        }
    }

    // Textured, 16 bpp: a 256x256 texture of 16-bit texels (ARGB1555) at
    // about a texel per pixel, flat (row stride 512) or mipmapped.
    {
        uint32_t stride = 2048, fmt = 1u << 2;
        s3d_reg(0xb4d4, zbase);
        s3d_reg(0xb4d8, dbase);
        s3d_reg(0xb4dc, 0u << 16 | 1023u);
        s3d_reg(0xb4e0, 0u << 16 | 1023u);
        s3d_reg(0xb4e4, stride << 16 | 512u);
        s3d_reg(0xb4e8, zstride);
        s3d_reg(0xb4ec, TEX_LO);
        s3d_reg(0xb4f4, 0x406080);
        s3d_reg(0xb4f8, 0x102030);
        s3d_reg(0xb4fc, 0xe0d0c0);
        s3d_reg(0xb504, 0);
        s3d_reg(0xb508, 0);
        const uint32_t S8 = 8u << 8, TFMT = 2u << 5, WRAP = 1u << 26;
        // U and V follow X and Y (a texel a pixel, times scale); D picks
        // level s - lod with frac 0x80.
        auto textri = [&](const double *x, const double *y, const double *z, bool persp, double scale, int lod) {
            double tu[3], tv[3], w[3], d[3];
            for (int i = 0; i < 3; i++) {
                tu[i] = x[i] * scale / 256.0;
                tv[i] = y[i] * scale / 256.0;
                w[i] = std::ldexp(1.0 + (persp ? 0.25 * i : 0.0), 24);
                d[i] = std::ldexp((double) lod, 27) + std::ldexp(128.0, 19);
            }
            for (auto [off, v] : vertex_triangle(x, y, col, z)) s3d_reg(0xb000 + off, v);
            for (auto [off, v] : texture_planes(x, y, tu, tv, w, d, persp, 8)) s3d_reg(0xb000 + off, v);
        };
        const double bx[3] = {100, 500, 300.5}, by[3] = {600, 600, 300}, bz[3] = {1000, 30000, 60000};
        struct { const char *n; uint32_t cmd; bool persp; double scale; int lod; } big[] = {
            {"400x300 textured, nearest", 2u << 27 | 4u << 12, false, 1.0, 0},
            {"400x300 textured, bilinear", 2u << 27 | 6u << 12, false, 1.0, 0},
            {"400x300 textured, bilinear, lit, persp.", 5u << 27 | 2u << 12 | 1u << 15, true, 1.0, 0},
            {"400x300 textured, trilinear, lit, persp.", 5u << 27 | 3u << 12 | 1u << 15, true, 2.0, 1},
            {"400x300 textured, bilinear, fog, Z, blend", 2u << 27 | 2u << 12 | 1u << 17 | ZLESS | BLEND, false, 1.0, 0},
        };
        for (auto &m : big) {
            clear_z(290, 610);
            uint32_t cmd = 0x80000000u | m.cmd | (m.cmd & ZLESS ? 0 : NOZ) | fmt | TFMT | S8 | WRAP;
            std::snprintf(name_buf, sizeof name_buf, "%s 16 bpp", m.n);
            timed(name_buf, 1, [&] {
                textri(bx, by, bz, m.persp, m.scale, m.lod);
                s3d_reg(0xb500, cmd);
            });
        }
        // Small triangles and a mesh, bilinear from the mipmap.
        uint32_t cmd = 0x80000000u | 2u << 27 | 2u << 12 | ZLESS | fmt | TFMT | S8 | WRAP;
        clear_z(640, 760);
        timed("8x8 Z textured 16 bpp", 256, [&] {
            for (int k = 0; k < 256; k++) {
                double ox = 100 + 9 * (k % 32), oy = 650 + 9 * (k / 32);
                const double x[3] = {ox, ox + 8, ox}, y[3] = {oy + 8, oy + 8, oy}, z[3] = {100, 200, 300};
                textri(x, y, z, false, 1.0, 0);
                s3d_reg(0xb500, cmd);
            }
        });
        clear_z(90, 400);
        timed("mesh 24x16 quads of 16x16, Z, textured", 768, [&] {
            for (int j = 0; j < 16; j++)
                for (int i = 0; i < 24; i++) {
                    double x0 = 100 + i * 16, x1 = x0 + 16, y0 = 100 + j * 16, y1 = y0 + 16;
                    double za = 1000 + 50 * i + 70 * j;
                    const double ax[3] = {x0, x1, x0}, ay[3] = {y1, y1, y0}, az[3] = {za + 120, za + 170, za + 50};
                    const double cx[3] = {x1, x1, x0}, cy[3] = {y1, y0, y0}, cz[3] = {za + 170, za + 100, za + 50};
                    textri(ax, ay, az, false, 1.0, 0);
                    s3d_reg(0xb500, cmd);
                    textri(cx, cy, cz, false, 1.0, 0);
                    s3d_reg(0xb500, cmd);
                }
        });
    }
}

// Throughput: fixed commands timed from the launching register write to
// MM8504 idle (every write acknowledged), checked against the reference.
void test_perf() {
    enable_card();
    open_locks();
    preload_vram();
    s3d_reg(0xa500, 0x78000000);
    wait_engine();
    auto timed = [&](const char *what, uint64_t pixels, auto &&launch) {
        uint64_t r0 = tb->ddr.reads, w0 = tb->ddr.writes;
        uint64_t t0 = tb->cycle;
        launch();
        wait_engine();
        uint64_t t = tb->cycle - t0;
        std::printf("  %-34s %8llu px %9llu clk  %6.3f px/clk  %6.1f Mpx/s at 100 MHz  %7llu reads %7llu writes\n",
                    what, (unsigned long long) pixels, (unsigned long long) t, (double) pixels / t,
                    100.0 * pixels / t, (unsigned long long) (tb->ddr.reads - r0),
                    (unsigned long long) (tb->ddr.writes - w0));
    };
    const uint32_t dbase = 0x10000, sbase = 0x200000;
    for (int bpp = 0; bpp < 3; bpp++) {
        int bytes = bpp + 1;
        uint32_t stride = 1024 * bytes, fmt = (uint32_t) bpp << 2;
        char name[64];
        // Rectangle fill, PATCOPY.
        s3d_reg(0xa4f4, 0x123456);
        s3d_reg(0xa4d8, dbase);
        s3d_reg(0xa4e4, stride << 16 | 8);
        s3d_reg(0xa504, 639u << 16 | 480);
        s3d_reg(0xa50c, 0u << 16 | 0);
        std::snprintf(name, sizeof name, "fill 640x480 %d bpp", 8 * bytes);
        timed(name, 640 * 480, [&] { s3d_reg(0xa500, 0x20 | fmt | 0x100 | 0xf0u << 17 | 2u << 27 | 3u << 25); });
        // Screen-to-screen copy, SRCCOPY and SRC XOR DST.
        for (uint32_t rop : {0xccu, 0x66u}) {
            s3d_reg(0xa4d4, sbase);
            s3d_reg(0xa4d8, dbase);
            s3d_reg(0xa4e4, stride << 16 | stride);
            s3d_reg(0xa504, 639u << 16 | 480);
            s3d_reg(0xa508, 0);
            s3d_reg(0xa50c, 0);
            std::snprintf(name, sizeof name, "copy 640x480 %d bpp rop %02x", 8 * bytes, rop);
            timed(name, 640 * 480, [&] { s3d_reg(0xa500, 0x20 | fmt | rop << 17 | 3u << 25); });
        }
        // Lines: vertical, 45 degrees, shallow.
        struct { const char *n; int x0, x1, cnt; uint64_t px; } lines[] = {
            {"vertical", 300, 300, 480, 480}, {"diagonal", 100, 579, 480, 480}, {"shallow", 100, 739, 48, 640}};
        for (auto &l : lines) {
            int64_t ldx = ((int64_t) (l.x1 - l.x0) << 20) / (l.cnt - 1);
            int64_t xs = ((int64_t) l.x0 << 20) + ldx / 2;
            s3d_reg(0xa8f4, 0xabcdef);
            s3d_reg(0xa8d8, dbase);
            s3d_reg(0xa8e4, stride << 16 | 8);
            s3d_reg(0xa96c, (uint32_t) l.x0 << 16 | (uint32_t) l.x1);
            s3d_reg(0xa970, (uint32_t) ldx);
            s3d_reg(0xa974, (uint32_t) xs);
            s3d_reg(0xa978, 600);
            s3d_reg(0xa97c, 0x80000000u | (uint32_t) l.cnt);
            std::snprintf(name, sizeof name, "line %s %d bpp", l.n, 8 * bytes);
            timed(name, l.px, [&] { s3d_reg(0xa900, 0x20 | fmt | 0xccu << 17 | 3u << 27); });
        }
        // Wide rows (as wide as a 4088-byte stride allows): the fetch runs
        // far enough ahead to fill the source ring.
        {
            uint32_t ww = bytes == 1 ? 2048 : bytes == 2 ? 2040 : 1360;
            s3d_reg(0xa4d4, sbase);
            s3d_reg(0xa4d8, dbase);
            s3d_reg(0xa4e4, 4088u << 16 | 4088u);
            s3d_reg(0xa504, (ww - 1) << 16 | 16);
            s3d_reg(0xa508, 0);
            s3d_reg(0xa50c, 0);
            std::snprintf(name, sizeof name, "copy %ux16 %d bpp", ww, 8 * bytes);
            timed(name, ww * 16, [&] { s3d_reg(0xa500, 0x20 | fmt | 0xccu << 17 | 3u << 25); });
        }
        // Narrow copies: a 16-pixel column (one short row per span) and a
        // batch of 16x16 copies, each its own command.
        s3d_reg(0xa4d4, sbase);
        s3d_reg(0xa4d8, dbase);
        s3d_reg(0xa4e4, stride << 16 | stride);
        s3d_reg(0xa504, 15u << 16 | 480);
        s3d_reg(0xa508, 0);
        s3d_reg(0xa50c, 0);
        std::snprintf(name, sizeof name, "copy 16x480 %d bpp", 8 * bytes);
        timed(name, 16 * 480, [&] { s3d_reg(0xa500, 0x20 | fmt | 0xccu << 17 | 3u << 25); });
        std::snprintf(name, sizeof name, "64 copies 16x16 %d bpp", 8 * bytes);
        timed(name, 64 * 256, [&] {
            for (int k = 0; k < 64; k++) {
                s3d_reg(0xa504, 15u << 16 | 16);
                s3d_reg(0xa508, (uint32_t) (k % 32) * 16 << 16 | (uint32_t) (k / 32) * 16);
                s3d_reg(0xa50c, (uint32_t) (k % 32) * 16 << 16 | (uint32_t) (k / 32) * 16);
                s3d_reg(0xa500, 0x20 | fmt | 0xccu << 17 | 3u << 25);
            }
        });
        // Vertical line with a ROP that reads the destination.
        {
            s3d_reg(0xa8f4, 0xabcdef);
            s3d_reg(0xa8d8, dbase);
            s3d_reg(0xa8e4, stride << 16 | 8);
            s3d_reg(0xa96c, 400u << 16 | 400u);
            s3d_reg(0xa970, 0);
            s3d_reg(0xa974, 400u << 20);
            s3d_reg(0xa978, 600);
            s3d_reg(0xa97c, 0x80000000u | 480u);
            std::snprintf(name, sizeof name, "line vertical xor %d bpp", 8 * bytes);
            timed(name, 480, [&] { s3d_reg(0xa900, 0x20 | fmt | 0x5au << 17 | 3u << 27); });
        }
        // A scan line of 3500 pixels (X 2047 down to -1452; LXEND1 masks
        // the negative half): it goes out as two spans.
        {
            s3d_reg(0xa8f4, 0x2468ac);
            s3d_reg(0xa8d8, dbase + 8192);
            s3d_reg(0xa8e4, stride << 16 | 8);
            s3d_reg(0xa96c, 2047u << 16 | 0u);
            s3d_reg(0xa970, (uint32_t) (-(int64_t) 3500 << 20));
            s3d_reg(0xa974, 2047u << 20);
            s3d_reg(0xa978, 600);
            s3d_reg(0xa97c, 2u);
            std::snprintf(name, sizeof name, "line 3500-pixel scan line %d bpp", 8 * bytes);
            timed(name, 2048, [&] { s3d_reg(0xa900, 0x20 | fmt | 0xccu << 17 | 3u << 27); });
        }
        // Polygon: a triangle 1 to 240 pixels wide over 480 scan lines.
        {
            s3d_reg(0xacf4, 0x13579b);
            s3d_reg(0xacd8, dbase);
            s3d_reg(0xace4, stride << 16 | 8);
            s3d_reg(0xad68, 1u << 19);          // PRDX: +0.5
            s3d_reg(0xad6c, 300u << 20);        // PRXSTART
            s3d_reg(0xad70, 0);                 // PLDX
            s3d_reg(0xad74, 300u << 20);        // PLXSTART
            s3d_reg(0xad78, 600);               // PYSTART
            s3d_reg(0xad7c, 3u << 28 | 480u);   // PYCNT, both edges
            uint64_t px = 0;
            for (int k = 0; k < 480; k++) px += (uint64_t) ((((300ull << 20) + (uint64_t) k * (1u << 19)) >> 20) - 300 + 1);
            std::snprintf(name, sizeof name, "polygon triangle %d bpp", 8 * bytes);
            timed(name, px, [&] { s3d_reg(0xad00, 0x20 | fmt | 0xf0u << 17 | 5u << 27); });
        }
        // Image transfer: colour, 256x64, from the host.
        s3d_reg(0xa4d8, dbase);
        s3d_reg(0xa4e4, stride << 16 | 8);
        s3d_reg(0xa504, 255u << 16 | 64);
        s3d_reg(0xa508, 0);
        s3d_reg(0xa50c, 0);
        std::snprintf(name, sizeof name, "image 256x64 %d bpp (host)", 8 * bytes);
        timed(name, 256 * 64, [&] {
            s3d_reg(0xa500, 0x20 | fmt | 0x80 | 0xccu << 17 | 3u << 25 | 2u << 10);
            int n = image_dwords(256, 64, bytes, false, 2, 0);
            for (int k = 0; k < n; k++) mem_write(mmio_addr(4 * (uint32_t) (k & 0x1fff)), 4, rng());
        });
        CHECK(vram_mismatches("perf") == 0, "VRAM differs from the reference at %d bpp", 8 * bytes);
    }
}
#endif

void test_memory(int steps) {
    enable_card();
    open_locks();
    uint32_t base = 0x70000000;
    set_cr(0x58, 0x13);
    uint32_t hot = rnd(VRAM_BYTES) & ~0x1fffu;
    uint64_t dwords = 0;
    for (int i = 0; i < steps; i++) {
        int op = (int) rnd(100);
        uint32_t a = chance(0.5) ? hot + rnd(0x2000) : rnd(VRAM_BYTES);
        if (op < 45) {
            int size = 1 << rnd(3);
            a &= ~(uint32_t) (size - 1);
            mem_write(base + a, size, size == 4 ? (uint32_t) rng() : rng() & ((1u << size * 8) - 1));
            dwords++;
        } else if (op < 55) {
            // A sequential run, as REP STOSD would write.
            a &= ~3u;
            int n = 1 + (int) rnd(24);
            for (int k = 0; k < n && a + 4 * k < VRAM_BYTES; k++) mem_write(base + a + 4 * k, 4, rng());
            dwords += n;
        } else if (op < 85) {
            int size = 1 << rnd(3);
            a &= ~(uint32_t) (size - 1);
            uint32_t c = mem_read_core(base + a, size), r;
            ref_mem_read(base + a, size, &r);
            CHECK(c == r, "read %06x size %d core %08x reference %08x", a, size, c, r);
        } else if (op < 92) {
            mem_write(mmio_addr(0xa4d4 + 4 * rnd(8)), 4, rng(), false);
        } else if (op < 96) {
            set_cr(0x41 + rnd(2), rnd(256));
        } else if (op < 98) {
            // Read, modify, write and read again within one line, as XOR
            // drawing does: the read buffer must see the CPU's own write.
            a &= ~15u;
            uint32_t w = a + 4 * (uint32_t) rnd(4), x = a + 4 * (uint32_t) rnd(4);
            uint32_t v = mem_read_core(base + w, 4) ^ (uint32_t) rng();
            mem_write(base + w, 4, v);
            uint32_t c = mem_read_core(base + x, 4), r;
            ref_mem_read(base + x, 4, &r);
            CHECK(c == r, "read-modify-write %06x then %06x: core %08x reference %08x", w, x, c, r);
        } else {
            // A read right after a write to the same place.
            a &= ~3u;
            uint32_t v = rng();
            mem_write(base + a, 4, v);
            uint32_t c = mem_read_core(base + a, 4);
            CHECK(c == v, "read after write %06x: %08x, wrote %08x", a, c, v);
        }
    }
    // A last partial line with nothing after it: only the idle flush
    // writes it. Then compare all of memory.
    mem_write(base + (rnd(VRAM_BYTES) & ~15u) + 4, 2, rng() & 0xffff);
    tb->run(2000);
    CHECK(tb->ddr.queue.empty(), "memory requests still outstanding");
    const uint8_t *ref = ref_vram();
    int shown = 0;
    for (uint32_t a = 0; a < VRAM_BYTES; a++)
        if (tb->ddr.mem[a] != ref[a] && shown++ < 8)
            CHECK(false, "VRAM %06x core %02x reference %02x", a, tb->ddr.mem[a], ref[a]);
    std::printf("  %llu host writes, %llu bytes in %llu line writes (%llu partial)\n",
                (unsigned long long) dwords, (unsigned long long) tb->ddr.write_bytes,
                (unsigned long long) tb->ddr.writes, (unsigned long long) tb->ddr.partial_writes);
}

// The standard VGA registers and the VGA aperture with the graphics
// controller, against 86Box.
//
// Phase A runs chain 4 and planar settings with every write mode, ALU
// function, rotation, set/reset, bit mask and read mode, through all four
// windows and the CPU bank (CR6A with CR31 bit 0), and ends with all of
// video memory compared. Phase B runs odd/even: the core keeps odd/even
// planes in consecutive plane groups (the CRTC reads them so in word mode),
// where 86Box keeps IBM's layout with every other group, so there only CPU
// reads of what phase B wrote are compared, with write modes that do not
// use the latches (86Box loads them from another place in odd/even).
void test_vga(int steps) {
    enable_card();
    open_locks();
    outb(0x3c3, 0x01);          // video subsystem on (86Box ignores 3C3h)
    set_misc(0x03);             // colour, RAM decode on
    outb(0x3c6, 0xff);          // the BIOS sets the PEL mask; 86Box starts at 0
    // Power-on values are the BIOS's business and differ between 86Box and
    // the core; start from written ones.
    set_cr(0x11, 0x00);
    for (int i = 0; i < 0x19; i++) set_cr(i, i == 0x11 ? rnd(128) : rnd(256));
    for (int i = 0; i < 0x15; i++) {
        uint8_t r;
        inb_pair(crtc_port(0xa), &r);
        outb(0x3c0, i);
        outb(0x3c0, rnd(256));
    }
    outb(0x3c0, 0x20);
    preload_vram();
    // What the test wrote, for the messages.
    uint8_t sr[5] = {0, 0, 0x0f, 0, 0x0e}, gr[9] = {0, 0, 0, 0, 0, 0x40, 0x05, 0, 0xff};
    auto state = [&]() {
        static char text[160];
        std::snprintf(text, sizeof text, "SR2-4 %02x %02x %02x GR0-8 %02x %02x %02x %02x %02x %02x %02x %02x %02x misc %02x CR31 %02x CR6A %02x",
                      sr[2], sr[3], sr[4], gr[0], gr[1], gr[2], gr[3], gr[4], gr[5], gr[6], gr[7], gr[8],
                      st.misc, st.cr[0x31], st.cr[0x6a]);
        return text;
    };
    const bool debug = std::getenv("VIRGE_DEBUG") != nullptr;
    uint8_t attr_index = 0;
    // 86Box's word and dword accesses take a shortcut while chain 4 runs
    // with the pass-through settings ("fast"): writes store the CPU data
    // whatever the write mode and plane mask (SR2), and reads leave the
    // latches alone. Byte accesses always take the full path.
    auto fast86 = [&]() {
        return (sr[4] & 8) && gr[8] == 0xff && !(gr[3] & 0x18) && !gr[1];
    };
    bool latches_differ = false;
    auto read_compare = [&](uint16_t port, uint8_t mask, const char *what) {
        uint8_t r, c = inb_pair(port, &r);
        CHECK((c & mask) == (r & mask), "%s: port %03x core %02x reference %02x", what, port, c, r);
        return c;
    };
    auto random_register_write = [&](bool odd_even) {
        int k = (int) rnd(100);
        if (k < 15) {
            uint8_t i = rnd(5), v = rnd(256);
            if (i == 4) v = odd_even ? (v & ~0x0cu) | 0x02 : v | 0x06;   // odd/even only in phase B
            outb(0x3c4, i);
            outb(0x3c5, v);
            sr[i] = v;
        } else if (k < 40) {
            uint8_t i = rnd(9), v = rnd(256);
            if (i == 5) v = odd_even ? (v & ~0x03u) | 0x10 : v & ~0x10u;
            if (i == 6) v = odd_even ? (v & ~0x0cu) | 0x0e : v;       // phase B: B8000h, chain odd/even
            if (i == 6 && !odd_even && (st.cr[0x31] & 0x08)) v &= ~0x08u;  // see CR31 below
            if (odd_even && i == 3) v &= 0x07;                         // no ALU function
            if (odd_even && i == 8) v = 0xff;
            outb(0x3ce, i);
            outb(0x3cf, v);
            gr[i] = v;
        } else if (k < 60) {
            uint8_t i = rnd(0x19), v = rnd(256);
            if (i == 0x11 && chance(0.8)) v &= 0x7f;                   // CR00-CR07 mostly writable
            set_cr(i, v);
            if (debug) {
                uint8_t r, c = inb_pair(crtc_port(5), &r);
                if (c != r) std::printf("CR%02X <- %02x: core %02x reference %02x\n", i, v, c, r);
            }
        } else if (k < 72) {
            uint8_t r;
            inb_pair(crtc_port(0xa), &r);                              // reset the flip-flop
            uint8_t i = rnd(0x40);
            outb(0x3c0, i);
            outb(0x3c0, rnd(256));
            attr_index = i & 0x1f;
        } else if (k < 82) {
            uint8_t start = rnd(256);
            outb(0x3c8, start);
            std::string seq;
            for (int n = (int) rnd(7); n > 0; n--) {
                uint8_t v = rnd(64);
                outb(0x3c9, v);
                seq += " " + std::to_string(v);
            }
            if (chance(0.3)) {
                // DAC entry 0 summing to around the monitor sense threshold.
                int sum = 0x4c + (int) rnd(4), red = std::min(63, (int) rnd(sum + 1));
                int green = std::min(63, (int) rnd(sum - red + 1)), blue = std::min(63, sum - red - green);
                outb(0x3c8, 0);
                outb(0x3c9, red);
                outb(0x3c9, green);
                outb(0x3c9, blue);
                read_compare(0x3c2, 0x10, "monitor sense");
            }
            if (debug) {
                uint8_t r, c = inb_pair(0x3c2, &r);
                if ((c ^ r) & 0x10) {
                    std::printf("sense differs after 3C8 <- %02x, 3C9 <-%s:", start, seq.c_str());
                    outb(0x3c7, 0);
                    for (int n = 0; n < 3; n++) {
                        uint8_t rr, cc = inb_pair(0x3c9, &rr);
                        std::printf(" %02x/%02x", cc, rr);
                    }
                    uint8_t rr, cc = inb_pair(0x3c7, &rr);
                    std::printf(" 3C7 %02x/%02x CR33 %02x\n", cc, rr, st.cr[0x33]);
                }
            }
        } else if (k < 86) {
            outb(0x3c6, rnd(256));
        } else if (k < 90) {
            outb(0x3c7, rnd(256));
            for (int n = (int) rnd(5); n > 0; n--) read_compare(0x3c9, 0xff, "DAC read");
        } else if (k < 93) {
            set_misc(chance(0.8) ? (rnd(256) & ~0x20u) | 0x03 : (rnd(256) & ~0x20u) | 0x01);
        } else if (k < 95) {
            outb(crtc_port(0xa), rnd(256));                            // feature control
        } else {
            int b = (int) rnd(7);
            if (b == 0) {
                // CR31: bank enable (bit 0), enhanced mapping (bit 3) and
                // display start bits 17-16. 86Box keeps decoding by GR6
                // inside the enhanced window, so phase A sets bit 3 only
                // with GR6 at A0000h.
                bool enhanced = chance(0.2) && (odd_even || !(gr[6] & 0x08));
                set_cr(0x31, (chance(0.7) ? 0x01 : 0x00) | (enhanced ? 0x08 : 0x00) | rnd(4) << 4);
            } else if (b == 1) {
                set_cr(0x35, (st.cr[0x35] & 0xf0) | rnd(16));
            } else if (b == 2) {
                set_cr(0x51, rnd(0x40));
            } else if (b == 3) {
                set_cr(0x6a, chance(0.5) ? rnd(0x40) : 0x00);
            } else if (b == 4) {
                // The locks: CR33 bits 1 (CR07 with CR11), 4 (DAC) and 6
                // (palette), CR35 bits 4 and 5 (vertical, horizontal timing).
                set_cr(0x33, (chance(0.5) ? 0x02 : 0x00) | (chance(0.3) ? 0x10 : 0x00) | (chance(0.3) ? 0x40 : 0x00));
            } else if (b == 5) {
                set_cr(0x35, (st.cr[0x35] & 0x0f) | (chance(0.3) ? 0x10 : 0x00) | (chance(0.3) ? 0x20 : 0x00));
            } else {
                // 3C3h bit 0 off: the VGA aperture is not decoded (86Box
                // ignores 3C3h, so this is checked on the core only).
                outb(0x3c3, 0x00);
                uint8_t r;
                CHECK(inb_pair(0x3c3, &r) == 0x00, "3C3h does not read back 0");
                for (int n = 0; n < 4; n++) {
                    bool hit = true;
                    uint32_t a = 0xa0000 + (uint32_t) rnd(0x20000) & ~3u;
                    tb->access(SPACE_MEMORY, a, 0xf, chance(0.5), rng(), &hit);
                    CHECK(!hit, "VGA aperture %05x decoded with 3C3h bit 0 clear", a);
                }
                outb(0x3c3, 0x01);
                CHECK(inb_pair(0x3c3, &r) == 0x01, "3C3h does not read back 1");
            }
        }
    };
    auto random_register_read = [&]() {
        static const uint16_t ports[] = {0x3c0, 0x3c1, 0x3c2, 0x3c4, 0x3c5, 0x3c6, 0x3c7, 0x3c8,
                                         0x3c9, 0x3ca, 0x3cc, 0x3ce, 0x3cf, 0x3d4, 0x3d5, 0x3da};
        uint16_t port = ports[rnd(16)];
        uint8_t index = 0;
        if (port == 0x3c5) { index = rnd(5); outb(0x3c4, index); }
        if (port == 0x3cf) {
            index = chance(0.2) && !latches_differ ? 0xf8 + rnd(4) : rnd(16);
            outb(0x3ce, index);
        }
        if (port == 0x3d5) { index = rnd(0x19); outb(crtc_port(4), index); st.cr_index = index; }
        if (port == 0x3d4 || port == 0x3d5 || port == 0x3da) port = crtc_port(port & 0xf);
        // Input status 0 bit 7 and input status 1 bits 3 and 0 follow the
        // CRTC's own timing.
        // Input status 1 is compared for its side effect only: 86Box makes
        // bits 5-4 up (they toggle on every read).
        uint8_t mask = port == 0x3c2 ? 0x7f : (port & 0xf) == 0xa && port != 0x3ca ? 0x00 : 0xff;
        char what[32];
        std::snprintf(what, sizeof what, "VGA register (index %02x)", index);
        read_compare(port, mask, what);
    };
    auto random_access = [&](bool odd_even, uint32_t lo, uint32_t hi) {
        uint32_t a = lo + (uint32_t) rnd(hi - lo);
        int size = 1 << rnd(3);
        a &= ~(uint32_t) (size - 1);
        bool write = chance(0.5);
        if (fast86() && size > 1 && write && ((gr[5] & 3) || (sr[2] & 15) != 15)) size = 1;
        if (latches_differ && write) {
            // A decoded byte read loads the same latches on both sides.
            bool hit;
            uint32_t r;
            mem_read_core(a & ~3u, 1, &hit);
            ref_mem_read(a & ~3u, 1, &r);
            if (hit) latches_differ = false;
        }
        a &= ~(uint32_t) (size - 1);
        if (write) {
            mem_write(a, size, size == 4 ? (uint32_t) rng() : rng() & ((1u << size * 8) - 1));
            if (debug && !odd_even) {
                tb->run(300);
                const uint8_t *ref = ref_vram();
                for (uint32_t x = 0; x < VRAM_BYTES; x++)
                    if (tb->ddr.mem[x] != ref[x]) {
                        CHECK(false, "after writing %05x size %d: VRAM %06x core %02x reference %02x (%s)",
                              a, size, x, tb->ddr.mem[x], ref[x], state());
                        tb->ddr.mem[x] = ref[x];
                    }
            }
        } else {
            bool hit;
            uint32_t c = mem_read_core(a, size, &hit), r;
            ref_mem_read(a, size, &r);
            // 86Box returns the byte in chain 4 whatever the read mode.
            if (!((sr[4] & 8) && (gr[5] & 8)))
                CHECK(c == r, "%s read %05x size %d core %08x reference %08x (%s)", odd_even ? "odd/even" : "VGA",
                      a, size, c, r, state());
            // Only a decoded read loads the latches.
            if (hit) latches_differ = fast86() && size > 1;
            if (!odd_even && !latches_differ && chance(0.3))
                for (int i = 0; i < 4; i++) {
                    outb(0x3ce, 0xf8 + i);
                    read_compare(0x3cf, 0xff, "latch");
                }
        }
    };

    for (int i = 0; i < steps; i++) {
        int k = (int) rnd(100);
        if (k < 30) random_register_write(false);
        else if (k < 45) random_register_read();
        else random_access(false, 0xa0000, 0xc0000);
    }
    tb->run(2000);
    CHECK(tb->ddr.queue.empty(), "memory requests still outstanding");
    const uint8_t *ref = ref_vram();
    int shown = 0;
    for (uint32_t a = 0; a < VRAM_BYTES; a++)
        if (tb->ddr.mem[a] != ref[a] && shown++ < 8)
            CHECK(false, "VRAM %06x core %02x reference %02x", a, tb->ddr.mem[a], ref[a]);

    // Phase B: odd/even at B8000h-B8FFFh, as text modes use it.
    set_cr(0x31, 0x00);
    set_cr(0x6a, 0x00);
    static const uint8_t setup[][3] = {{0, 2, 0x0f}, {0, 4, 0x02}, {1, 5, 0x10}, {1, 6, 0x0e},
                                       {1, 3, 0x00}, {1, 8, 0xff}, {1, 1, 0x00}};
    for (const auto &s : setup) {
        outb(s[0] ? 0x3ce : 0x3c4, s[1]);
        outb(s[0] ? 0x3cf : 0x3c5, s[2]);
        (s[0] ? gr : sr)[s[1]] = s[2];
    }
    set_misc(0x23);
    for (uint32_t a = 0xb8000; a < 0xb9000; a += 4) mem_write(a, 4, rng());
    for (int i = 0; i < steps / 4; i++) {
        int k = (int) rnd(100);
        if (k < 10) {
            // Settings that keep odd/even and leave the latches out.
            static const uint8_t odd_even_regs[] = {0, 1, 4, 5};
            uint8_t g = odd_even_regs[rnd(4)], v = rnd(256);
            if (g == 5) v = (v & 0x60) | 0x10 | (chance(0.5) ? 2 : 0);
            outb(0x3ce, g);
            outb(0x3cf, v);
            gr[g] = v;
        } else if (k < 15) {
            outb(0x3c4, 0x02);
            outb(0x3c5, sr[2] = rnd(16));
        } else
            random_access(true, 0xb8000, 0xb9000);
    }
    std::printf("  %llu line reads, %llu line writes\n", (unsigned long long) tb->ddr.reads,
                (unsigned long long) tb->ddr.writes);
}

// ------------------------------------------------------------ display
// Standard VGA register sets (IBM VGA BIOS mode tables).
struct VgaMode {
    uint8_t misc, seq[5], crtc[25], gc[9], ac[21];
};
const VgaMode MODE_03 = {0x67, {0x03, 0x00, 0x03, 0x00, 0x02},
    {0x5f, 0x4f, 0x50, 0x82, 0x55, 0x81, 0xbf, 0x1f, 0x00, 0x4f, 0x0d, 0x0e, 0x00, 0x00, 0x00, 0x00,
     0x9c, 0x8e, 0x8f, 0x28, 0x1f, 0x96, 0xb9, 0xa3, 0xff},
    {0x00, 0x00, 0x00, 0x00, 0x00, 0x10, 0x0e, 0x00, 0xff},
    {0x00, 0x01, 0x02, 0x03, 0x04, 0x05, 0x14, 0x07, 0x38, 0x39, 0x3a, 0x3b, 0x3c, 0x3d, 0x3e, 0x3f,
     0x0c, 0x00, 0x0f, 0x08, 0x00}};
const VgaMode MODE_12 = {0xe3, {0x03, 0x01, 0x0f, 0x00, 0x06},
    {0x5f, 0x4f, 0x50, 0x82, 0x54, 0x80, 0x0b, 0x3e, 0x00, 0x40, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
     0xea, 0x8c, 0xdf, 0x28, 0x00, 0xe7, 0x04, 0xe3, 0xff},
    {0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x05, 0x0f, 0xff},
    {0x00, 0x01, 0x02, 0x03, 0x04, 0x05, 0x14, 0x07, 0x38, 0x39, 0x3a, 0x3b, 0x3c, 0x3d, 0x3e, 0x3f,
     0x01, 0x00, 0x0f, 0x00, 0x00}};
const VgaMode MODE_13 = {0x63, {0x03, 0x01, 0x0f, 0x00, 0x0e},
    {0x5f, 0x4f, 0x50, 0x82, 0x54, 0x80, 0xbf, 0x1f, 0x00, 0x41, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
     0x9c, 0x8e, 0x8f, 0x28, 0x40, 0x96, 0xb9, 0xa3, 0xff},
    {0x00, 0x00, 0x00, 0x00, 0x00, 0x40, 0x05, 0x0f, 0xff},
    {0x00, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08, 0x09, 0x0a, 0x0b, 0x0c, 0x0d, 0x0e, 0x0f,
     0x41, 0x00, 0x0f, 0x00, 0x00}};
const VgaMode MODE_0D = {0x63, {0x03, 0x09, 0x0f, 0x00, 0x06},
    {0x2d, 0x27, 0x28, 0x90, 0x2b, 0x80, 0xbf, 0x1f, 0x00, 0xc0, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
     0x9c, 0x8e, 0x8f, 0x14, 0x00, 0x96, 0xb9, 0xe3, 0xff},
    {0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x05, 0x0f, 0xff},
    {0x00, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x10, 0x11, 0x12, 0x13, 0x14, 0x15, 0x16, 0x17,
     0x01, 0x00, 0x0f, 0x00, 0x00}};
const VgaMode MODE_04 = {0x63, {0x03, 0x09, 0x03, 0x00, 0x02},
    {0x2d, 0x27, 0x28, 0x90, 0x2b, 0x80, 0xbf, 0x1f, 0x00, 0xc1, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
     0x9c, 0x8e, 0x8f, 0x14, 0x00, 0x96, 0xb9, 0xa2, 0xff},
    {0x00, 0x00, 0x00, 0x00, 0x00, 0x30, 0x0f, 0x00, 0xff},
    {0x00, 0x13, 0x15, 0x17, 0x02, 0x04, 0x06, 0x07, 0x10, 0x11, 0x12, 0x13, 0x14, 0x15, 0x16, 0x17,
     0x01, 0x00, 0x03, 0x00, 0x00}};

void load_mode(const VgaMode &m) {
    set_misc(m.misc);
    for (int i = 0; i < 5; i++) { outb(0x3c4, i); outb(0x3c5, m.seq[i]); }
    set_cr(0x11, 0x00);
    for (int i = 0; i < 25; i++) set_cr(i, m.crtc[i]);
    for (int i = 0; i < 9; i++) { outb(0x3ce, i); outb(0x3cf, m.gc[i]); }
    uint8_t r;
    inb_pair(0x3da, &r);
    for (int i = 0; i < 21; i++) { outb(0x3c0, i); outb(0x3c0, m.ac[i]); }
    outb(0x3c0, 0x20);
    for (int i : {0x31, 0x32, 0x3a, 0x43, 0x51, 0x5d, 0x5e, 0x67, 0x69, 0x6a}) set_cr(i, 0x00);
}

// CRTC timing for hchars character clocks (even) by lines scan lines, with
// blanking and sync after the display, including CR5D/CR5E. cr9 gives the
// maximum scan line and double scan.
void set_timing(int hchars, int lines, uint8_t cr9) {
    int ht = hchars + 40, hbs = hchars, hbe = hchars + 30, hss = hchars + 8, hse = hchars + 20;
    int vt = lines + 30 - 2, vde = lines - 1, vbs = lines, vbe = lines + 25, vrs = lines + 5, vre = lines + 7;
    int lc = 0x7ff;
    auto bit = [](int v, int b) { return (v >> b) & 1; };
    set_cr(0x11, 0x00);
    set_cr(0x00, (ht - 5) & 0xff);
    set_cr(0x01, (hchars - 1) & 0xff);
    set_cr(0x02, hbs & 0xff);
    set_cr(0x03, 0x80 | (hbe & 0x1f));
    set_cr(0x04, hss & 0xff);
    set_cr(0x05, (bit(hbe, 5) << 7) | (hse & 0x1f));
    set_cr(0x06, vt & 0xff);
    set_cr(0x07, bit(vt, 8) | bit(vde, 8) << 1 | bit(vrs, 8) << 2 | bit(vbs, 8) << 3 | bit(lc, 8) << 4 |
                 bit(vt, 9) << 5 | bit(vde, 9) << 6 | bit(vrs, 9) << 7);
    set_cr(0x09, cr9 | bit(vbs, 9) << 5 | bit(lc, 9) << 6);
    set_cr(0x10, vrs & 0xff);
    set_cr(0x11, 0x20 | (vre & 0x0f));
    set_cr(0x12, vde & 0xff);
    set_cr(0x15, vbs & 0xff);
    set_cr(0x16, vbe & 0xff);
    set_cr(0x18, lc & 0xff);
    set_cr(0x5d, bit(ht - 5, 8) | bit(hchars - 1, 8) << 1 | bit(hbs, 8) << 2 | bit(hss, 8) << 4);
    set_cr(0x5e, bit(vt, 10) | bit(vde, 10) << 1 | bit(vbs, 10) << 2 | bit(vrs, 10) << 4 | bit(lc, 10) << 6);
}

// The CRTC offset: CR13, with bits 9-8 in CR51 bits 5-4.
void set_offset(int offset) {
    set_cr(0x13, offset & 0xff);
    set_cr(0x51, (st.cr[0x51] & ~0x30) | ((offset >> 8 & 3) << 4));
}

// An enhanced mode: chain 4, GR5 bit 6 and CR3A bit 4, CR67 colour mode.
// With gr5_clear, GR5 bit 6 is cleared first, as S3's BIOS leaves it in its
// 800x600 and wider modes: CR3A bit 4 alone selects the 8-bit pixels (86Box
// sets GR5 bit 6 when CR3A bit 4 is written).
void enhanced_mode(int hchars, int lines, int offset, uint8_t cr67, bool gr5_clear = false) {
    load_mode(MODE_13);
    if (gr5_clear) { outb(0x3ce, 0x05); outb(0x3cf, 0x00); }
    set_timing(hchars, lines, 0x00);
    set_cr(0x14, 0x00);
    set_cr(0x17, 0xe3);
    set_offset(offset);
    set_cr(0x31, 0x08);
    set_cr(0x3a, 0x10);
    set_cr(0x67, cr67);
}

// Video memory written behind both sides' backs, for modes the core and
// 86Box lay out alike (chain 4, planar, packed).
// Posted writes still on their way to memory are waited for first, or they
// would land on top.
void backdoor_fill(uint32_t start, uint32_t bytes) {
    int quiet = 0;
    auto writing = [] {
        for (const Ddr3::Req &r : tb->ddr.queue)
            if (r.we) return true;
        return tb->top->mem_stb && tb->top->mem_we;
    };
    for (uint64_t limit = tb->cycle + 1000000; quiet < 256 && tb->cycle < limit; tb->tick())
        quiet = writing() ? 0 : quiet + 1;
    CHECK(quiet == 256, "memory never went quiet before a backdoor fill");
    uint8_t *ref = ref_vram();
    for (uint32_t a = start; a < start + bytes && a < VRAM_BYTES; a++)
        tb->ddr.mem[a] = ref[a] = (uint8_t) rng();
}

uint8_t dac[256][3];
void random_dac() {
    outb(0x3c6, 0xff);
    outb(0x3c8, 0x00);
    for (int i = 0; i < 256 * 3; i++) outb(0x3c9, dac[i / 3][i % 3] = rnd(64));
}
uint32_t dac_rgb(int i) {
    auto level = [](int v) { return (uint32_t) (v * 255 / 63); };
    return level(dac[i][0]) << 16 | level(dac[i][1]) << 8 | level(dac[i][2]);
}

// The text cursor as the IBM VGA draws it: its scan lines in the
// foreground colour. 86Box swaps foreground and background there instead.
struct TextCursor {
    bool on = false;
    int column, row, start, end, dots, height;
    uint32_t foreground;
};

// A font in plane 2 through planar CPU writes, as the BIOS loads it.
void load_font(int chars_high) {
    outb(0x3c4, 0x02); outb(0x3c5, 0x04);
    outb(0x3c4, 0x04); outb(0x3c5, 0x06);
    outb(0x3ce, 0x04); outb(0x3cf, 0x02);
    outb(0x3ce, 0x05); outb(0x3cf, 0x00);
    outb(0x3ce, 0x06); outb(0x3cf, 0x04);
    for (int c = 0; c < 256; c++)
        for (int s = 0; s < chars_high; s += 4)
            mem_write(0xa0000 + c * 32 + s, 4, rng());
    if (std::getenv("VIRGE_DEBUG")) {
        tb->run(500);
        const uint8_t *r = ref_vram();
        int shown = 0;
        for (uint32_t a = 0; a < 0x10000 * 4; a++)
            if (tb->ddr.mem[a] != r[a] && shown++ < 5) std::printf("font load: %05x core %02x 86Box %02x\n", a, tb->ddr.mem[a], r[a]);
    }
}

// Shows one frame with the current settings, from the raster position where
// the one before ended: the pixel clock stops behind the last visible pixel,
// so setting up a picture costs no frame. A new start address takes effect
// with the CRTC's vertical retrace, which follows HDMI's blanking.
void show_frame(const char *name, int blink) {
    auto until = [&](auto condition, const char *what) {
        for (uint64_t start = tb->cycle; !condition(); tb->tick())
            if (tb->cycle - start > 10000000) { CHECK(false, "%s: %s", name, what); return; }
    };
    if (!tb->pixels && !tb->frames) {
        tb->py = VIEW_H - 2;
        tb->start_pixels();
    }
    tb->pixels = true;
    until([] { return tb->py >= VIEW_H; }, "the last frame does not end");
    until([] { return tb->top->rootp->virge__DOT__vga_regs__DOT__vsync_event; }, "no vertical retrace");
    if (blink >= 0) tb->top->rootp->FRAME_COUNTER = (blink - 1) & 31;
    until([] { return tb->py == 0; }, "the blanking does not end");
    until([] { return tb->py == VIEW_H - 1 && tb->px > VIEW_W + 4; }, "the frame does not end");
    tb->pixels = false;
}

// Where display.sv puts a picture on the screen: 4:3, or with square pixels.
struct View { int left, top, width, height; };
View expected_view(int width, int height, bool square) {
    int64_t aspect_width = square ? width : 4, aspect_height = square ? height : 3;
    // display.sv takes the shape of the screen from the VIC, or has square pixels.
    int64_t shown = aspect_width * (video->vic == 3 ? 9 : VIEW_H), screen = aspect_height * (video->vic == 3 ? 16 : VIEW_W);
    View view = {0, 0, VIEW_W, VIEW_H};
    if (shown < screen) view.width = (2 * VIEW_W * shown + screen) / (2 * screen);
    else view.height = (2 * VIEW_H * screen + shown) / (2 * shown);
    view.left = (VIEW_W - view.width) / 2;
    view.top = (VIEW_H - view.height) / 2;
    return view;
}

// Scales a picture as the display does without a filter, and compares.
long wrong_pixels(const char *name, const uint32_t *source, int width, int height, View view, bool print) {
    long bad = 0;
    for (int y = 0; y < VIEW_H; y++)
        for (int x = 0; x < VIEW_W; x++) {
            int from_left = x - view.left, from_top = y - view.top;
            uint32_t want = 0, got = tb->picture[y * VIEW_W + x];
            if (width && from_left >= 0 && from_left < view.width && from_top >= 0 && from_top < view.height)
                want = source[from_top * height / view.height * width + from_left * width / view.width] & 0xffffff;
            if (got != want && bad++ < 6 && print)
                CHECK(false, "%s: pixel %d,%d core %06x reference %06x", name, x, y, got, want);
        }
    return bad;
}

void write_picture(const std::string &file) {
    FILE *f = std::fopen(file.c_str(), "wb");
    CHECK(f, "cannot write %s", file.c_str());
    if (!f) return;
    std::fprintf(f, "P6 %d %d 255\n", VIEW_W, VIEW_H);
    for (uint32_t c : tb->picture)
        for (int shift : {16, 8, 0}) std::fputc(c >> shift & 255, f);
    std::fclose(f);
}

// Shows the picture that is set up and compares it with 86Box's. The source
// is width x height (the CRTC's pixels and scan lines), and 86Box draws it kx
// times as wide. Scan lines that repeat are merged to one row before scaling.
// blink sets the frame counter, whose bit 4 blinks characters and bit 3 the
// cursor. VIRGE_ONLY=<text> checks only the pictures whose names contain it,
// VIRGE_DUMP=<file> takes the last one that differs.
void compare_frame(const char *name, int width, int height, int kx, bool packed,
                   TextCursor cursor = TextCursor(), int blink = -1) {
    static std::vector<uint32_t> reference(2048 * 1536);
    const char *only = std::getenv("VIRGE_ONLY");
    bool chars_hidden = blink & 16, cursor_on = !(blink & 8);
    int phase = -1;
    for (int p = 0; p < 128 && phase < 0; p++)
        if (((p & 16) != 0) == chars_hidden && (((p - 1) & 16) != 0) == cursor_on) phase = p;
    // The reference is always drawn, since this can change its state. It does
    // not know interlaced pictures: that one must look like the one before.
    bool off = std::strstr(name, "screen off");
    if (!std::strstr(name, "interlaced") && !off) {
        ref_set_blink_phase(phase);
        int w = 0, h = 0, error = ref_render_frame(reference.data(), 2048, 1536, &w, &h);
        CHECK(!error && w == width * kx && h == height, "%s: reference picture %dx%d, expected %dx%d (error %d)", name,
              w, h, width * kx, height, error);
        if (error) return;
    }
    if (only && !std::strstr(name, only)) return;

    bool counts_scans = !std::strncmp(name, "text", 4) || !std::strncmp(name, "CGA", 3);
    int merged = (st.cr[9] & 0x80 ? 2 : 1) * (counts_scans ? 1 : (st.cr[9] & 31) + 1);
    int rows = off ? 0 : (height + merged - 1) / merged;
    std::vector<uint32_t> source;
    for (int row = 0; row < rows; row++)
        for (int x = 0; x < width; x++) {
            int y = row * merged;
            uint32_t color = reference[y * width * kx + x * kx];
            if (cursor.on && cursor_on && x / cursor.dots == cursor.column && y / cursor.height == cursor.row &&
                y % cursor.height >= cursor.start && y % cursor.height <= cursor.end)
                color = cursor.foreground;
            source.push_back(color);
        }
    show_frame(name, blink);
    if (tb->top->underrun) {
        // Only the slow memory is slower than the board's, and may be too slow.
        CHECK(slow_memory, "%s: the display ran out of data", name);
        std::printf("  %s: the memory is too slow, not compared\n", name);
        tb->top->display_restart = tb->top->pixel_reset = 1;
        tb->run(2000);
        tb->top->display_restart = tb->top->pixel_reset = 0;
        return;
    }
    long bad = wrong_pixels(name, source.data(), off ? 0 : width, rows, expected_view(width, height, packed && width >= 1280), true);
    if (bad && getenv("VIRGE_DUMP")) write_picture(getenv("VIRGE_DUMP"));
    std::printf("  %s: %dx%d on %s %s\n", name, width, height, video->name, bad ? "differs" : "matches");
}

// The hardware cursor (databook 15.5) at random, over a picture of
// width x height: its pattern is whatever the random fill left in a random
// 1 KiB segment, so every AND/XOR combination shows. Now and then it hangs
// over the right or bottom edge, starts part way into its pattern, takes a
// fourth colour byte (lost) or is moved without the CR48 write that makes
// a move take effect.
void hw_cursor(int width, int height) {
    bool x11 = chance(0.5);
    int x = chance(0.25) ? width - 1 - (int) rnd(48) : (int) rnd(width - 63);
    int y = chance(0.25) ? height - 1 - (int) rnd(48) : (int) rnd(height - 63);
    int xoff = chance(0.3) ? (int) rnd(64) : 0, yoff = chance(0.3) ? (int) rnd(64) : 0;
    uint32_t segment = rnd(4096);
    for (uint8_t stack : {0x4a, 0x4b}) {
        get_cr(0x45);
        for (int i = 0; i < (chance(0.3) ? 4 : 3); i++) set_cr(stack, rng());
    }
    set_cr(0x55, (st.cr[0x55] & ~0x10) | (x11 ? 0x10 : 0));
    set_cr(0x46, x >> 8);
    set_cr(0x47, x & 0xff);
    set_cr(0x49, y & 0xff);
    set_cr(0x4e, xoff);
    set_cr(0x4f, yoff);
    set_cr(0x4c, segment >> 8);
    set_cr(0x4d, segment & 0xff);
    set_cr(0x48, y >> 8);
    bool moved = chance(0.3);
    if (moved) {
        set_cr(0x46, rnd(8));
        set_cr(0x47, rng());
        set_cr(0x49, rng());
    }
    set_cr(0x45, st.cr[0x45] | 0x01);
    std::printf("  cursor %s at %d,%d from %d,%d, pattern at %06x%s\n", x11 ? "X11" : "MS-Windows", x, y, xoff, yoff,
                segment << 10, moved ? ", moved without CR48" : "");
}

// Display formats against 86Box's renderer.
void prepare_pictures() {
    enable_card();
    open_locks();
    outb(0x3c3, 0x01);
    // The linear window stays off: with it on, 86Box treats the VGA
    // aperture as a plain frame buffer in every mode.
    set_cr(0x58, 0x00);
    random_dac();
}

void test_display() {
    prepare_pictures();

    // Text, 80x25 with 9-dot characters, blink and line graphics.
    load_mode(MODE_03);
    load_font(16);
    outb(0x3c4, 0x02); outb(0x3c5, 0x03);
    outb(0x3c4, 0x04); outb(0x3c5, 0x02);
    outb(0x3ce, 0x04); outb(0x3cf, 0x00);
    outb(0x3ce, 0x05); outb(0x3cf, 0x10);
    outb(0x3ce, 0x06); outb(0x3cf, 0x0e);
    for (uint32_t a = 0xb8000; a < 0xb8000 + 80 * 25 * 2; a += 4) mem_write(a, 4, rng());
    set_cr(0x0a, 0x0d);
    set_cr(0x0b, 0x0e);
    set_cr(0x0e, 0x01);
    set_cr(0x0f, 0x23);
    TextCursor cursor;
    cursor.on = true;
    cursor.column = 0x123 % 80;
    cursor.row = 0x123 / 80;
    cursor.start = 0x0d;
    cursor.end = 0x0e;
    cursor.dots = 9;
    cursor.height = 16;
    tb->run(500);
    // MODE_03's attribute palette and colour select: AR(n) bits 5-0, AR14 0.
    cursor.foreground = dac_rgb(MODE_03.ac[tb->ddr.mem[0x123 * 4 + 1] & 15] & 0x3f);
    compare_frame("text 80x25, cursor and blinking characters shown", 720, 400, 1, false, cursor, 0);
    compare_frame("text 80x25, both hidden", 720, 400, 1, false, cursor, 24);
    if (std::getenv("VIRGE_DEBUG")) {
        const uint8_t *r = ref_vram();
        std::printf("core cell 0: %02x %02x, cell 1: %02x %02x; 86Box vram: %02x %02x %02x %02x %02x %02x %02x %02x\n",
                    tb->ddr.mem[0], tb->ddr.mem[1], tb->ddr.mem[4], tb->ddr.mem[5], r[0], r[1], r[2], r[3], r[4], r[5], r[6], r[7]);
        int c = tb->ddr.mem[0];
        std::printf("core font %02x row 0: %02x, 86Box %02x\n", c, tb->ddr.mem[c * 128 + 2], r[c * 128 + 2]);
    }

    // 640x480x16 planar, data in all four planes.
    load_mode(MODE_12);
    backdoor_fill(0, 80 * 480 * 4);
    compare_frame("planar 640x480", 640, 480, 1, false);

    // Split screen at line 100, a start address, byte and pixel panning.
    set_cr(0x18, 100);
    set_cr(0x07, (st.cr[0x07] & ~0x10));
    set_cr(0x09, (st.cr[0x09] & ~0x40));
    set_cr(0x0c, 0x01);
    set_cr(0x0d, 0x40);
    set_cr(0x08, 0x20);
    {
        uint8_t r;
        inb_pair(0x3da, &r);
        outb(0x3c0, 0x33);
        outb(0x3c0, 0x03);
        outb(0x3c0, 0x20);
    }
    compare_frame("planar 640x480, split, start, panning", 640, 480, 1, false);

    // CR32 bit 6: rows wrap inside 256 KiB, here from a start address
    // 128 bytes below its end, so that the first row does. The modes with
    // less lines always show that one.
    load_mode(MODE_12);
    backdoor_fill(0, 0x40000);
    set_cr(0x32, 0x40);
    set_cr(0x0c, 0xff);
    set_cr(0x0d, 0xe0);
    compare_frame("planar 640x480, rows wrap at 256 KiB", 640, 480, 1, false);
    set_cr(0x32, 0x00);

    // 320x200x16 planar, pixels doubled.
    load_mode(MODE_0D);
    compare_frame("planar 320x200", 320, 400, 2, false);

    // 320x200x4 CGA, through the CPU (odd/even).
    load_mode(MODE_04);
    for (uint32_t a = 0xb8000; a < 0xbc000; a += 4) mem_write(a, 4, rng());
    compare_frame("CGA 320x200", 320, 400, 2, false);

    // 320x200x256.
    load_mode(MODE_13);
    backdoor_fill(0, 0x10000);
    outb(0x3c6, 0x3c);
    // The hardware cursor stays off in VGA modes, even enabled.
    hw_cursor(320, 400);
    compare_frame("VGA 320x200x256, DAC mask 3Ch, cursor enabled", 320, 400, 2, true);
    outb(0x3c6, 0xff);

    // Enhanced modes, with the DCLK PLL at 14.318 MHz * 21/3 = 100 MHz so
    // the CRTC's frames stay short.
    backdoor_fill(0, 0x400000);
    outb(0x3c4, 0x12); outb(0x3c5, 0x01);
    outb(0x3c4, 0x13); outb(0x3c5, 0x13);
    enhanced_mode(80, 480, 80, 0x00);
    hw_cursor(640, 480);
    compare_frame("640x480x8", 640, 480, 1, true);
    enhanced_mode(128, 768, 128, 0x00);
    hw_cursor(1024, 768);
    compare_frame("1024x768x8", 1024, 768, 1, true);
    enhanced_mode(160, 1024, 160, 0x00);
    hw_cursor(1280, 1024);
    compare_frame("1280x1024x8", 1280, 1024, 1, true);
    // The same picture interlaced (CR42 bit 5), 512 lines to a field.
    enhanced_mode(160, 512, 160, 0x00);
    set_cr(0x42, 0x20);
    compare_frame("1280x1024x8 interlaced", 1280, 1024, 1, true);
    set_cr(0x42, 0x00);
    enhanced_mode(200, 600, 200, 0x50);
    hw_cursor(800, 600);
    compare_frame("800x600x16", 800, 600, 1, true);
    enhanced_mode(160, 480, 160, 0x30);
    hw_cursor(640, 480);
    compare_frame("640x480x15", 640, 480, 1, true);
    enhanced_mode(100, 600, 100, 0x00, true);
    hw_cursor(800, 600);
    compare_frame("800x600x8, GR5 bit 6 clear", 800, 600, 1, true);
    enhanced_mode(200, 600, 200, 0x50, true);
    hw_cursor(800, 600);
    compare_frame("800x600x16, GR5 bit 6 clear", 800, 600, 1, true);
    enhanced_mode(80, 480, 240, 0x70);
    hw_cursor(640, 480);
    compare_frame("640x480x24", 640, 480, 1, true);
    enhanced_mode(80, 480, 320, 0xd0);
    hw_cursor(640, 480);
    compare_frame("640x480x32", 640, 480, 1, true);
    enhanced_mode(200, 1200, 200, 0x00);
    hw_cursor(1600, 1200);
    compare_frame("1600x1200x8", 1600, 1200, 1, true);
    // Double scan, and the start address bits 19-16 from CR69.
    enhanced_mode(80, 400, 96, 0x00);
    set_cr(0x09, st.cr[0x09] | 0x80);
    set_cr(0x69, 0x02);
    set_cr(0x0c, 0x12);
    set_cr(0x0d, 0x34);
    hw_cursor(640, 400);
    compare_frame("640x200x8 double scan, start 21234h", 640, 400, 1, true);
    // Start address bits 19-16 from CR51 bits 1-0 and CR31 bits 5-4: 6h.
    enhanced_mode(80, 480, 80, 0x00);
    set_cr(0x31, st.cr[0x31] | 0x20);
    set_cr(0x51, (st.cr[0x51] & ~0x03) | 0x01);
    hw_cursor(640, 480);
    compare_frame("640x480x8, start 60000h from CR31 and CR51", 640, 480, 1, true);
    // CR43 bit 7: the horizontal counter doubled.
    enhanced_mode(40, 480, 80, 0x00);
    set_cr(0x43, 0x80);
    hw_cursor(640, 480);
    compare_frame("640x480x8 with CR43 bit 7", 640, 480, 1, true);

    // The primary stream (CR67 bits 3-2 = 11b). The secondary stream stays
    // off in 86Box: its window starts left of the primary's.
    // CR67's colour mode matches the stream's format, as drivers set it; the
    // hardware cursor's colours take that format.
    auto stream = [&](const char *name, int format, int width, int height, uint32_t fb, int stride, bool fb1) {
        static const uint8_t color_mode[8] = {0x00, 0x00, 0x00, 0x30, 0x00, 0x50, 0x70, 0xd0};
        enhanced_mode((width / 8 + 1) & ~1, height, 80, color_mode[format] | 0x0c);
        mem_write(mmio_addr(0x81a0), 4, 0x01000000);
        mem_write(mmio_addr(0x81f0), 4, 0x00010001);
        mem_write(mmio_addr(0x81f8), 4, 0x00000000);
        mem_write(mmio_addr(0x8180), 4, (uint32_t) format << 24);
        mem_write(mmio_addr(0x81c0), 4, fb1 ? 0x3c0000 : fb);
        mem_write(mmio_addr(0x81c4), 4, fb1 ? fb : 0x3c0000);
        mem_write(mmio_addr(0x81c8), 4, stride);
        mem_write(mmio_addr(0x81cc), 4, fb1 ? 1 : 0);
        mem_write(mmio_addr(0x81f4), 4, (uint32_t) (width - 1) << 16 | height);
        hw_cursor(width, height);
        compare_frame(name, width, height, 1, true);
    };
    stream("stream 640x480x8", 0, 640, 480, 0x010000, 704, false);
    stream("stream 640x480x15", 3, 640, 480, 0x020000, 1280, false);
    stream("stream 800x600x16", 5, 800, 600, 0x040000, 1600, true);
    stream("stream 640x480x24", 6, 640, 480, 0x080000, 1920, false);
    stream("stream 640x480x32", 7, 640, 480, 0x100000, 2560, true);
    stream("stream 1024x768x16", 5, 1024, 768, 0x000000, 2048, false);
    set_cr(0x67, 0x00);
    set_cr(0x45, 0x00);
}

// A real program captured on 86Box (sim/virge_capture.py, sim/virge_capture.c),
// played into the core: video memory as it was at the snapshot goes into
// the DDR3 model, then every bus access of the trace goes to the core in
// order, starting with the register writes that restore the card's state.
// Writes go in as captured. Reads go in once (a driver's run of identical
// polls is one read), except reads of the DAC data port, which step its
// index each time. A read of MM8504 that found the S3d engine idle waits
// until the core's is too, so the program never runs ahead of the engine as
// it did not on 86Box. At each frame whose picture 86Box saved, the core's
// display shows one frame and the picture is compared with 86Box's, scaled
// as compare_frame() scales it; the core's goes to <out>/core_<frame>.ppm.
// Differences are counted, not failures: they are what this is for.
//
// VIRGE_REPLAY=<capture dir> (trace.bin, vram.bin, frames.bin),
// VIRGE_REPLAY_OUT=<dir> (default <capture dir>/replay),
// VIRGE_REPLAY_EVERY=<n> grabs every n-th saved picture (default 1),
// VIRGE_REPLAY_PICTURES=<n> stops after n pictures.
struct CapRec { uint8_t type, size; uint16_t count; uint32_t addr, data; };
static_assert(sizeof(CapRec) == 12, "capture record");
enum { CAP_MEM_W = 1, CAP_MEM_R, CAP_IO_W, CAP_IO_R, CAP_CFG_W, CAP_CFG_R, CAP_FRAME, CAP_MMIO_W, CAP_MMIO_R };

uint32_t replay_access(Space space, uint32_t a, int size, bool we, uint32_t d) {
    if ((a & 3) + size > 4) {
        uint32_t r = 0;
        for (int i = 0; i < size; i++) r |= replay_access(space, a + i, 1, we, d >> 8 * i & 0xff) << 8 * i;
        return r;
    }
    uint32_t r = tb->access(space, a & ~3u, lane_mask(a, size), we, d << (a & 3) * 8);
    return we ? 0 : (uint32_t) (((uint64_t) r >> (a & 3) * 8) & ((1ull << 8 * size) - 1));
}

void set_attribute(int index, uint8_t value) {
    uint8_t ignored;
    inb_pair(0x3da, &ignored);
    outb(0x3c0, index | 0x20);
    outb(0x3c0, value);
}

void set_split(int line) {
    set_cr(0x18, line & 0xff);
    set_cr(0x07, (st.cr[0x07] & ~0x10) | (line >> 8 & 1) << 4);
    set_cr(0x09, (st.cr[0x09] & ~0x40) | (line >> 9 & 1) << 6);
    set_cr(0x5e, (st.cr[0x5e] & ~0x40) | (line >> 10 & 1) << 6);
}

void set_start(uint32_t address) {
    set_cr(0x0c, address >> 8 & 0xff);
    set_cr(0x0d, address & 0xff);
    set_cr(0x69, address >> 16);
}

// The pointer of hw_cursor(), at a given place
void set_pointer(int x, int y, int first_column, int first_row, int pattern) {
    set_cr(0x46, x >> 8);
    set_cr(0x47, x & 0xff);
    set_cr(0x49, y & 0xff);
    set_cr(0x4e, first_column);
    set_cr(0x4f, first_row);
    set_cr(0x4c, pattern >> 8);
    set_cr(0x4d, pattern & 0xff);
    set_cr(0x48, y >> 8);                                   // Takes effect with this one
    set_cr(0x45, st.cr[0x45] | 0x01);
}

const VgaMode MODE_06 = {0x63, {0x03, 0x01, 0x01, 0x00, 0x06},
    {0x5f, 0x4f, 0x50, 0x82, 0x54, 0x80, 0xbf, 0x1f, 0x00, 0xc1, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
     0x9c, 0x8e, 0x8f, 0x28, 0x00, 0x96, 0xb9, 0xc2, 0xff},
    {0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x0d, 0x00, 0xff},
    {0x00, 0x17, 0x17, 0x17, 0x17, 0x17, 0x17, 0x17, 0x17, 0x17, 0x17, 0x17, 0x17, 0x17, 0x17, 0x17,
     0x01, 0x00, 0x01, 0x00, 0x00}};

// Corners of the registers and of memory.
void test_pictures() {
    TextCursor none;
    prepare_pictures();
    set_cr(0x45, 0x00);

    // Text. The memory is written like the planes that 86Box shows.
    auto text = [&](uint8_t clocking, uint8_t ac_mode) {
        load_mode(MODE_03);
        outb(0x3c4, 0x01); outb(0x3c5, clocking);
        set_attribute(0x10, ac_mode);
        set_attribute(0x13, clocking & 1 ? 0 : 8);
        if (clocking & 1) set_misc(0x63);
    };
    load_mode(MODE_03);
    load_font(16);
    for (uint32_t a = 0xa2000; a < 0xa6000; a += 4) mem_write(a, 4, rng());    // Fonts 1 and 2
    outb(0x3c4, 0x02); outb(0x3c5, 0x03);
    outb(0x3c4, 0x04); outb(0x3c5, 0x02);
    outb(0x3ce, 0x04); outb(0x3cf, 0x00);
    outb(0x3ce, 0x05); outb(0x3cf, 0x10);
    outb(0x3ce, 0x06); outb(0x3cf, 0x0e);
    for (uint32_t a = 0xb8000; a < 0xc0000; a += 4) mem_write(a, 4, rng());
    tb->run(2000);
    auto text_cursor = [&](int cell, int start, int end, int dots) {
        set_cr(0x0a, start); set_cr(0x0b, end); set_cr(0x0e, cell >> 8); set_cr(0x0f, cell & 0xff);
        uint8_t attribute = tb->ddr.mem[cell * 4 + 1];
        TextCursor c;
        c.on = true;
        c.column = cell % 80; c.row = cell / 80; c.start = start; c.end = end; c.dots = dots; c.height = 16;
        c.foreground = dac_rgb(MODE_03.ac[attribute & 15] & 0x3f);
        return c;
    };
    text(0x01, 0x08);
    compare_frame("text 8 dots, cursor in the first cell", 640, 400, 1, false, text_cursor(0, 0, 15, 8), 16);
    compare_frame("text 8 dots, cursor in the last cell", 640, 400, 1, false, text_cursor(1999, 3, 6, 8), 16);
    compare_frame("text 8 dots, only the cursor hidden", 640, 400, 1, false, text_cursor(1999, 3, 6, 8), 8);
    text(0x00, 0x00);                                       // Ninth dot empty, no blinking
    compare_frame("text without line graphics and blinking", 720, 400, 1, false, text_cursor(79, 13, 14, 9), 0);
    text(0x00, 0x0c);
    outb(0x3c4, 0x03); outb(0x3c5, 0x21);                   // Attribute bit 3 picks font 1, and stays in the colour
    compare_frame("text with two fonts", 720, 400, 1, false, text_cursor(170, 13, 14, 9), 0);
    set_attribute(0x12, 0x07);                              // As programs do to get the same colours for both
    set_cr(0x0a, 0x20);
    compare_frame("text with two fonts and 8 colours", 720, 400, 1, false, none, 0);
    text(0x00, 0x2c);
    set_cr(0x0a, 0x20);
    set_cr(0x08, 0x05);                                     // Smooth scrolling
    set_attribute(0x13, 0x03);
    set_start(0x0123);
    set_split(299);
    compare_frame("text scrolled by 5 lines and 4 dots, split unpanned", 720, 400, 1, false, none, 0);
    set_attribute(0x10, 0x0c);
    set_attribute(0x13, 0x06);
    compare_frame("text scrolled by 5 lines and 7 dots, split panned", 720, 400, 1, false, none, 0);

    // Planar and CGA
    load_mode(MODE_12);
    backdoor_fill(0, 0x400000);
    set_attribute(0x10, 0x81);
    set_attribute(0x14, 0x09);
    set_attribute(0x12, 0x0b);
    compare_frame("planar, 3 planes, colour select", 640, 480, 1, false);
    load_mode(MODE_12);
    set_cr(0x09, st.cr[0x09] | 0x02);                       // Rows of 3 scan lines, from the second on
    set_cr(0x08, 0x01);
    set_attribute(0x13, 0x05);
    compare_frame("planar 640x160, rows of 3 lines, scrolled", 640, 480, 1, false);
    load_mode(MODE_06);
    compare_frame("CGA 640x200, one bit", 640, 400, 1, false);

    // 256 colours
    load_mode(MODE_13);
    set_split(199);
    set_start(0x0321);
    set_attribute(0x10, 0x61);
    set_attribute(0x13, 0x04);
    compare_frame("VGA 320x200x256, split, panned by 2", 320, 400, 2, true);
    load_mode(MODE_13);
    set_cr(0x09, 0xc1);
    compare_frame("VGA 320x100x256, double scan of 2 lines", 320, 400, 2, true);
    load_mode(MODE_13);
    set_cr(0x09, 0x40);                                     // As in mode X with 400 lines
    compare_frame("VGA 320x400x256", 320, 400, 2, true);
    load_mode(MODE_13);
    set_cr(0x09, 0x44);                                     // 400 lines do not divide by 5 and 3
    set_cr(0x12, 0x84);
    compare_frame("VGA 320x79x256, rows of 5 lines", 320, 389, 2, true);

    // Corners of the pointer
    auto enhanced = [&](int width, int height, int bytes, uint8_t cr67) {
        bool wide = bytes == 2;                             // Characters have 4 pixels
        enhanced_mode(width / (wide ? 4 : 8), height, width * bytes / 8, cr67);
    };
    enhanced(640, 480, 1, 0x00);
    set_pointer(0, 0, 40, 20, 77);
    compare_frame("640x480x8, pointer over the top left corner", 640, 480, 1, true);
    set_pointer(639, 0, 0, 63, 1234);
    compare_frame("640x480x8, pointer over the top right corner", 640, 480, 1, true);
    set_pointer(0, 479, 63, 0, 4095);
    compare_frame("640x480x8, pointer over the bottom left corner", 640, 480, 1, true);
    enhanced(800, 600, 2, 0x50);
    set_pointer(767, 567, 0, 0, 2048);
    compare_frame("800x600x16, pointer over the bottom right corner", 800, 600, 1, true);

    // Many bytes per row, and pictures of the size of the screen
    enhanced(1280, 720, 2, 0x50);
    hw_cursor(1280, 720);
    compare_frame("1280x720x16", 1280, 720, 1, true);
    enhanced(1920, 1080, 1, 0x00);
    hw_cursor(1920, 1080);
    compare_frame("1920x1080x8", 1920, 1080, 1, true);
    enhanced(1024, 768, 4, 0xd0);
    hw_cursor(1024, 768);
    compare_frame("1024x768x32", 1024, 768, 1, true);
    enhanced(1024, 768, 1, 0x00);
    set_split(400);
    set_start(0x23451);
    compare_frame("1024x768x8, split", 1024, 768, 1, true);
    set_cr(0x45, 0x00);

    load_mode(MODE_13);
    uint8_t ignored;
    inb_pair(0x3da, &ignored);
    outb(0x3c0, 0x00);                                      // Without bit 5, the screen is off
    compare_frame("screen off", 320, 400, 2, true);
}

#ifndef DISPLAY_TB
void test_replay() {
    const char *dir = std::getenv("VIRGE_REPLAY");
    CHECK(dir, "VIRGE_REPLAY names no capture directory");
    if (!dir) return;
    std::string out = std::getenv("VIRGE_REPLAY_OUT") ? std::getenv("VIRGE_REPLAY_OUT") : std::string(dir) + "/replay";
    int every = std::getenv("VIRGE_REPLAY_EVERY") ? std::atoi(std::getenv("VIRGE_REPLAY_EVERY")) : 1;
    long limit = std::getenv("VIRGE_REPLAY_PICTURES") ? std::atol(std::getenv("VIRGE_REPLAY_PICTURES")) : -1;
    auto open = [&](const char *name) {
        FILE *f = std::fopen((std::string(dir) + "/" + name).c_str(), "rb");
        CHECK(f, "%s/%s missing", dir, name);
        return f;
    };
    FILE *f = open("vram.bin");
    if (!f) return;
    CHECK(std::fread(tb->ddr.mem.data(), 1, VRAM_BYTES, f) == VRAM_BYTES, "vram.bin short");
    std::fclose(f);
    f = open("trace.bin");
    if (!f) return;
    std::fseek(f, 0, SEEK_END);
    std::vector<CapRec> trace(std::ftell(f) / sizeof(CapRec));
    std::fseek(f, 0, SEEK_SET);
    CHECK(std::fread(trace.data(), sizeof(CapRec), trace.size(), f) == trace.size(), "trace.bin short");
    std::fclose(f);
    FILE *frames = open("frames.bin");
    if (!frames) return;
    // 86Box saves a picture when it has scanned it, with the frame buffer
    // it took at the start of that frame; a flip since then shows only in
    // the next one. So the core shows its frame where the trace reaches the
    // frame record before the saved one (the first saved one has none: it
    // is the snapshot's own frame).
    std::vector<size_t> grab_at(trace.size(), SIZE_MAX);
    {
        size_t prev = SIZE_MAX;
        long n = 0;
        for (size_t i = 0; i < trace.size(); i++)
            if (trace[i].type == CAP_FRAME) {
                if (trace[i].size == 1 && n++ % every == 0) grab_at[prev == SIZE_MAX ? i : prev] = i;
                prev = i;
            }
    }
    std::vector<uint32_t> core;
    long pending = -1;     // the saved frame record the core's picture is for

    uint64_t accesses = 0, waits = 0, wait_clocks = 0, read_differs[10] = {}, reads[10] = {};
    long grabbed = 0;
    std::vector<uint32_t> ref;
    bool pixels_started = false;
    uint64_t start_clock = tb->cycle;
    for (size_t at = 0; at < trace.size(); at++) {
        const CapRec &r = trace[at];
        if (grab_at[at] != SIZE_MAX && (limit < 0 || grabbed < limit)) {
            // The engine finishes what is queued, then the display shows a
            // whole frame, from vertical blanking (where it takes its
            // settings) on.
            while (!tb->top->rootp->virge__DOT__s3d_empty || tb->top->rootp->virge__DOT__engine_busy) tb->tick();
            if (!pixels_started) tb->start_pixels();
            pixels_started = true;
            tb->pixels = true;
            // (Starting the raster at line 715 shows the same picture as
            // running up to there, at half the cost: the display runs only
            // for these frames, and starts each from the settings.)
            tb->px = 0;
            tb->py = 715;
            tb->next_frame();
            tb->next_frame();
            tb->pixels = false;
            core = tb->picture;
            pending = (long) grab_at[at];
            grabbed++;
        }
        Space space = r.type == CAP_IO_W || r.type == CAP_IO_R ? SPACE_IO
                    : r.type == CAP_CFG_W || r.type == CAP_CFG_R ? SPACE_CONFIG : SPACE_MEMORY;
        switch (r.type) {
        case CAP_MEM_W: case CAP_MMIO_W: case CAP_IO_W: case CAP_CFG_W:
            for (int i = 0; i < r.count; i++) replay_access(space, r.addr, r.size, true, r.data);
            accesses += r.count;
            break;
        case CAP_MEM_R: case CAP_MMIO_R: case CAP_IO_R: case CAP_CFG_R: {
            int n = r.type == CAP_IO_R && (r.addr == 0x3c9) ? r.count : 1;
            uint32_t v = 0;
            for (int i = 0; i < n; i++) v = replay_access(space, r.addr, r.size, false, 0);
            accesses += n;
            // MM8504 bit 13 (byte 8505 bit 5): S3d engine idle.
            uint32_t off = r.addr & 0xffff;
            if (r.type == CAP_MMIO_R && off <= 0x8505 && off + r.size > 0x8505) {
                int sh = 8 * (0x8505 - off);
                if (r.data >> sh & 0x20) {
                    uint64_t t0 = tb->cycle;
                    if (!(v >> sh & 0x20)) waits++;
                    while (!(v >> sh & 0x20) && tb->cycle - t0 < 50000000) {
                        tb->run(16);
                        v = replay_access(space, r.addr, r.size, false, 0);
                    }
                    CHECK(v >> sh & 0x20, "S3d engine never idle at trace record %zu", (size_t) (&r - trace.data()));
                    wait_clocks += tb->cycle - t0;
                }
                break;
            }
            reads[r.type]++;
            if (v != r.data && ++read_differs[r.type] <= 5 && r.type != CAP_IO_R)
                std::printf("  read %s %08x: core %x, 86Box %x\n", r.type == CAP_MEM_R ? "memory" : r.type == CAP_MMIO_R
                            ? "MMIO" : "configuration", r.addr, v, r.data);
            break;
        }
        case CAP_FRAME: {
            if (r.size != 1) break;
            uint32_t hdr[4];
            CHECK(std::fread(hdr, 4, 4, frames) == 4 && hdr[0] == 0x31464356 && hdr[1] == r.addr,
                  "frames.bin out of step at frame %u", r.addr);
            int rw = hdr[2], rh = hdr[3];
            ref.resize((size_t) rw * rh);
            CHECK(std::fread(ref.data(), 4, ref.size(), frames) == ref.size(), "frames.bin short");
            if (pending != (long) at) break;
            pending = -1;
            tb->picture = core;
            long bad = wrong_pixels("", ref.data(), rw, rh, expected_view(rw, rh, rw >= 1280), false);
            char name[64];
            std::snprintf(name, sizeof name, "/core_%06u.ppm", r.addr);
            write_picture(out + name);
            std::printf("  frame %u (%dx%d): %ld of %d pixels differ, %llu clocks in\n", r.addr, rw, rh, bad,
                        VIEW_W * VIEW_H, (unsigned long long) (tb->cycle - start_clock));
            std::fflush(stdout);
            CHECK(!tb->top->underrun, "frame %u: the display ran out of data", r.addr);
            break;
        }
        default:
            CHECK(false, "trace record type %d", r.type);
        }
        if (limit >= 0 && grabbed >= limit && pending < 0) break;
    }
    std::fclose(frames);
    std::printf("  %zu records, %llu accesses, %ld pictures compared; %llu waits for the S3d engine (%llu clocks)\n",
                trace.size(), (unsigned long long) accesses, grabbed, (unsigned long long) waits,
                (unsigned long long) wait_clocks);
    std::printf("  reads that differ from 86Box: memory %llu of %llu, MMIO %llu of %llu, ports %llu of %llu, "
                "configuration %llu of %llu\n",
                (unsigned long long) read_differs[CAP_MEM_R], (unsigned long long) reads[CAP_MEM_R],
                (unsigned long long) read_differs[CAP_MMIO_R], (unsigned long long) reads[CAP_MMIO_R],
                (unsigned long long) read_differs[CAP_IO_R], (unsigned long long) reads[CAP_IO_R],
                (unsigned long long) read_differs[CAP_CFG_R], (unsigned long long) reads[CAP_CFG_R]);
}
#endif

// The vertical retrace against HDMI's: in step with the start of HDMI's
// vertical blanking whatever the mode's own rate, and with emulate_refresh,
// modes faster than HDMI at their own rate.
// Part 1 locked to HDMI, part 2 emulated, part 3 without a retrace, part 4 the
// primary stream's address.
void test_flips();
void test_retrace(int part) {
    if (part == 4) return test_flips();
    enable_card();
    open_locks();
    tb->start_pixels();
    const double hdmi = 1650.0 * 750 / 74.25e6 * 100e6;
    auto retrace = [&](const char *what) {
        uint64_t begin = tb->cycle;
        int line = 0;                                // the CRTC's, just before the retrace
        while (!tb->top->rootp->virge__DOT__vga_regs__DOT__vsync_event && tb->cycle - begin < 4 * hdmi) {
            line = tb->top->rootp->virge__DOT__vga_regs__DOT__vline;
            tb->tick();
        }
        CHECK(tb->cycle - begin < 4 * hdmi, "%s: no vertical retrace", what);
        auto at = std::make_tuple(tb->cycle, int(tb->py), line);
        CHECK(inb_core(0x3da) & 8, "%s: no retrace in 3DA", what);
        return at;
    };
    // The mode has run at least once from a retrace to the next.
    auto settle = [&](const char *what) { for (int i = 0; i < 2; i++) retrace(what); };
    auto expect_hdmi = [&](const char *what, int line) {
        settle(what);
        auto [last, last_py, last_line] = retrace(what);
        auto [next, next_py, next_line] = retrace(what);
        // Within the line the CRTC is on when the blanking starts.
        CHECK(next_py >= 720 && next_py <= 722, "%s: retrace at HDMI line %d", what, next_py);
        CHECK(std::abs(next_line - line) <= 2, "%s: retrace after line %d, expected %d", what, next_line, line);
        CHECK(std::fabs(double(next - last) - hdmi) < 4000, "%s: a frame of %.0f clocks, HDMI's is %.0f", what,
              double(next - last), hdmi);
    };
    auto expect_own = [&](double want, const char *what) {
        settle(what);
        auto begin = std::get<0>(retrace(what));
        double clocks = double(std::get<0>(retrace(what)) - begin);
        CHECK(std::fabs(clocks - want) < want * 0.001, "%s: a frame of %.0f clocks, expected %.0f", what, clocks, want);
    };
    // 800 dots a line at 25.175 MHz.
    auto own = [](int lines) { return lines * 800 / 25.175e6 * 100e6; };
    auto slow_mode = [&] {                           // 640x480 with 735 lines: 43 Hz
        load_mode(MODE_12);
        set_cr(0x11, 0x00);
        set_cr(0x06, 0xdd);
    };
    if (part <= 2) {
        bool emulate = part == 2;
        tb->top->emulate_refresh = emulate;
        load_mode(MODE_12);
        expect_hdmi(emulate ? "60 Hz mode, emulated" : "60 Hz mode", 489);
        load_mode(MODE_13);
        if (emulate) expect_own(own(449), "70 Hz mode, emulated");
        else expect_hdmi("70 Hz mode", 411);
        slow_mode();
        expect_hdmi(emulate ? "43 Hz mode, emulated" : "43 Hz mode", 279);
        return;
    }
    slow_mode();
    // No retrace line in the frame, no retrace.
    set_cr(0x11, 0x00);
    set_cr(0x10, 0xff);
    set_cr(0x07, 0x9f);
    tb->run(1000);
    for (int i = 0; i < int(2 * hdmi); i++) {
        tb->tick();
        CHECK(!tb->top->rootp->virge__DOT__vga_regs__DOT__vsync_event, "a retrace past the end of the frame");
    }
}

// The primary stream's buffer (MM81C0, MM81C4, MM81CC bit 0) changes at the
// vertical retrace that MM8504 reports, as the VGA's start address does. A
// flip after the retrace, still in the blanking, waits for the next one:
// otherwise a program with three buffers would draw into the one on the screen.
void test_flips() {
    prepare_pictures();
    enhanced_mode(80, 480, 320, 0xdc);
    const uint32_t base[3] = {0x080000, 0x200000, 0x340000};
    for (int b = 0; b < 3; b++)
        std::fill_n(&tb->ddr.mem[base[b]], 640 * 4 * 32, uint8_t(0x11 * (b + 1)));
    mem_write(mmio_addr(0x8180), 4, 7u << 24);
    mem_write(mmio_addr(0x81c0), 4, base[0]);
    mem_write(mmio_addr(0x81c4), 4, base[2]);
    mem_write(mmio_addr(0x81c8), 4, 0);              // the same row over and over
    mem_write(mmio_addr(0x81cc), 4, 0);
    mem_write(mmio_addr(0x81f4), 4, 639u << 16 | 480);
    tb->start_pixels();
    auto until = [&](auto condition, const char *what) {
        for (uint64_t start = tb->cycle; !condition(); tb->tick())
            if (tb->cycle - start > 10000000) { CHECK(false, "flips: %s", what); return; }
    };
    auto line = [&](int y) { until([&] { return tb->py == y; }, "HDMI does not get there"); };
    auto retrace = [&] {
        until([] { return tb->top->rootp->virge__DOT__vga_regs__DOT__vsync_event; }, "no vertical retrace");
    };
    // The buffer in the next frame, by the first and last line of the picture.
    auto expect = [&](int want, const char *what) {
        line(0);
        line(VIEW_H - 1);
        until([] { return tb->px > VIEW_W + 4; }, "the last line does not end");
        for (int y : {0, VIEW_H / 2, VIEW_H - 1}) {
            uint32_t got = tb->picture[y * VIEW_W + VIEW_W / 2];
            CHECK(got == 0x111111u * (want + 1), "%s: line %d shows %06x, not buffer %d", what, y, got, want);
        }
    };
    retrace();
    expect(0, "first buffer");
    struct { const char *name; uint32_t reg, old, value; int from, to; } flips[] = {
        {"MM81C0", 0x81c0, base[0], base[1], 0, 1}, {"MM81CC", 0x81cc, 0, 1, 1, 2}, {"MM81C4", 0x81c4, base[2], base[0], 2, 0}};
    for (auto &f : flips) {
        // After the retrace, at several points of the blanking.
        for (int wait : {0, 5000, 40000}) {
            retrace();
            tb->run(wait);
            CHECK(tb->py >= VIEW_H, "%s: not in the blanking any more", f.name);
            mem_write(mmio_addr(f.reg), 4, f.value);
            tb->run(20);
            expect(f.from, f.name);
            // Taken back before the retrace, but for the last time.
            if (wait != 40000) mem_write(mmio_addr(f.reg), 4, f.old);
            tb->run(20);
        }
        expect(f.to, f.name);
        // Before the retrace.
        if (f.reg == 0x81c0) {
            line(VIEW_H - 3);
            mem_write(mmio_addr(f.reg), 4, base[0]);
            expect(0, "MM81C0 before the retrace");
            line(VIEW_H - 3);
            mem_write(mmio_addr(f.reg), 4, base[1]);
            expect(1, "MM81C0 before the retrace");
        }
    }
}

// The expansion ROM through the PCI ROM BAR.
void test_rom() {
    enable_card();
    cfg_write(0x32, 0x0c);
    cfg_write(0x33, 0x00);
    cfg_write(0x30, 0x01);
    st.rom_enable = true;
    st.rom_base = 0x000c;
    if (tb->rom.empty()) {
        std::printf("  no BIOS image, ROM contents not compared\n");
    }
    for (uint32_t a = 0xc0000; a < 0xd0000; a += 4) probe(a, false);
    cfg_write(0x30, 0x00);
    st.rom_enable = false;
    for (uint32_t a = 0xc0000; a < 0xc0100; a += 4) probe(a, false);
}

}  // namespace

int main(int argc, char **argv) {
    Verilated::commandArgs(argc, argv);
    if (argc < 3) {
        std::fprintf(stderr, "usage: %s TEST SEED [fast|typical|slow [VIDEO MODE]]\n", argv[0]);
        return 2;
    }
    std::string test = argv[1];
    uint64_t seed = std::strtoull(argv[2], nullptr, 0);
    std::string latency = argc > 3 ? argv[3] : "typical";
    slow_memory = latency == "slow";
    if (argc > 4) {
        video = nullptr;
        for (const VideoMode &m : VIDEO_MODES) if (!std::strcmp(argv[4], m.name)) video = &m;
        if (!video) { std::fprintf(stderr, "unknown video mode %s\n", argv[4]); return 2; }
    }
    rng.seed(seed);
    mem_rng.seed(seed * 0x9e3779b97f4a7c15ull + 1);
    const char *bios_dir = std::getenv("VIRGE_BIOS_DIR");
    ref_set_rom_dir(bios_dir ? bios_dir : "bios");
    ref_init();
    tb = new Tb(latency);
    if (FILE *f = std::fopen((std::string(bios_dir ? bios_dir : "bios") + "/86c375_1.bin").c_str(), "rb")) {
        tb->rom.resize(0x8000);
        if (std::fread(tb->rom.data(), 1, tb->rom.size(), f) != tb->rom.size()) tb->rom.clear();
        std::fclose(f);
    }

    if (test == "display") test_display();
    else if (test == "pictures") test_pictures();
    else if (test == "retrace") test_retrace((int) seed);
#ifndef DISPLAY_TB
    else if (test == "regs") test_regs(20000);
    else if (test == "mapping") test_mapping(150);
    else if (test == "status") test_status();
    else if (test == "s3d") test_s3d(6000);
    else if (test == "blit") test_blit(400);
    else if (test == "queue") test_queue(12);
    else if (test == "dma") test_dma(40);
    else if (test == "perf") test_perf();
    else if (test == "tri") test_tri(300);
    else if (test == "perf3d") test_perf3d();
    else if (test == "memory") test_memory(30000);
    else if (test == "rom") test_rom();
    else if (test == "vga") test_vga(20000);
    else if (test == "replay") test_replay();
#endif
    else { std::fprintf(stderr, "unknown test %s\n", test.c_str()); return 2; }

    std::printf("%s %s seed %llu: %s (%llu clocks, %llu line reads, %llu line writes)\n",
                failures ? "FAIL" : "PASS", test.c_str(), (unsigned long long) seed, latency.c_str(),
                (unsigned long long) tb->cycle, (unsigned long long) tb->ddr.reads,
                (unsigned long long) tb->ddr.writes);
    return failures ? 1 : 0;
}
