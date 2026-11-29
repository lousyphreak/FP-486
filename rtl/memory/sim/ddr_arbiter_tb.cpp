// Random traffic from the RAM cache, video and SC-55 masters through the DDR3
// port arbiter into an in-order controller model. Checks that each accepted
// request carries its master's fields, that every ACK reaches the master
// that issued the request, how many requests from other masters pass a
// waiting master, that a locked RAM sequence regains the port after at most
// one other request, and that the owner matches the previous two-master
// logic while the SC-55 is idle.
#include "Vddr_arbiter_tb.h"
#include <cinttypes>
#include <cstdint>
#include <cstdio>
#include <deque>
#include <random>

static Vddr_arbiter_tb t;
static std::mt19937_64 rng(3);
static uint64_t now = 0;
static int errors = 0;
#define CHECK(c, ...) do { if (!(c)) { if (errors++ < 20) { std::printf("FAIL line %d at %" PRIu64 ": ", __LINE__, now); std::printf(__VA_ARGS__); std::printf("\n"); } } } while (0)
static bool chance(int percent) { return int(rng() % 100) < percent; }

enum Master { RAM = 0, VIDEO = 1, SC55 = 2 };
struct Request { uint32_t addr; bool we; uint16_t sel; uint32_t data[4]; int id; uint64_t serial; };
static uint64_t next_serial = 1;
static Request make(bool we, int id = 0)
{
    Request r{};
    r.addr = uint32_t(rng() & 0xffffff);
    r.we = we;
    r.sel = we ? uint16_t(rng()) | 1 : 0xffff;
    for (auto &w : r.data) w = uint32_t(rng());
    r.id = id;
    r.serial = next_serial++;
    return r;
}

struct Port {
    std::deque<Request> queue, outstanding;
    bool demand = true;        // RAM: STB stays asserted through STALL
    uint64_t passed = 0;       // other masters' requests accepted while this one waited
    uint64_t max_passed = 0;
    bool lock_seen = false;    // a locked sequence ran while this request waited
};
static Port ports[3];

// RAM lock: a locked read and write pair keeps CYC and LOCK until the write's ACK.
static int lock_phase = 0;     // 0 none, 1 issuing, 2 waiting for the last ACK
static int locked_others = 0;
static uint64_t locks = 0;

struct Op { Master master; Request request; uint64_t ready; };
static std::deque<Op> controller;
static uint64_t last_ready = 0;
static uint64_t accepted[3];

static int stall_percent = 20;
static void clock_cycle(bool sc55_enabled, int load)
{
    // Masters queue new work.
    if (load == 0) {
    } else if (lock_phase == 0 && ports[RAM].queue.empty() && ports[RAM].outstanding.empty() && chance(1)) {
        Request read = make(false, 0), write = make(true, 2);
        write.addr = read.addr;
        ports[RAM].queue.push_back(read);
        ports[RAM].queue.push_back(write);
        ports[RAM].demand = true;
        lock_phase = 1;
        locked_others = 0;
        ++locks;
    } else if (lock_phase == 0 && ports[RAM].queue.empty() && chance(load)) {
        const int id = int(rng() % 4);
        ports[RAM].queue.push_back(make(id & 2, id));
        ports[RAM].demand = id == 0 || id == 2;
    }
    if (load && ports[VIDEO].queue.empty() && ports[VIDEO].outstanding.empty() && chance(load / 4 + 1)) {
        const int beats = 1 + int(rng() % 32);
        const bool we = chance(20);
        for (int i = 0; i < beats; ++i) ports[VIDEO].queue.push_back(make(we));
    }
    if (load && sc55_enabled && ports[SC55].queue.empty() && ports[SC55].outstanding.empty() && chance(load / 2 + 1))
        // Mostly single refills, sometimes a pipelined run of up to 24 requests.
        for (int i = chance(80) ? 1 : 2 + int(rng() % 23); i > 0; --i)
            ports[SC55].queue.push_back(make(chance(30)));

    // Controller replies in order.
    const bool reply = !controller.empty() && controller.front().ready <= now;
    t.ctl_ack = reply;
    t.ctl_ack_aux = reply ? (controller.front().master == SC55 ? 8 : controller.front().master == VIDEO ? 4 : 0) |
                            controller.front().request.id : 0;
    t.ctl_stall = chance(stall_percent);

    const bool locked = lock_phase != 0;
    auto drive = [&](bool background_stb) {
        const Request *r = ports[RAM].queue.empty() ? nullptr : &ports[RAM].queue.front();
        t.ram_offer = r != nullptr;
        t.ram_stb = r && (ports[RAM].demand || background_stb);
        t.ram_we = r && r->we;
        t.ram_id = r ? r->id : 0;
        t.ram_addr = r ? r->addr : 0;
        t.ram_sel = r ? r->sel : 0;
        for (int i = 0; i < 4; ++i) t.ram_wdata[i] = r ? r->data[i] : 0;
        t.ram_lock = locked;
        t.ram_cyc = r || !ports[RAM].outstanding.empty() || locked;
        const Request *v = ports[VIDEO].queue.empty() ? nullptr : &ports[VIDEO].queue.front();
        t.video_stb = v != nullptr;
        t.video_cyc = v || !ports[VIDEO].outstanding.empty();
        t.video_we = v && v->we;
        t.video_addr = v ? v->addr : 0;
        t.video_sel = v ? v->sel : 0;
        for (int i = 0; i < 4; ++i) t.video_wdata[i] = v ? v->data[i] : 0;
        const Request *s = ports[SC55].queue.empty() ? nullptr : &ports[SC55].queue.front();
        t.sc55_stb = s != nullptr;
        t.sc55_cyc = s || !ports[SC55].outstanding.empty();
        t.sc55_we = s && s->we;
        t.sc55_addr = s ? s->addr : 0;
        t.sc55_sel = s ? s->sel : 0;
        for (int i = 0; i < 4; ++i) t.sc55_wdata[i] = s ? s->data[i] : 0;
    };
    t.clk = 0;
    drive(false);
    t.eval();
    // Background RAM traffic asserts STB only in a slot without STALL.
    drive(!t.ram_stall);
    t.eval();

    if (!t.reset) {
        const bool owner_video = t.ctl_aux & 4, owner_sc55 = t.ctl_aux & 8;
        if (!sc55_enabled)
            CHECK(owner_video == bool(t.reference_video_owner), "video owner %d, previous logic %d",
                  int(owner_video), int(t.reference_video_owner));
        CHECK(!(owner_video && owner_sc55), "two owners");

        // ACK routing.
        if (reply) {
            const Op &op = controller.front();
            CHECK(int(t.ram_ack) + int(t.video_ack) + int(t.sc55_ack) == 1, "ACK reaches %d masters",
                  int(t.ram_ack) + int(t.video_ack) + int(t.sc55_ack));
            const Master m = t.ram_ack ? RAM : t.video_ack ? VIDEO : SC55;
            CHECK(m == op.master, "ACK for master %d reached master %d", op.master, m);
            Port &p = ports[op.master];
            CHECK(!p.outstanding.empty() && p.outstanding.front().serial == op.request.serial,
                  "ACK out of order for master %d", op.master);
            if (!p.outstanding.empty()) p.outstanding.pop_front();
            if (op.master == RAM) CHECK(t.ram_ack_id == op.request.id, "RAM ACK id %d, expected %d", t.ram_ack_id, op.request.id);
            if (op.master == RAM && lock_phase == 2 && p.outstanding.empty() && p.queue.empty()) lock_phase = 0;
            controller.pop_front();
        } else {
            CHECK(!t.ram_ack && !t.video_ack && !t.sc55_ack, "ACK without a reply");
        }

        // Acceptance and request fields.
        const bool stbs[3] = {bool(t.ram_stb), bool(t.video_stb), bool(t.sc55_stb)};
        const bool stalls[3] = {bool(t.ram_stall), bool(t.video_stall), bool(t.sc55_stall)};
        int takers = 0, taker = -1;
        for (int m = 0; m < 3; ++m)
            if (stbs[m] && !stalls[m]) { ++takers; taker = m; }
        const bool controller_takes = t.ctl_stb && !t.ctl_stall;
        CHECK(takers == int(controller_takes), "%d masters accepted, controller %d", takers, int(controller_takes));
        CHECK(t.ctl_cyc == (t.ram_cyc || t.video_cyc || t.sc55_cyc), "CYC");
        if (controller_takes && takers == 1) {
            Port &p = ports[taker];
            const Request r = p.queue.front();
            CHECK(t.ctl_addr == r.addr && bool(t.ctl_we) == r.we && t.ctl_sel == r.sel &&
                  t.ctl_wdata[0] == r.data[0] && t.ctl_wdata[3] == r.data[3], "fields of master %d", taker);
            CHECK((t.ctl_aux & 3) == (taker == RAM ? r.id : 0) || taker != RAM, "RAM id in AUX");
            p.queue.pop_front();
            p.outstanding.push_back(r);
            accepted[taker]++;
            for (int m = 0; m < 3; ++m)
                if (m != taker && !ports[m].queue.empty()) ports[m].passed++;
            if (!p.lock_seen) p.max_passed = std::max(p.max_passed, p.passed);
            p.passed = 0;
            p.lock_seen = false;
            if (lock_phase != 0 && taker != RAM) ++locked_others;
            if (taker == RAM && lock_phase == 1 && p.queue.empty()) lock_phase = 2;
            const uint64_t ready = std::max(now + 5 + rng() % 26, last_ready + 1);
            last_ready = ready;
            controller.push_back({Master(taker), r, ready});
        }
        if (lock_phase != 0)
            for (auto &p : ports) p.lock_seen = true;
        CHECK(locked_others <= 1, "%d other requests during a locked sequence", locked_others);
    }
    t.clk = 1;
    t.eval();
    ++now;
}

int main()
{
    t.reset = 1;
    for (int i = 0; i < 4; ++i) clock_cycle(false, 0);
    t.reset = 0;
    // The SC-55 idle: the owner must follow the previous two-master logic.
    for (int i = 0; i < 400000; ++i) clock_cycle(false, 5 + int(i / 20000) * 5);
    const uint64_t two_master[3] = {accepted[0], accepted[1], accepted[2]};
    // All three masters at increasing load, then saturated.
    for (int i = 0; i < 600000; ++i) clock_cycle(true, 5 + int(i / 30000) * 5);
    stall_percent = 5;
    for (int i = 0; i < 200000; ++i) clock_cycle(true, 100);
    // Drain.
    for (int i = 0; i < 2000; ++i) clock_cycle(true, 0);
    for (auto &p : ports) CHECK(p.queue.empty() && p.outstanding.empty(), "requests left over");
    // Turn limits: a waiting master sees at most one other master's 16-request
    // turn, a turn change, then the next master's 16-request turn.
    const char *names[3] = {"RAM", "video", "SC-55"};
    for (int m = 0; m < 3; ++m) {
        CHECK(ports[m].max_passed <= 33, "%s waited behind %" PRIu64 " requests", names[m], ports[m].max_passed);
        std::printf("%s: %" PRIu64 " requests (%" PRIu64 " with the SC-55 idle), at most %" PRIu64
                    " other requests while waiting\n", names[m], accepted[m], two_master[m], ports[m].max_passed);
    }
    std::printf("%" PRIu64 " locked sequences\n", locks);
    t.final();
    std::printf("%s: %d errors\n", errors ? "FAILED" : "PASSED", errors);
    return errors != 0;
}
