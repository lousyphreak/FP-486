// SPDX-License-Identifier: GPL-2.0-or-later
// Drives the MPU-401 RTL and DOSBox Staging's MPU-401 (mpu401.cpp, fetched by
// the Makefile at a pinned commit and compiled into this file) with the same
// port accesses, and compares every value read from 330h and 331h, IRQ 9 at
// every access, the number of IRQ requests, the device state between
// operations and every MIDI byte with the operation, host access or MPU tick,
// that sent it. DOSBox's MIDI_Reset, which the MPU-401 calls on a reset and
// after a UART-mode FFh, adds its messages to the reference's bytes.
//
// The reference's timer events run when the RTL handles them: its MPU tick,
// the delayed end of input and the end of the reset wait. Each is checked
// against the time DOSBox scheduled it for: a tick must fall due within one
// clock after DOSBox's exact delay (a few clocks after play starts), the
// others no earlier than DOSBox and soon after. A reference event the RTL
// never runs fails the test.
//
// Usage: Vmpu_tb SCENARIO [SEED] [ACCESSES]
#include "mpu_dosbox.h"

#include <algorithm>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <random>
#include <vector>

#ifndef CLOCK_HZ
#error "CLOCK_HZ must match the RTL parameter"
#endif

static uint64_t now = 0;

#include "mpu401.cpp"

#include "Vmpu_tb.h"

enum { OP_HOST, OP_TICK, OP_EOI, OP_RESET_DONE };
static const char *const OP_NAMES[] = {"host access", "tick", "end of input", "reset done"};
static const double TICK_MINUTE = 60.0 * CLOCK_HZ;

static Vmpu_tb *t;
static int errors = 0;
#define FAIL(...)                                                                                  \
    do {                                                                                           \
        if (++errors <= 25) {                                                                      \
            std::printf("FAIL at clock %llu: ", (unsigned long long)now);                          \
            std::printf(__VA_ARGS__);                                                              \
            std::printf("\n");                                                                     \
        }                                                                                          \
    } while (0)

// Reference side: events, IRQ line and MIDI bytes.
struct RefEvent {
    PIC_EventHandler handler;
    double due;
    uint64_t order;
    bool chained; // added by the tick handler itself
};
static std::vector<RefEvent> ref_events;
static uint64_t ref_order = 0;
static bool in_tick = false, ref_irq = false, ref_starting = false;
static std::vector<uint8_t> ref_bytes, rtl_bytes;
// IRQ requests: DOSBox's activations and the RTL's rising edges.
static long ref_raises = 0, rtl_raises = 0, ref_reraises = 0;

void PIC_ActivateIRQ(uint8_t) {
    ref_reraises += ref_irq;
    ref_irq = true;
    ++ref_raises;
}
void PIC_DeActivateIRQ(uint8_t) { ref_irq = false; }
void PIC_SetIRQMask(uint8_t, bool) {}
void PIC_AddEvent(PIC_EventHandler handler, double delay_ms, uint32_t) {
    ref_events.push_back({handler, double(now) + delay_ms * CLOCK_HZ / 1000.0, ref_order++, in_tick});
}
void PIC_RemoveEvents(PIC_EventHandler handler) {
    for (size_t i = 0; i < ref_events.size();)
        if (ref_events[i].handler == handler) ref_events.erase(ref_events.begin() + i);
        else ++i;
}
void MIDI_RawOutByte(uint8_t data) { ref_bytes.push_back(data); }
// DOSBox's MIDI_Reset (src/midi/midi.cpp): All Notes Off and Reset All
// Controllers on each channel. The RTL sends none at power-on.
void MIDI_Reset() {
    if (ref_starting) return;
    for (uint8_t ch = 0; ch < 16; ++ch)
        for (uint8_t b : {uint8_t(0xb0 | ch), uint8_t(0x7b), uint8_t(0), uint8_t(0xb0 | ch), uint8_t(0x79), uint8_t(0)})
            ref_bytes.push_back(b);
}

static void ref_init() {
    mpu = Mpu{};
    mpu.is_intelligent = true;
    ref_starting = true;
    MPU401_Reset();
    ref_starting = false;
    ref_events.clear();
    ref_raises = rtl_raises = 0;
}

// Scenario settings. With a fast MIDI sink the buffer never reaches the
// half-full mark and the output-busy bit must match DOSBox exactly.
static bool strict_busy = true;
static double event_slack = 2000;
static bool slow_sink = false;
static int sink_count = 0, sink_timer = 0;
static const int SINK_BYTE = CLOCK_HZ / 3125;

// Statistics.
static long n_access = 0, n_reads = 0, n_irq = 0, n_states = 0, n_bytes = 0, n_line = 0, n_flushed = 0;
static long n_ops[4] = {};
static double tick_late_max = 0, eoi_late_max = 0, reset_late_max = 0;
static bool saw_busy = false;
static long max_ack_wait = 0;

// Coverage, from the reference's state before each operation.
static struct {
    long host_cmd[256], cond_cmd[256], held_cmd[256];
    long read_request, read_conductor, read_end, read_clock, read_ack, read_other, read_empty;
    long write_uart, write_param, write_wsd, write_wsm, write_cond, write_time, write_msg, write_off;
    long bytes[4], marks_end, ticks_tracks, ticks_playing, ticks_waiting, ticks_conductor;
} cov;
static void cover_read() {
    if (!mpu.queue_used) {
        ++cov.read_empty;
        return;
    }
    uint8_t b = mpu.queue[mpu.queue_pos % MPU401_QUEUE];
    if (b >= 0xf0 && b <= 0xf7) ++cov.read_request;
    else if (b == 0xf9) {
        ++cov.read_conductor;
        if (mpu.condbuf.type != T_OVERFLOW) ++cov.cond_cmd[mpu.condbuf.value[0]];
    } else if (b == 0xfc) ++cov.read_end;
    else if (b == 0xfd) ++cov.read_clock;
    else if (b == 0xfe) ++cov.read_ack;
    else ++cov.read_other;
}
static void cover_write() {
    const auto &s = mpu.state;
    if (mpu.mode == M_UART) ++cov.write_uart;
    else if (s.command_byte) ++cov.write_param;
    else if (s.wsd) ++cov.write_wsd;
    else if (s.wsm) ++cov.write_wsm;
    else if (s.cond_req && s.data_onoff >= 0) ++cov.write_cond;
    else if (s.data_onoff == 0) ++cov.write_time;
    else if (s.data_onoff > 0) ++cov.write_msg;
    else ++cov.write_off;
}
static int distinct(const long *v) {
    int n = 0;
    for (int i = 0; i < 256; ++i) n += v[i] != 0;
    return n;
}
static void print_coverage() {
    std::printf("  commands: %d distinct from the host, %d from the conductor, %d held during reset\n",
                distinct(cov.host_cmd), distinct(cov.cond_cmd), distinct(cov.held_cmd));
    std::printf("  reads: %ld track requests, %ld conductor, %ld all-end, %ld clock, %ld acknowledge, %ld other, "
                "%ld empty\n", cov.read_request, cov.read_conductor, cov.read_end, cov.read_clock, cov.read_ack,
                cov.read_other, cov.read_empty);
    std::printf("  data writes: %ld UART, %ld command data, %ld send data, %ld system, %ld conductor, %ld timing, "
                "%ld message, %ld ignored\n", cov.write_uart, cov.write_param, cov.write_wsd, cov.write_wsm,
                cov.write_cond, cov.write_time, cov.write_msg, cov.write_off);
    std::printf("  MIDI bytes: %ld from host accesses, %ld from ticks, %ld from delayed ends of input, %ld after "
                "a reset wait; %ld end-of-track marks; ticks %ld playing (%ld with tracks), %ld waiting for the host, %ld with the "
                "conductor; longest acknowledge wait %ld clocks\n", cov.bytes[0], cov.bytes[1], cov.bytes[2],
                cov.bytes[3], cov.marks_end, cov.ticks_playing, cov.ticks_tracks, cov.ticks_waiting, cov.ticks_conductor,
                max_ack_wait);
    std::printf("  IRQ: %ld requests, %ld of them while it was raised\n", ref_raises, ref_reraises);
}

struct Sample {
    bool irq, emit, flush;
    uint8_t emit_byte, status;
    unsigned midi_count, tempo, timebase, amask, tmask, cmask, cmd_pending, command_byte, cth_counter, req_mask,
        queue_used, data_onoff, channel, flags;
};
static Sample sample() {
    return {bool(t->irq), bool(t->emit), bool(t->flush), uint8_t(t->emit_byte), uint8_t(t->status), t->midi_count, t->tempo,
            t->timebase, t->amask, t->tmask, t->cmask, t->cmd_pending, t->command_byte, t->cth_counter,
            t->req_mask, t->queue_used, t->data_onoff, t->channel, t->flags};
}

static std::deque<uint8_t> line; // bytes emitted and not yet seen at midi_valid
static uint64_t tick_due = 0;
static bool last_tick_pending = false, last_irq = false;

// The access on the bus and the reference's results for it.
struct Access {
    bool we;
    int lanes;
    uint8_t data, cmd;
    int ref_data, ref_status;
    bool acked;
    uint32_t rdata;
} acc;

static void print_bytes(const char *what, const std::vector<uint8_t> &v) {
    std::printf("  %s:", what);
    for (size_t i = 0; i < v.size() && i < 64; ++i) std::printf(" %02x", v[i]);
    std::printf("%s\n", v.size() > 64 ? " ..." : "");
}

static int op_kind = -1;
static void end_op() {
    if (rtl_raises != ref_raises) {
        FAIL("%ld IRQ requests, reference %ld, after %s", rtl_raises, ref_raises,
             op_kind >= 0 ? OP_NAMES[op_kind] : "start");
        rtl_raises = ref_raises;
    }
    if (rtl_bytes != ref_bytes) {
        FAIL("MIDI bytes of %s differ", op_kind >= 0 ? OP_NAMES[op_kind] : "start");
        if (errors <= 25) {
            print_bytes("rtl", rtl_bytes);
            print_bytes("ref", ref_bytes);
        }
    }
    n_bytes += long(ref_bytes.size());
    if (op_kind >= 0) cov.bytes[op_kind] += long(ref_bytes.size());
    if (op_kind == OP_TICK || op_kind == OP_EOI)
        for (uint8_t b : ref_bytes) cov.marks_end += b == 0xfc;
    rtl_bytes.clear();
    ref_bytes.clear();
}

static bool status_matches(uint8_t rtl, uint8_t ref) {
    if (rtl == ref) return true;
    // The busy bit may also report the half-full MIDI buffer.
    return !strict_busy && (rtl | 0x40) == (ref | 0x40) && (rtl & 0x40);
}

static void compare_state(const Sample &pre) {
    ++n_states;
    if (pre.irq != ref_irq) FAIL("IRQ %d, reference %d", pre.irq, ref_irq);
    uint8_t ref_status = MPU401_ReadStatus(0x331, io_width_t::byte);
    if (!status_matches(pre.status, ref_status)) FAIL("status %02x, reference %02x", pre.status, ref_status);
    const auto &s = mpu.state;
    const auto &c = mpu.clock;
    unsigned ref_flags = (mpu.mode == M_UART) << 11 | s.reset << 10 | s.block_ack << 9 | s.playing << 8 |
                         s.conductor << 7 | s.cond_req << 6 | s.cond_set << 5 | s.wsd << 4 | s.wsm << 3 |
                         s.irq_pending << 2 | s.send_now << 1 | c.clock_to_host;
    struct {
        const char *name;
        unsigned rtl, ref;
    } fields[] = {
        {"tempo", pre.tempo, c.tempo},
        {"timebase", pre.timebase, c.timebase},
        {"amask", pre.amask, s.amask},
        {"tmask", pre.tmask, s.tmask},
        {"cmask", pre.cmask, s.cmask},
        {"cmd_pending", pre.cmd_pending, s.cmd_pending},
        {"command_byte", pre.command_byte, s.command_byte},
        {"cth_counter", pre.cth_counter, c.cth_counter},
        {"req_mask", pre.req_mask, s.req_mask},
        {"queue_used", pre.queue_used, mpu.queue_used},
        {"data_onoff", pre.data_onoff, unsigned(s.data_onoff) & 3},
        {"channel", pre.channel, s.channel},
        {"flags", pre.flags, ref_flags},
    };
    for (auto &f : fields)
        if (f.rtl != f.ref) FAIL("%s %x, reference %x", f.name, f.rtl, f.ref);
}

// Runs the earliest reference event of one kind for an RTL operation.
static void run_ref_event(PIC_EventHandler handler, int kind) {
    int best = -1;
    for (size_t i = 0; i < ref_events.size(); ++i)
        if (ref_events[i].handler == handler &&
            (best < 0 || ref_events[i].due < ref_events[best].due ||
             (ref_events[i].due == ref_events[best].due && ref_events[i].order < ref_events[best].order)))
            best = int(i);
    if (best < 0) {
        FAIL("RTL ran a %s the reference has not scheduled", OP_NAMES[kind]);
        return;
    }
    RefEvent e = ref_events[best];
    ref_events.erase(ref_events.begin() + best);
    if (kind == OP_TICK) {
        double d = double(tick_due + 1) - e.due;
        bool bad = e.chained ? (d < -1e-6 || d >= 1 + 1e-6) : (d < -1e-6 || d > 8);
        if (bad) FAIL("tick due %.3f clocks after the reference (%s)", d, e.chained ? "running" : "start");
        tick_late_max = std::max(tick_late_max, double(now) - e.due);
    } else {
        double d = double(now) - e.due;
        if (d < -1e-6 || d > event_slack) FAIL("%s %.3f clocks after the reference", OP_NAMES[kind], d);
        (kind == OP_EOI ? eoi_late_max : reset_late_max) = std::max(kind == OP_EOI ? eoi_late_max : reset_late_max, d);
    }
    in_tick = kind == OP_TICK;
    e.handler(0);
    in_tick = false;
}

static bool verbose = false;
static void begin_op(int kind, const Sample &pre) {
    end_op();
    if (verbose)
        std::printf("%llu op %s we %d lanes %d data %02x cmd %02x | rtl used %u ref %u\n", (unsigned long long)now,
                    OP_NAMES[kind], acc.we, acc.lanes, acc.data, acc.cmd, pre.queue_used, unsigned(mpu.queue_used));
    compare_state(pre);
    op_kind = kind;
    ++n_ops[kind];
    switch (kind) {
    case OP_HOST:
        if (acc.lanes & 1) {
            if (acc.we) {
                cover_write();
                MPU401_WriteData(0x330, acc.data, io_width_t::byte);
            } else {
                cover_read();
                acc.ref_data = MPU401_ReadData(0x330, io_width_t::byte);
            }
        }
        if (acc.lanes & 2) {
            if (acc.we) {
                if (mpu.state.reset) ++cov.held_cmd[acc.cmd];
                else ++cov.host_cmd[acc.cmd];
                MPU401_WriteCommand(0x331, acc.cmd, io_width_t::byte);
            }
            else acc.ref_status = MPU401_ReadStatus(0x331, io_width_t::byte);
        }
        break;
    case OP_TICK:
        if (mpu.state.irq_pending) ++cov.ticks_waiting;
        else if (mpu.state.playing) {
            ++cov.ticks_playing;
            cov.ticks_tracks += mpu.state.amask != 0;
        }
        if (mpu.state.playing && mpu.state.conductor) ++cov.ticks_conductor;
        run_ref_event(MPU401_Event, kind);
        break;
    case OP_EOI: run_ref_event(MPU401_EOIHandler, kind); break;
    case OP_RESET_DONE: run_ref_event(MPU401_ResetDone, kind); break;
    }
}

static void end_access() {
    acc.acked = true;
    acc.rdata = t->rdata;
    int data = t->rdata & 0xff, status = (t->rdata >> 8) & 0xff;
    if (acc.ref_data >= 0) {
        ++n_reads;
        if (data != acc.ref_data) FAIL("read 330h %02x, reference %02x", data, acc.ref_data);
    } else if (data != 0xff) FAIL("data lane %02x without a read", data);
    if (acc.ref_status >= 0) {
        ++n_reads;
        if (status & 0x40 && !(acc.ref_status & 0x40)) saw_busy = true;
        if (!status_matches(status, acc.ref_status)) FAIL("read 331h %02x, reference %02x", status, acc.ref_status);
    } else if (status != 0xff) FAIL("status lane %02x without a read", status);
    ++n_irq;
    if (bool(t->irq) != ref_irq) FAIL("IRQ %d after access, reference %d", t->irq, ref_irq);
}

static void step() {
    if (slow_sink) {
        // The board's MIDI port: 16 bytes, ready while two are free.
        if (sink_count && ++sink_timer >= SINK_BYTE) {
            sink_timer = 0;
            --sink_count;
        }
        t->midi_ready = sink_count <= 14;
    } else t->midi_ready = 1;
    t->clk = 0;
    t->eval();
    Sample pre = sample();
    t->clk = 1;
    t->eval();
    ++now;
    if (pre.emit) {
        rtl_bytes.push_back(pre.emit_byte);
        line.push_back(pre.emit_byte);
    }
    if (strict_busy && pre.midi_count >= 128) FAIL("MIDI buffer reached %u bytes", pre.midi_count);
    if (t->midi_valid) {
        if (slow_sink && ++sink_count > 16) FAIL("MIDI port overrun");
        if (line.empty()) FAIL("MIDI byte %02x that was never emitted", t->midi_data);
        else {
            if (line.front() != t->midi_data) FAIL("MIDI port %02x, emitted %02x", t->midi_data, line.front());
            line.pop_front();
            ++n_line;
        }
    }
    // A reset drops what is still in the buffer. The byte taken from it on
    // this clock was checked above.
    if (pre.flush) {
        n_flushed += line.size();
        line.clear();
    }
    if (t->tick_pending && !last_tick_pending) tick_due = now;
    last_tick_pending = t->tick_pending;
    rtl_raises += t->irq && !last_irq;
    last_irq = t->irq;
    if (t->op_begin) begin_op(t->op_kind, pre);
    if (t->ack) end_access();
    // DOSBox's tick handler ends itself in UART mode, where the RTL's timer
    // stops.
    for (size_t i = 0; i < ref_events.size(); ++i) {
        RefEvent &e = ref_events[i];
        if (e.handler == MPU401_Event && mpu.mode == M_UART && double(now) >= e.due) {
            PIC_EventHandler h = e.handler;
            ref_events.erase(ref_events.begin() + i);
            h(0);
            break;
        }
        if (double(now) > e.due + event_slack) {
            FAIL("the RTL never ran a reference event due at %.1f", e.due);
            ref_events.erase(ref_events.begin() + i);
            break;
        }
    }
}

static void idle(long n) {
    while (n-- > 0) step();
}

static std::mt19937_64 rng(1);
static long rnd(long n) { return long(rng() % uint64_t(n)); }

static int gap_min = 4, gap_max = 40;
static uint32_t io(bool we, int lanes, uint8_t data, uint8_t cmd) {
    acc = {we, lanes, data, cmd, -1, -1, false, 0};
    t->cyc = 1;
    t->stb = 1;
    t->we = we;
    t->sel = lanes;
    t->wdata = uint16_t(cmd << 8 | data);
    step();
    t->stb = 0;
    uint64_t start = now;
    for (long n = 0; !acc.acked; ++n) {
        if (n > 50'000'000) {
            FAIL("no acknowledge");
            std::exit(1);
        }
        step();
    }
    t->cyc = 0;
    t->we = 0;
    max_ack_wait = std::max(max_ack_wait, long(now - start));
    ++n_access;
    idle(gap_min + rnd(gap_max - gap_min + 1));
    // The host is slower than the buffer drains.
    if (strict_busy)
        for (long n = 0; t->midi_count > 64; ++n) {
            if (n > 1'000'000) {
                FAIL("the MIDI buffer does not drain");
                std::exit(1);
            }
            step();
        }
    return acc.rdata;
}
static uint8_t rd() { return io(false, 1, 0, 0) & 0xff; }
static uint8_t st() { return (io(false, 2, 0, 0) >> 8) & 0xff; }
static void wd(uint8_t v) { io(true, 1, v, 0); }
static void wc(uint8_t v) { io(true, 2, 0, v); }

// Driver-style access: wait for the ready bit before writing.
static void wait_ready() {
    for (long n = 0; st() & 0x40; ++n) {
        if (n > 1'000'000) {
            FAIL("output-busy stayed set");
            return;
        }
        idle(20);
    }
}
static void cmd(uint8_t c) {
    wait_ready();
    wc(c);
}
static void data(uint8_t d) {
    wait_ready();
    wd(d);
}
static int get(long tries = 100000) {
    for (long n = 0; st() & 0x80; ++n) {
        if (n > tries) return -1;
        idle(20);
    }
    return rd();
}
static void expect(int got, int want, const char *what) {
    if (got != want) FAIL("%s: %02x, expected %02x", what, got, want);
}
// Commands that answer an acknowledge, and the byte after it.
static void cmd_ack(uint8_t c) {
    cmd(c);
    expect(get(), 0xfe, "acknowledge");
}
static void settle() {
    for (long n = 0; (t->midi_count || !line.empty()) && n < 2L * CLOCK_HZ; ++n) step();
    idle(50);
}
static double tick_clocks() { return TICK_MINUTE / (double(mpu.clock.tempo) * mpu.clock.timebase); }

static void reset_all() {
    t->reset = 1;
    t->cyc = t->stb = t->we = 0;
    idle(4);
    t->reset = 0;
    ref_init();
    idle(4);
    rtl_bytes.clear();
    ref_bytes.clear();
    line.clear();
}

// ---- Sequencer host -------------------------------------------------------

struct Event {
    uint8_t time;
    std::vector<uint8_t> bytes;
};
struct Song {
    std::vector<std::vector<Event>> tracks;
    std::vector<Event> conductor;
};
struct Player {
    Song song;
    size_t pos[8] = {}, cpos = 0;
    bool all_end = false;
    long clock_ticks = 0, requests = 0;
};

static void send_event(const std::vector<Event> &list, size_t &pos) {
    if (pos < list.size()) {
        const Event &e = list[pos++];
        data(e.time);
        for (uint8_t b : e.bytes) data(b);
    } else {
        data(0);
        data(0xfc);
    }
}

// The interrupt handler of a sequencer: answer every request in the queue.
static void service(Player &p) {
    while (!(st() & 0x80)) {
        int b = rd();
        if (b >= 0xf0 && b <= 0xf7) {
            ++p.requests;
            size_t n = b & 7;
            static const std::vector<Event> none;
            send_event(n < p.song.tracks.size() ? p.song.tracks[n] : none, p.pos[n]);
        } else if (b == 0xf9) {
            ++p.requests;
            send_event(p.song.conductor, p.cpos);
        } else if (b == 0xfc) p.all_end = true;
        else if (b == 0xfd) ++p.clock_ticks;
    }
}

static void play(Player &p, double max_clocks) {
    uint64_t end = now + uint64_t(max_clocks);
    while (!p.all_end && now < end) {
        if (t->irq) service(p);
        else idle(10);
    }
    if (!p.all_end) FAIL("song did not end");
}

// ---- Scenarios ------------------------------------------------------------

static void scenario_uart() {
    expect(st(), 0xbf, "idle status");
    cmd_ack(0xff);
    cmd(0xac);
    expect(get(), 0xfe, "version acknowledge");
    expect(get(), 0x15, "version");
    cmd(0xad);
    expect(get(), 0xfe, "revision acknowledge");
    expect(get(), 0x01, "revision");
    expect(rd(), 0xfe, "empty read");
    cmd_ack(0x3f);
    for (int b : {0xc0, 0x05, 0x90, 0x3c, 0x7f, 0xff, 0xfe, 0x3c, 0x00}) data(uint8_t(b));
    // Commands other than reset are ignored, with no reply.
    for (int c : {0xac, 0x3f, 0x8a, 0xd0, 0xe0}) wc(uint8_t(c));
    expect(st(), 0xbf, "UART status");
    // A reply waiting when UART mode is left stays in the queue, without
    // IRQ; the reset sends no acknowledge of its own.
    cmd(0xff);
    idle(long(0.015 * CLOCK_HZ));
    cmd(0xac);
    cmd(0x3f);
    expect(get(), 0xfe, "acknowledge");
    expect(get(), 0x15, "version");
    expect(get(), 0xfe, "UART acknowledge");
    data(0x80);
    data(0x3c);
    data(0x40);
    cmd(0xac);
    wc(0xff);
    expect(st() & 0x80, 0x80, "nothing queued after leaving UART mode");
    data(0x90);
    idle(long(0.015 * CLOCK_HZ));
}

static void scenario_reset() {
    // Commands during the 14 ms after a reset wait, the last one wins and the
    // busy bit is set meanwhile. A reset while one waits cancels it.
    wc(0xff);
    wc(0xac);
    expect(st() & 0x40, 0x40, "busy while a command waits");
    wc(0xad);
    wd(0x12);
    idle(long(0.016 * CLOCK_HZ));
    expect(st() & 0x40, 0, "ready after the reset wait");
    while (get(2000) >= 0) {}
    wc(0xff);
    wc(0xaf);
    wc(0xff);
    expect(st() & 0x40, 0, "a reset clears the waiting command");
    idle(long(0.016 * CLOCK_HZ));
    while (get(2000) >= 0) {}
    // A reset with nothing waiting restarts the wait.
    wc(0xff);
    idle(long(0.010 * CLOCK_HZ));
    wc(0xff);
    idle(long(0.010 * CLOCK_HZ));
    wc(0xac);
    idle(long(0.016 * CLOCK_HZ));
    while (get(2000) >= 0) {}
    // UART mode chosen during the wait takes effect at its end.
    wc(0xff);
    wc(0x3f);
    idle(long(0.016 * CLOCK_HZ));
    data(0x90);
    data(0x40);
    data(0x40);
    wc(0xff);
    idle(long(0.016 * CLOCK_HZ));
    // Word accesses: the data port first, then status or command.
    cmd_ack(0xac);
    io(false, 3, 0, 0);
    io(false, 3, 0, 0);
    io(true, 3, 0x55, 0xad);
    io(false, 3, 0, 0);
    io(false, 3, 0, 0);
    io(true, 3, 0x00, 0xff);
    idle(long(0.016 * CLOCK_HZ));
    while (get(2000) >= 0) {}
    // Commands with a data byte, and data after the acknowledge is read.
    cmd_ack(0xe0);
    data(200);
    cmd_ack(0xaf);
    expect(get(), 200, "tempo");
    cmd_ack(0xe0);
    data(1);
    cmd(0xaf);
    expect(get(), 0xfe, "acknowledge");
    expect(get(), 4, "minimum tempo");
    cmd_ack(0xe0);
    data(255);
    cmd(0xaf);
    get();
    expect(get(), 250, "maximum tempo");
    for (int c : {0x00, 0x30, 0x40, 0x7f, 0x80, 0x8a, 0x90, 0xa8, 0xaa, 0xae, 0xb0, 0xba, 0xc0, 0xc9,
                  0xe3, 0xe5, 0xe8, 0xf0, 0xfe})
        cmd_ack(uint8_t(c));
}

static Song demo_song() {
    Song s;
    // Track 0: notes on channel 0 with running status.
    s.tracks.push_back({{0, {0x90, 0x3c, 0x64}},
                        {24, {0x3c, 0x00}},
                        {0, {0x40, 0x64}},
                        {12, {0x40, 0x00}},
                        {12, {0x43, 0x64}},
                        {48, {0x80, 0x43, 0x40}},
                        {0, {0xf8}},
                        {10, {0x90, 0x48, 0x50}},
                        {30, {0x48, 0x00}}});
    // Track 1: program change, chords and an early end.
    s.tracks.push_back({{5, {0xc1, 0x05}},
                        {0, {0x91, 0x30, 0x60}},
                        {0, {0x34, 0x60}},
                        {0, {0x37, 0x60}},
                        {60, {0x81, 0x30, 0x00}},
                        {0, {0x34, 0x00}},
                        {0, {0x37, 0x00}},
                        {2, {0xfc}}});
    // Track 2: controllers, pitch bend, channel pressure, timing overflow.
    s.tracks.push_back({{0, {0xb2, 0x07, 0x64}},
                        {1, {0xe2, 0x00, 0x40}},
                        {1, {0xd2, 0x20}},
                        {0xf8, {}},
                        {20, {0x92, 0x24, 0x70}},
                        {100, {0x24, 0x00}},
                        {3, {0xa2, 0x24, 0x10}}});
    // Track 3: sparse, with measure marks.
    s.tracks.push_back({{0xf8, {}}, {0, {0xf9}}, {40, {0x93, 0x50, 0x40}}, {200, {0x50, 0x00}}});
    // Conductor: tempo, relative tempo and timebase changes.
    s.conductor = {{30, {0xe0, 140}}, {40, {0xe1, 0x40}}, {20, {0xc8}}, {50, {0xe0, 90}},
                   {10, {0xe2, 0x08}}, {30, {0xc3}}, {60, {0xe0, 180}}};
    return s;
}

static void start_play(uint8_t tracks, bool conductor, uint8_t tempo, uint8_t timebase_cmd) {
    cmd_ack(0xff);
    idle(long(0.015 * CLOCK_HZ));
    cmd_ack(timebase_cmd);
    cmd_ack(0xe0);
    data(tempo);
    cmd_ack(0xec);
    data(tracks);
    cmd_ack(0xed);
    data(tracks);
    cmd_ack(conductor ? 0x8f : 0x8e);
    cmd_ack(0xb8);
    cmd(0x0a); // MIDI start and play
}

static void scenario_song() {
    Player p;
    p.song = demo_song();
    start_play(0x0f, true, 120, 0xc4);
    play(p, 40.0 * CLOCK_HZ);
    cmd(0x05); // MIDI stop and stop
    settle();
    // The comparison with DOSBox covers the bytes; this checks the song ran.
    if (p.requests < 25) FAIL("only %ld requests", p.requests);
}

static void scenario_tempo() {
    // Tempo and timebase changes from the host while two tracks play.
    Song s;
    s.tracks.resize(2);
    for (int i = 0; i < 40; ++i) {
        s.tracks[0].push_back({uint8_t(5 + i % 7), {0x90, uint8_t(0x30 + i), 0x40}});
        s.tracks[1].push_back({uint8_t(3 + i % 5), {0xb1, 0x0a, uint8_t(i)}});
    }
    Player p;
    p.song = s;
    start_play(0x03, false, 60, 0xc2);
    static const uint8_t timebases[] = {0xc2, 0xc3, 0xc4, 0xc5, 0xc6, 0xc7, 0xc8};
    uint64_t end = now + uint64_t(60.0 * CLOCK_HZ);
    int k = 0;
    while (!p.all_end && now < end) {
        if (t->irq) service(p);
        else {
            idle(10);
            if (rnd(400) == 0) {
                switch (k++ % 4) {
                case 0: cmd(timebases[rnd(7)]); break;
                case 1: cmd(0xe0); data(uint8_t(rnd(256))); break;
                case 2: cmd(0xe1); data(uint8_t(rnd(128))); break;
                case 3: cmd(0xb1); break;
                }
            }
        }
    }
    if (!p.all_end) FAIL("tempo song did not end");
    cmd(0x04);
    settle();
}

static void scenario_clock() {
    // Clock to host alone, then with playback, through stop and continue.
    cmd_ack(0xff);
    idle(long(0.015 * CLOCK_HZ));
    cmd_ack(0xc8);
    cmd_ack(0xe0);
    data(250);
    cmd_ack(0xe7);
    data(0x0c);
    cmd_ack(0x95);
    long fd = 0;
    uint64_t end = now + uint64_t(tick_clocks() * 200);
    while (now < end) {
        if (t->irq) {
            if (rd() == 0xfd) ++fd;
        } else idle(10);
    }
    if (fd < 60 || fd > 70) FAIL("%ld clock-to-host messages in 200 ticks at rate 3", fd);
    cmd(0x02); // MIDI start
    idle(long(tick_clocks() * 10));
    cmd(0x01); // MIDI stop saves the count
    idle(long(tick_clocks() * 7));
    cmd(0x03); // continue restores it
    for (uint8_t rate : {0x00, 0x04, 0x30, 0xff}) {
        cmd(0xe7);
        data(rate);
        idle(long(tick_clocks() * 20));
        while (!(st() & 0x80)) rd();
    }
    Player p;
    p.song = demo_song();
    p.song.conductor.clear();
    cmd_ack(0xec);
    data(0x03);
    cmd_ack(0xb8);
    cmd(0x08);
    play(p, 30.0 * CLOCK_HZ);
    cmd(0x04);
    idle(long(tick_clocks() * 10));
    while (!(st() & 0x80)) rd();
    cmd(0x94);
    idle(long(tick_clocks() * 10));
    while (!(st() & 0x80)) rd();
    settle();
}

static void scenario_counters() {
    // Play counters while tracks play, with counter masks, the recording
    // counter and the tempo.
    Song s;
    s.tracks.resize(8);
    for (int n = 0; n < 8; ++n)
        for (int i = 0; i < 6; ++i) s.tracks[n].push_back({uint8_t(10 + 13 * n + i), {uint8_t(0x90 | n), 0x40, 0x40}});
    Player p;
    p.song = s;
    start_play(0xff, false, 200, 0xc5);
    uint64_t end = now + uint64_t(30.0 * CLOCK_HZ);
    while (!p.all_end && now < end) {
        if (t->irq) service(p);
        else {
            idle(10);
            if (rnd(50) == 0) {
                if (rnd(8) == 0) {
                    cmd(0xed);
                    data(uint8_t(rnd(256)));
                } else cmd(uint8_t(0xa0 + rnd(8)));
            }
            if (rnd(300) == 0) cmd(rnd(2) ? 0xab : 0xaf);
        }
    }
    if (!p.all_end) FAIL("counter song did not end");
    cmd(0x04);
    settle();
}

static void scenario_send() {
    cmd_ack(0xff);
    idle(long(0.015 * CLOCK_HZ));
    // Send data: full messages, running status per track, illegal F0h.
    cmd_ack(0xd3);
    data(0x93);
    data(0x40);
    data(0x7f);
    cmd_ack(0xd3);
    data(0x40);
    data(0x00);
    cmd_ack(0xd0);
    data(0xc0);
    data(0x05);
    cmd_ack(0xd0);
    data(0x06);
    cmd_ack(0xd1);
    data(0xf0);
    data(0x12);
    cmd_ack(0xd5);
    data(0xe5);
    data(0x00);
    data(0x40);
    data(0x22); // after the message: nothing
    // System messages: song position, song select, tune request, system
    // exclusive up to F7h, others until F7h.
    cmd_ack(0xdf);
    data(0xf2);
    data(0x01);
    data(0x02);
    cmd_ack(0xdf);
    data(0xf3);
    data(0x05);
    cmd_ack(0xdf);
    data(0xf6);
    cmd_ack(0xdf);
    for (int b : {0xf0, 0x41, 0x10, 0x16, 0x12, 0x7f, 0x00, 0x00, 0x00, 0x01, 0xf7}) data(uint8_t(b));
    cmd_ack(0xdf);
    data(0xf7);
    cmd_ack(0xdf);
    data(0xfa);
    data(0x10);
    data(0xf7);
    // A running-status send after a system exclusive uses its length.
    cmd_ack(0xd2);
    data(0x20);
    data(0x21);
    cmd_ack(0xd2);
    data(0x92);
    data(0x30);
    data(0x30);
    // Send data while tracks play.
    Player p;
    p.song = demo_song();
    p.song.conductor.clear();
    cmd_ack(0xec);
    data(0x07);
    cmd_ack(0xb8);
    cmd(0x08);
    uint64_t end = now + uint64_t(30.0 * CLOCK_HZ);
    while (!p.all_end && now < end) {
        if (t->irq) service(p);
        else {
            idle(10);
            if (rnd(200) == 0) {
                cmd(uint8_t(0xd0 + rnd(8)));
                data(uint8_t(0xb0 + rnd(16)));
                data(0x01);
                data(uint8_t(rnd(128)));
            }
        }
    }
    cmd(0x04);
    settle();
}

static void scenario_stop() {
    // Stop, continue, clear the play map and counters while notes play.
    Player p;
    p.song = demo_song();
    start_play(0x0f, true, 150, 0xc4);
    for (int round = 0; round < 6 && !p.all_end; ++round) {
        uint64_t end = now + uint64_t(tick_clocks() * (20 + 15 * round));
        while (!p.all_end && now < end) {
            if (t->irq) service(p);
            else idle(10);
        }
        static const uint8_t stops[] = {0x04, 0x05, 0x07, 0x06, 0x04, 0x05};
        cmd(stops[round]);
        idle(long(tick_clocks() * 3));
        if (round % 2) cmd(0xb9);
        if (round == 3) cmd(0xb8);
        cmd(round % 3 == 0 ? 0x0b : 0x08);
    }
    play(p, 30.0 * CLOCK_HZ);
    cmd(0x05);
    settle();
}

// Plays one track under a conductor list for at most the given ticks.
static void run_conductor(const std::vector<Event> &conductor, double ticks) {
    Song s;
    s.tracks.push_back({});
    for (int i = 0; i < 30; ++i) s.tracks[0].push_back({uint8_t(4 + i % 5), {0x90, uint8_t(0x30 + i), 0x40}});
    s.conductor = conductor;
    Player p;
    p.song = s;
    start_play(0x01, true, 200, 0xc2);
    uint64_t end = now + uint64_t(tick_clocks() * ticks);
    while (!p.all_end && now < end) {
        if (t->irq) service(p);
        else idle(10);
    }
    while (!(st() & 0x80)) rd();
}

static void wait_irq() {
    for (long n = 0; !t->irq; ++n) {
        if (n > 10'000'000) {
            FAIL("no IRQ");
            return;
        }
        step();
    }
}

static void scenario_conductor() {
    // The conductor runs commands of every kind: counter, version and tempo
    // requests (a tempo of F9h reads as a conductor request), masks, clock
    // to host, timebase and more.
    run_conductor({{5, {0xa0}},       {5, {0xac}},       {5, {0xaf}},  {5, {0xe0, 0xf9}},
                   {5, {0xaf}},       {5, {0xed, 0x00}}, {5, {0xa0}},  {5, {0xed, 0xff}},
                   {5, {0xa0}},       {5, {0x95}},       {5, {0xe7, 0x08}}, {9, {0x94}},
                   {5, {0xc6}},       {5, {0xf8}},       {5, {0xb1}},  {5, {0xab}},
                   {5, {0x8e}},       {5, {0x30}},       {5, {0xe2, 0x10}}, {5, {0xec, 0x00}},
                   {5, {0xb8}},       {5, {0xe0, 0x90}}},
                  600);
    // Commands that end the conductor's song, as in DOSBox: send data and
    // system messages take the next timing byte as a message, continue and
    // play clear the queue, and stop and reset end playback.
    for (uint8_t c : {0xd0, 0xdf, 0x0b, 0x08, 0x05, 0xff, 0x3f}) run_conductor({{3, {0xe0, 0xc0}}, {0, {c}}, {3, {0xac}}}, 200);
    // The last one left UART mode on.
    wc(0xff);
    idle(long(0.015 * CLOCK_HZ));
    // Play from the conductor drops the replies queued behind its request
    // and leaves the IRQ raised over an empty queue, until a read.
    start_play(0x00, true, 200, 0xc2);
    expect(get(), 0xfe, "play acknowledge");
    wait_irq();
    expect(rd(), 0xf9, "first conductor request");
    data(0);
    data(0x08);
    wait_irq();
    wc(0xac);
    expect(rd(), 0xf9, "second conductor request");
    expect(st() & 0x80, 0x80, "queue cleared");
    expect(rd(), 0xfe, "empty read");
    settle();
}

// MIDI port at 31,250 baud. The host respects the busy bit while a dense
// song plays, then floods send-data commands without looking.
static void scenario_backpressure() {
    strict_busy = false;
    slow_sink = true;
    event_slack = 5e6;
    Song s;
    s.tracks.resize(8);
    for (int n = 0; n < 8; ++n)
        for (int i = 0; i < 20; ++i)
            s.tracks[n].push_back({uint8_t(i ? 1 : 0), {uint8_t(0x90 | n), uint8_t(0x30 + i), 0x40}});
    Player p;
    p.song = s;
    start_play(0xff, false, 250, 0xc8);
    play(p, 60.0 * CLOCK_HZ);
    cmd(0x04);
    for (int i = 0; i < 200; ++i) {
        wc(0xd1);
        wd(0x91);
        wd(uint8_t(i & 0x7f));
        wd(0x40);
        if (!(st() & 0x80)) rd();
    }
    settle();
    if (!saw_busy) FAIL("the busy bit never reported a full buffer");
    // UART mode: a burst far beyond the port's queue is taken at once, with
    // the busy bit clear, for drivers that give up after a short wait (Monkey
    // Island polls 200 times and drops the byte). The bit sets only with the
    // buffer full. Then a host that ignores it and writes on, then a reset
    // that adds the device reset.
    while (!(st() & 0x80)) rd();
    cmd_ack(0x3f);
    for (int i = 0; i < 200; ++i) {
        if (st() & 0x40) FAIL("UART busy with %u bytes buffered", t->midi_count);
        wd(uint8_t(0x90 + i % 3));
    }
    while (!(st() & 0x40)) wd(0x11);
    // A byte may have left for the port since the status read.
    if (t->midi_count < 255) FAIL("UART busy at %u bytes, not with the buffer full", t->midi_count);
    for (int i = 0; i < 200; ++i) wd(uint8_t(i));
    wc(0xff);
    settle();
}

// DMX (Doom, Heretic, Hexen) resets the MPU twice at detection and twice more
// in DMX_Init: FFh, then up to 32,000 status reads (about 10 ms on the board)
// for the busy bit to clear, FFh again and a wait for FEh. A full buffer
// draining at 31,250 baud, or the device resets piling up behind each other,
// must not keep the busy bit set that long.
static void scenario_resets() {
    strict_busy = false;
    slow_sink = true;
    cmd_ack(0x3f);
    for (int i = 0; i < 100; ++i) data(uint8_t(0x90 + i % 3));
    for (int r = 0; r < 4; ++r) {
        rd();
        uint64_t start = now;
        wc(0xff);
        while (st() & 0x40) {}
        if (now - start > CLOCK_HZ / 1000)
            FAIL("ready %llu clocks after reset %d", (unsigned long long)(now - start), r);
        wc(0xff);
        get();
    }
    cmd_ack(0x3f);
    for (int i = 0; i < 16; ++i) data(uint8_t(0x90 + i % 3));
    settle();
    if (!n_flushed) FAIL("no reset found bytes to drop");
}

// ---- Random host ----------------------------------------------------------

// Data writes DOSBox would turn into a buffer overrun are left out.
static bool data_write_safe() {
    if (mpu.mode == M_UART || mpu.state.command_byte || mpu.state.wsd || mpu.state.wsm) return true;
    if (mpu.state.cond_req)
        return !(mpu.state.data_onoff == 1 || mpu.state.data_onoff == 2) || mpu.condbuf.vlength < 6;
    return mpu.state.data_onoff != 1 || mpu.playbuf[mpu.state.channel].vlength < 6;
}
static size_t eoi_pending() {
    size_t n = 0;
    for (auto &e : ref_events) n += e.handler == MPU401_EOIHandler;
    return n;
}
static void fz_data(uint8_t v) {
    if (data_write_safe()) wd(v);
}
static uint8_t fz_timing() {
    long r = rnd(100);
    if (r < 30) return 0;
    if (r < 85) return uint8_t(1 + rnd(12));
    if (r < 95) return uint8_t(13 + rnd(rnd(4) ? 60 : 0xf0 - 13));
    return uint8_t(0xf0 + rnd(16));
}
static void fz_message() {
    long r = rnd(100);
    uint8_t status = uint8_t(0x80 + rnd(0x70));
    if (r < 50) {
        fz_data(status);
        fz_data(uint8_t(rnd(128)));
        if ((status & 0xe0) != 0xc0) fz_data(uint8_t(rnd(128)));
    } else if (r < 75) {
        fz_data(uint8_t(rnd(128)));
        if (rnd(2)) fz_data(uint8_t(rnd(128)));
    } else if (r < 79) fz_data(0xfc);
    else if (r < 85) fz_data(uint8_t(0xf8 + rnd(8)));
    else if (r < 89) fz_data(uint8_t(0xf0 + rnd(8)));
    else
        for (long n = rnd(4); n > 0; --n) fz_data(uint8_t(rnd(256)));
}
static uint8_t fz_command() {
    static const uint8_t common[] = {0x04, 0x05, 0x08, 0x0a, 0x0b, 0x01, 0x02, 0x03, 0x06, 0x07, 0x09,
                                     0x8e, 0x8f, 0x94, 0x95, 0xab, 0xac, 0xad, 0xaf, 0xb1, 0xb8, 0xb9,
                                     0xc2, 0xc3, 0xc4, 0xc5, 0xc6, 0xc7, 0xc8, 0xdf, 0xe0, 0xe1, 0xe2,
                                     0xe4, 0xe6, 0xe7, 0xec, 0xed, 0xee, 0xef};
    long r = rnd(100);
    if (r < 55) return common[rnd(sizeof common)];
    if (r < 70) return uint8_t(0xa0 + rnd(8));
    if (r < 85) return uint8_t(0xd0 + rnd(8));
    if (r < 99) return uint8_t(rnd(256));
    return rnd(4) ? 0xff : 0x3f;
}
static void fz_conductor() {
    wd(fz_timing());
    long r = rnd(100);
    uint8_t c = r < 40 ? uint8_t(0xe0 + rnd(16)) : r < 45 ? 0xfc : r < 60 ? uint8_t(0xf8 + rnd(2)) : fz_command();
    if (c == 0x3f && rnd(4)) c = 0xe0;
    fz_data(c);
    if ((c & 0xf0) == 0xe0) fz_data(uint8_t(rnd(256)));
}

// Answers one queued byte like a sequencer, mostly correctly.
static void fz_service() {
    int b = rd();
    if (b >= 0xf0 && b <= 0xf7 && rnd(12)) {
        fz_data(fz_timing());
        if (rnd(12)) fz_message();
    } else if (b == 0xf9 && rnd(12)) fz_conductor();
}

static void fz_command_with_data() {
    uint8_t c = fz_command();
    wc(c);
    if (rnd(3) == 0) rd();
    if ((c & 0xf0) == 0xe0 && rnd(5)) fz_data(uint8_t(rnd(256)));
    else if ((c & 0xf8) == 0xd0 && rnd(5)) {
        if (rnd(3)) fz_data(uint8_t(0x80 + rnd(0x80)));
        fz_data(uint8_t(rnd(128)));
        if (rnd(2)) fz_data(uint8_t(rnd(128)));
    } else if (c == 0xdf && rnd(5)) {
        static const uint8_t sys[] = {0xf0, 0xf2, 0xf3, 0xf6, 0xf7, 0xf1, 0xf8, 0xfa};
        fz_data(sys[rnd(8)]);
        for (long n = rnd(5); n > 0; --n) fz_data(uint8_t(rnd(128)));
        if (rnd(2)) fz_data(0xf7);
    }
    if (c == 0xff && rnd(3)) idle(long(0.015 * CLOCK_HZ));
}

// Episodes: set up playback in a random order, then serve requests among
// random commands, data, word accesses and pauses.
static void scenario_fuzz(uint64_t seed, long accesses) {
    rng.seed(seed);
    gap_min = 2;
    gap_max = 60;
    long start = n_access;
    while (n_access - start < accesses && errors == 0) {
        if (mpu.mode == M_UART) {
            long r = rnd(1000);
            if (r < 600) wd(uint8_t(rnd(256)));
            else if (r < 700) wc(uint8_t(rnd(256)));
            else if (r < 740) wc(0xff);
            else if (r < 880) st();
            else if (r < 950) rd();
            else idle(rnd(2000));
            continue;
        }
        if (rnd(3) == 0) {
            wc(0xff);
            if (rnd(4)) idle(long(0.015 * CLOCK_HZ));
        }
        std::vector<int> setup = {0, 1, 2, 3, 4, 5, 6, 7};
        if (rnd(4) == 0) std::shuffle(setup.begin(), setup.end(), rng);
        static const uint8_t track_masks[] = {0x01, 0x03, 0x05, 0x0f, 0x81, 0xff, 0x10, 0x00};
        for (int k : setup) {
            if (rnd(8) == 0) continue;
            switch (k) {
            case 0: wc(0xec); fz_data(rnd(4) ? track_masks[rnd(8)] : uint8_t(rnd(256))); break;
            case 1: wc(0xed); fz_data(uint8_t(rnd(256))); break;
            case 2: wc(uint8_t(0xc2 + rnd(7))); break;
            case 3: wc(0xe0); fz_data(uint8_t(rnd(8) ? 120 + rnd(136) : rnd(256))); break;
            case 4: wc(rnd(2) ? 0x8f : 0x8e); break;
            case 5:
                if (rnd(3) == 0) {
                    wc(0xe7);
                    fz_data(uint8_t(rnd(256)));
                    wc(0x95);
                }
                break;
            case 6: wc(rnd(2) ? 0xb8 : 0xb9); break;
            case 7: wc(uint8_t(0x08 + rnd(4))); break;
            }
            if (rnd(2)) rd();
        }
        long episode = 100 + rnd(3000);
        for (long n = 0; n < episode && n_access - start < accesses && errors == 0 && mpu.mode != M_UART; ++n) {
            // Start over once nothing plays, now and then.
            if (!mpu.state.amask && !mpu.state.conductor && !mpu.clock.clock_to_host && rnd(50) == 0) break;
            if (eoi_pending() >= 24) {
                idle(long(0.0002 * CLOCK_HZ));
                continue;
            }
            long r = rnd(1000);
            if (r < 550) {
                if (t->irq || rnd(8) == 0) fz_service();
                else idle(rnd(std::min(long(tick_clocks() * 2), 20000L)));
            } else if (r < 610) st();
            else if (r < 630) rd();
            else if (r < 680) fz_command_with_data();
            else if (r < 690) fz_data(uint8_t(rnd(256)));
            else if (r < 700) {
                // Word accesses.
                if (rnd(2)) io(false, 3, 0, 0);
                else if (data_write_safe()) {
                    uint8_t c = fz_command();
                    io(true, 3, uint8_t(rnd(256)), c == 0xff || c == 0x3f ? 0xac : c);
                }
            } else if (r < 950) idle(rnd(400));
            else idle(rnd(std::min(long(tick_clocks() * 4), 200000L)));
        }
    }
    settle();
}

int main(int argc, char **argv) {
    const char *name = argc > 1 ? argv[1] : "fuzz";
    uint64_t seed = argc > 2 ? std::strtoull(argv[2], nullptr, 0) : 1;
    long accesses = argc > 3 ? std::strtol(argv[3], nullptr, 0) : 20000;
    verbose = std::getenv("MPU_VERBOSE") != nullptr;
    t = new Vmpu_tb;
    rng.seed(seed);
    reset_all();
    if (!std::strcmp(name, "uart")) scenario_uart();
    else if (!std::strcmp(name, "reset")) scenario_reset();
    else if (!std::strcmp(name, "song")) scenario_song();
    else if (!std::strcmp(name, "tempo")) scenario_tempo();
    else if (!std::strcmp(name, "clock")) scenario_clock();
    else if (!std::strcmp(name, "counters")) scenario_counters();
    else if (!std::strcmp(name, "send")) scenario_send();
    else if (!std::strcmp(name, "stop")) scenario_stop();
    else if (!std::strcmp(name, "conductor")) scenario_conductor();
    else if (!std::strcmp(name, "backpressure")) scenario_backpressure();
    else if (!std::strcmp(name, "resets")) scenario_resets();
    else if (!std::strcmp(name, "fuzz")) scenario_fuzz(seed, accesses);
    else {
        std::printf("unknown scenario %s\n", name);
        return 2;
    }
    settle();
    end_op();
    if (!line.empty()) FAIL("%zu MIDI bytes never reached the port", line.size());
    std::printf("%s %s: %ld accesses, %ld reads, %ld IRQ and %ld state checks, %ld MIDI bytes "
                "(%ld at the port, %ld dropped by resets), ops %ld host %ld tick %ld eoi %ld reset, late tick %.0f eoi %.0f "
                "reset %.0f clocks, %llu clocks, %d errors\n",
                errors ? "FAILED" : "PASSED", name, n_access, n_reads, n_irq, n_states, n_bytes, n_line, n_flushed,
                n_ops[OP_HOST], n_ops[OP_TICK], n_ops[OP_EOI], n_ops[OP_RESET_DONE], tick_late_max,
                eoi_late_max, reset_late_max, (unsigned long long)now, errors);
    print_coverage();
    delete t;
    return errors != 0;
}
