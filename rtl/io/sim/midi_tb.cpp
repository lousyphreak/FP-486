// Drives the SB Pro DSP and MPU-401 through their I/O ports and checks the
// shared MIDI port's byte strobe and 8N1 line.
#include "Vmidi_tb.h"
#include <algorithm>
#include <cstdio>
#include <vector>

static Vmidi_tb t;
static std::vector<int> strobe, line;
static int errors = 0;
static const int BIT = 100;   // 3.125 MHz / 31,250 baud
static int line_bit = -1, line_value = 0, line_phase = 0;

#define CHECK(c, ...) do { if (!(c)) { ++errors; std::printf("FAIL %s:%d: ", __FILE__, __LINE__); std::printf(__VA_ARGS__); std::printf("\n"); } } while (0)

static void tick() {
    t.clk = 0; t.eval(); t.clk = 1; t.eval();
    if (t.byte_valid) strobe.push_back(t.byte_data);
    // Line decoder: find a start bit, then sample each bit at its centre.
    if (line_bit < 0) {
        if (!t.tx) { line_bit = 0; line_phase = 0; line_value = 0; }
        return;
    }
    if (++line_phase != BIT / 2 + line_bit * BIT) return;
    if (line_bit == 0) CHECK(!t.tx, "start bit not low at its centre");
    else if (line_bit <= 8) line_value |= t.tx << (line_bit - 1);
    else { CHECK(t.tx, "stop bit not high"); line.push_back(line_value); line_bit = -2; }
    ++line_bit;
}
static void ticks(int n) { while (n--) tick(); }

// One access, held until the device acknowledges it.
static uint32_t io(bool dsp, bool write, int addr, int sel, uint32_t wdata) {
    t.dsp_cyc = dsp; t.mpu_cyc = !dsp; t.we = write; t.addr = addr; t.sel = sel; t.wdata = wdata;
    for (int n = 0; tick(), !(dsp ? t.dsp_ack : t.mpu_ack); ++n)
        if (n > 1000000) { CHECK(false, "no acknowledge"); break; }
    uint32_t r = dsp ? t.dsp_rdata : t.mpu_rdata;
    t.dsp_cyc = 0; t.mpu_cyc = 0; t.we = 0;
    ticks(3);
    return r;
}
// DSP ports relative to 220h: 226 reset, 22A read, 22C write/status, 22E read status.
static void dsp_reset_port(int v) { io(true, true, 1, 4, uint32_t(v) << 16); }
static int dsp_read() { return (io(true, false, 2, 4, 0) >> 16) & 0xff; }
static int dsp_read_status() { return (io(true, false, 3, 4, 0) >> 16) & 0xff; }
static int dsp_write_status() { return io(true, false, 3, 1, 0) & 0xff; }
static void dsp_write(int v) {
    for (int n = 0; dsp_write_status() & 0x80; ++n) { CHECK(n < 100000, "DSP stayed busy"); if (n >= 100000) return; ticks(10); }
    io(true, true, 3, 1, v);
}
static int dsp_get() {
    for (int n = 0; !(dsp_read_status() & 0x80); ++n) { if (n > 20000) { CHECK(false, "no DSP data"); return -1; } ticks(10); }
    return dsp_read();
}
static void dsp_full_reset() { dsp_reset_port(1); ticks(10); dsp_reset_port(0); CHECK(dsp_get() == 0xaa, "DSP reset did not return AAh"); }
// MPU ports: 330h data (lane 0), 331h status/command (lane 1).
static int mpu_status() { return (io(false, false, 0, 2, 0) >> 8) & 0xff; }
static int mpu_read() { return io(false, false, 0, 1, 0) & 0xff; }
static void mpu_command(int v) { io(false, true, 0, 2, uint32_t(v) << 8); }
static void mpu_data(int v) {
    for (int n = 0; mpu_status() & 0x40; ++n) { CHECK(n < 100000, "MPU stayed busy"); if (n >= 100000) return; ticks(10); }
    io(false, true, 0, 1, v);
}
// A reset holds commands for 14 ms and sends All Notes Off and Reset All
// Controllers on every channel.
static const int RESET_WAIT = 3125 * 15;
static std::vector<int> device_reset() {
    std::vector<int> v;
    for (int ch = 0; ch < 16; ++ch)
        for (int b : {0xb0 | ch, 0x7b, 0x00, 0xb0 | ch, 0x79, 0x00}) v.push_back(b);
    return v;
}

// Long enough for the 96 bytes of a device reset.
static void drain() { ticks(BIT * 10 * 120); }
static void expect_bytes(const std::vector<int> &want, const char *what) {
    drain();
    CHECK(strobe == want, "%s: strobe got %zu bytes", what, strobe.size());
    CHECK(line == want, "%s: line got %zu bytes", what, line.size());
    for (size_t i = 0; i < want.size() && i < strobe.size(); ++i)
        CHECK(strobe[i] == want[i], "%s byte %zu: strobe %02x want %02x", what, i, strobe[i], want[i]);
    strobe.clear(); line.clear();
}

int main() {
    t.reset = 1; ticks(5); t.reset = 0; ticks(5);
    dsp_full_reset();

    // 38h sends one byte. The next command byte is parsed normally.
    dsp_write(0x38); dsp_write(0x90);
    dsp_write(0xe1);
    CHECK(dsp_get() == 0x04 && dsp_get() == 0x05, "DSP version after 38h");
    expect_bytes({0x90}, "DSP 38h");

    // UART mode: every write is MIDI, including command codes, until reset.
    dsp_write(0x35);
    for (int b : {0x90, 0x3c, 0x64, 0x38, 0xe1}) dsp_write(b);
    expect_bytes({0x90, 0x3c, 0x64, 0x38, 0xe1}, "DSP UART");
    dsp_full_reset();
    dsp_write(0xe1);
    CHECK(dsp_get() == 0x04 && dsp_get() == 0x05, "DSP version after leaving UART mode");
    expect_bytes({}, "DSP after reset");

    // MIDI read commands are accepted without effect.
    dsp_write(0x30); dsp_write(0x31); dsp_write(0xe1);
    CHECK(dsp_get() == 0x04 && dsp_get() == 0x05, "DSP version after 30h/31h");

    // MPU-401: idle status, reset acknowledge, version, revision.
    CHECK(mpu_status() == 0xbf, "MPU idle status %02x", mpu_status());
    CHECK(!t.mpu_irq, "MPU IRQ idle");
    mpu_command(0xff);
    CHECK(t.mpu_irq, "MPU IRQ after reset command");
    CHECK(mpu_status() == 0x3f, "MPU status with ACK pending");
    CHECK(mpu_read() == 0xfe, "MPU reset ACK");
    CHECK(mpu_status() == 0xbf && !t.mpu_irq, "MPU queue empty after ACK");
    ticks(RESET_WAIT);
    mpu_command(0xac);
    CHECK(mpu_read() == 0xfe && mpu_read() == 0x15, "MPU version");
    mpu_command(0xad);
    CHECK(mpu_read() == 0xfe && mpu_read() == 0x01, "MPU revision");
    CHECK(mpu_read() == 0xfe, "MPU empty read");
    // Intelligent-mode data without a request is not sent. Other commands
    // are acknowledged.
    mpu_data(0x90);
    mpu_command(0x8a);
    CHECK(mpu_read() == 0xfe, "MPU ACK for an intelligent command");
    expect_bytes(device_reset(), "MPU reset");

    // UART mode.
    mpu_command(0x3f);
    CHECK(mpu_read() == 0xfe, "MPU UART ACK");
    for (int b : {0xc0, 0x00, 0x90, 0x40, 0x7f}) mpu_data(b);
    mpu_command(0xac);
    CHECK(mpu_status() == 0xbf, "MPU ignores commands other than reset in UART mode");
    expect_bytes({0xc0, 0x00, 0x90, 0x40, 0x7f}, "MPU UART");
    mpu_command(0xff);
    CHECK(mpu_status() == 0xbf && !t.mpu_irq, "MPU UART reset sends no ACK");
    mpu_data(0x55);
    expect_bytes(device_reset(), "MPU after leaving UART mode");
    ticks(RESET_WAIT);

    // Back-pressure: a burst fills the shared queue and the DSP reports busy,
    // while the MPU takes its bytes into its own buffer with the busy bit
    // clear. Every byte leaves, each source's in its write order; across the
    // two, a buffered MPU byte may pass a DSP byte waiting for the queue, as
    // two MIDI ports on separate cables would.
    mpu_command(0x3f);
    CHECK(mpu_read() == 0xfe, "MPU UART ACK");
    dsp_write(0x34);
    std::vector<int> want_dsp, want_mpu;
    bool mpu_busy = false;
    for (int i = 0; i < 40; ++i) {
        if (mpu_status() & 0x40) mpu_busy = true;
        if (i % 2) { dsp_write(i); want_dsp.push_back(i); } else { mpu_data(0x80 + i); want_mpu.push_back(0x80 + i); }
    }
    CHECK(!mpu_busy, "MPU busy in UART mode with its buffer nearly empty");
    CHECK(dsp_write_status() & 0x80, "DSP not busy with the queue full");
    // Fill the MPU's 256-byte buffer until it reports busy. A write while
    // the MPU reports busy still waits for room in its buffer.
    for (int n = 0; !(mpu_status() & 0x40) && n < 400; ++n) {
        io(false, true, 0, 1, 0x55);
        want_mpu.push_back(0x55);
    }
    CHECK(mpu_status() & 0x40, "expected busy before the buffered write");
    io(false, true, 0, 1, 0x66);
    want_mpu.push_back(0x66);
    // The MPU leaves the queue's last entries to the DSP: a full MPU buffer
    // does not make the DSP busy, and a byte it takes then is not lost.
    CHECK(!(dsp_write_status() & 0x80), "DSP busy from the MPU's bytes alone");
    dsp_write(0x27);
    want_dsp.push_back(0x27);
    ticks(BIT * 10 * 340);
    drain();
    // The DSP's bytes are 1 to 39, odd; the MPU's are 80h and up, 55h and 66h.
    for (std::vector<int> *v : {&strobe, &line}) {
        std::vector<int> got_dsp, got_mpu;
        for (int b : *v) (b < 0x28 ? got_dsp : got_mpu).push_back(b);
        CHECK(got_dsp == want_dsp, "interleaved burst: %zu DSP bytes in order of %zu", got_dsp.size(), want_dsp.size());
        CHECK(got_mpu == want_mpu, "interleaved burst: %zu MPU bytes in order of %zu", got_mpu.size(), want_mpu.size());
    }
    strobe.clear(); line.clear();

    // An MPU reset's device reset fills the queue up to the MPU's share. The
    // DSP is not busy then, and a 38h byte goes out among the MPU's:
    // Creative's Windows 3.1 driver resets the MPU and sends E3h at once,
    // without looking at the busy bit.
    dsp_full_reset();
    mpu_command(0xff);
    ticks(1000);
    CHECK(!(dsp_write_status() & 0x80), "DSP busy with the MPU's bytes");
    io(true, true, 3, 1, 0xe3);
    for (const char *c = "COPYRIGHT (C) CREATIVE TECHNOLOGY LTD, 1992."; ; ++c) {
        int got = dsp_get();
        CHECK(got == *c, "E3h string");
        if (got != *c || !*c) break;
    }
    CHECK(!(dsp_write_status() & 0x80), "DSP busy before 38h");
    io(true, true, 3, 1, 0x38);
    CHECK(!(dsp_write_status() & 0x80), "DSP busy before 38h's byte with only the MPU's bytes queued");
    io(true, true, 3, 1, 0x7e);
    ticks(BIT * 10 * 120);
    for (std::vector<int> *v : {&strobe, &line}) {
        auto at = std::find(v->begin(), v->end(), 0x7e);
        CHECK(at != v->end(), "38h byte missing");
        if (at != v->end()) v->erase(at);
    }
    expect_bytes(device_reset(), "MPU reset around a DSP byte");

    std::printf("%s: %d errors\n", errors ? "FAILED" : "PASSED", errors);
    return errors != 0;
}
