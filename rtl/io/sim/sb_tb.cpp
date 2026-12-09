// SPDX-License-Identifier: GPL-2.0-or-later
// Drives the Sound Blaster DSP and mixer RTL (sb_dsp.sv, sb_mixer.sv) and
// DOSBox Staging's Sound Blaster (soundblaster.cpp, fetched by the Makefile
// at a pinned commit, prepared by sb_reference_patch.py and compiled into this
// file) with the same port accesses and the same DMA memory, and compares:
//   - every value read from 224h, 225h, 226h, 22Ah, 22Ch (bits 6:0), 22Eh,
//     22Fh;
//   - the 8-bit and 16-bit pending interrupts before every access, and the
//     number of times each was raised;
//   - every DMA transfer unit, read or written, with its channel and value;
//   - every output frame: left and right values in order, or the speaker
//     muted where DOSBox outputs silence; each direct DAC write;
//   - the frame rate: the RTL's phase increment against DOSBox's channel
//     rate, and the spacing of the frames the RTL emits;
//   - every MIDI byte;
//   - the mixer's outputs after every mixer write.
//
// Time: DOSBox moves DMA data in chunks per millisecond. Here the reference
// moves exactly the units the RTL has taken, frame by frame (and at the end of
// each block), by calling its DMA routine directly, so both raise their
// interrupts in the same clock. Its timed events (end of reset, F2h, 80h) run
// at the clock DOSBox scheduled them for.
//
// Where the test follows real hardware or the SPEC instead of DOSBox:
//   - Input: DOSBox plays B8h-BFh and C8h-CFh as output, ignores 2Ch, 98h and
//     99h, and writes all 24h bytes at once. The reference runs input
//     commands through its output state machine with the DMA reads replaced
//     by writes of silence (80h/00h, 8000h/0000h), as the RTL records.
//   - 1Fh and 7Fh (auto-init ADPCM with reference, DSP 2.00+) play; DOSBox
//     skips them.
//   - 91h and 99h use the 48h block size; DOSBox reuses whatever argument
//     bytes the previous command left.
//   - 45h/47h continue auto-init (SB16); DOSBox ignores them.
//   - MIDI UART mode (34h-37h): every write goes to MIDI until a DSP reset;
//     DOSBox does not implement it.
//   - High-speed mode: the RTL ignores writes until the block ends or a
//     reset, so none are sent; a reset there keeps the rate, block size,
//     speaker and E2h state ("restores all the DSP parameters to their states
//     prior to entering the high-speed DMA mode", Creative's guide).
//   - SB16 D1h/D3h set the flag D8h reads without muting (Creative's guide);
//     DOSBox ignores them and always answers FFh.
//   - 2-bit ADPCM: DOSBox's table has +6 where the pattern (and -16 in the same
//     row) gives +16; sb_reference_patch.py corrects it.
//   - The write-status busy bit is not compared: DOSBox derives it from its
//     chunk timing.
//   - The IRQ line: the RTL raises it while either interrupt is pending;
//     DOSBox lowers its PIC request on a 22Eh read even while a 16-bit
//     interrupt waits. The pending bits are compared instead.
//   - The mixer is a CT1745 in every card type (SPEC), so it is compared
//     against DOSBox's SB16 mixer for every type, with 0Ch and 0Eh handled as
//     on DOSBox's SB Pro 2 (stored, filter bit kept); the SB 2.0 DSP ignores
//     the stereo bit. Mixer reset and power-on set master, voice and FM to
//     24 and CD to 0 (Creative's defaults; DOSBox uses 31), and 3Bh-47h,
//     line, mic, 0Ch and 0Eh to the CT1745's defaults, which DOSBox leaves
//     alone; 3Eh and 40h
//     read back as written, where DOSBox drops 3Eh and reads its ESS
//     identification at 40h. 82h bit 2 shows the MPU-401 interrupt. 80h/81h
//     and 52Ch writes without a valid bit leave the setting alone.
//   - Rates: DOSBox limits the channel rate to 5,000-45,454 Hz, the RTL to
//     1,000-45,454 Hz. DOSBox halves the rate on the mixer's stereo bit for
//     every command (only the 8-bit PCM commands of DSP 3.xx pair samples),
//     and its rate follows 40h/41h only while its transfer runs; those frames
//     are not rate-checked.
//   - 8-bit samples become {sample, 00h} (SPEC); DOSBox's mixer, which is not
//     part of the card, stretches positive values to reach 32767.
//   - The speaker: DOSBox silences frames when it reads their DMA data (a whole
//     ADPCM byte at once), the RTL flags them when it emits them; a frame that
//     either side silenced is not compared by value.
// The random runs avoid what DOSBox models only as an artefact of its
// buffers: changing the mixer's stereo bit during a transfer, a stereo sample
// left over into a transfer of another width or a mono or ADPCM transfer,
// odd 16-bit stereo blocks over the 8-bit channel (DOSBox counts the left-over
// sample in bytes there), ADPCM with the stereo bit, and a new transfer of
// another format or direction while one runs. They also wait for the E2h byte
// before reprogramming DMA, and do not write in the clock of a DMA acknowledge
// or block end, where the two sides would see the events in another order.
//
// Usage: Vsb_tb CARD SCENARIO [SEED] [STEPS]   (CARD 3, 4 or 6)
#include "sb_dosbox.h"

#include <cstdlib>
#include <cstring>
#include <deque>
#include <random>

#ifndef CLOCK_HZ
#error "CLOCK_HZ must match the RTL parameter"
#endif

static uint64_t now = 0;

#include "soundblaster_tb.cpp"

#include "Vsb_tb.h"

static bool trace = false;

static Vsb_tb *t;
static int errors = 0;
#define FAIL(...)                                                                                  \
    do {                                                                                           \
        if (++errors <= 30) {                                                                      \
            std::printf("FAIL at clock %llu: ", (unsigned long long)now);                          \
            std::printf(__VA_ARGS__);                                                              \
            std::printf("\n");                                                                     \
        }                                                                                          \
    } while (0)

static int card = 6;
static bool reference = true;
static std::mt19937_64 rng(1);
static long rnd(long n) { return long(rng() % uint64_t(n)); }

// ---- Statistics -----------------------------------------------------------
static long n_access = 0, n_reads = 0, n_frames = 0, n_dac = 0, n_units = 0, n_writes = 0, n_midi = 0;
static long n_rate_checks = 0, n_rate_skipped = 0, n_late = 0, n_spacing = 0, n_mixer_checks = 0;
static long n_skipped_writes = 0, n_muted = 0, n_raise8 = 0, n_raise16 = 0, n_ref_activate = 0;
static long n_cmd[256];

// ---- Reference environment ------------------------------------------------
static SectionProp ref_section;
SectionProp *get_section(const char *) { return &ref_section; }
static MixerChannelPtr ref_channel;
MixerChannelPtr MIXER_AddChannel(std::function<void(int)>, int rate, const char *, const std::set<ChannelFeature> &) {
    ref_channel = std::make_shared<MixerChannel>();
    ref_channel->rate = rate;
    return ref_channel;
}
static int ref_rate = 0, ref_request = 0;
void tb_ref_rate(int r) { ref_rate = r; }
void tb_requested_rate(int r) { ref_request = r; }

// Frames with the speaker state when DOSBox made them: it silences frames
// as it reads the DMA data (a whole ADPCM byte at once), the RTL as it emits.
struct RefFrame {
    AudioFrame frame;
    bool muted;
};
static std::deque<RefFrame> ref_frames;
void tb_ref_frame(const AudioFrame &f) { ref_frames.push_back({f, !sb.speaker_enabled}); }

static std::deque<uint8_t> ref_midi, rtl_midi;
void MIDI_RawOutByte(uint8_t data) { ref_midi.push_back(data); }

struct RefEvent {
    PIC_EventHandler handler;
    double due;
    uint32_t value;
};
static std::vector<RefEvent> ref_events;
void PIC_ActivateIRQ(uint8_t) { ++n_ref_activate; }
void PIC_DeActivateIRQ(uint8_t) {}
void PIC_AddEvent(PIC_EventHandler handler, double delay_ms, uint32_t value) {
    // DOSBox's DMA and mixer pacing is replaced by the lockstep.
    if (handler != dsp_finish_reset && handler != dsp_raise_irq_event) return;
    ref_events.push_back({handler, double(now) + delay_ms * CLOCK_HZ / 1000.0, value});
}
void PIC_RemoveEvents(PIC_EventHandler handler) {
    for (size_t i = 0; i < ref_events.size();)
        if (ref_events[i].handler == handler) ref_events.erase(ref_events.begin() + long(i));
        else ++i;
}
double PIC_FullIndex() { return double(now) * 1000.0 / CLOCK_HZ; }

// ---- DMA memory -------------------------------------------------------------
// Each channel has a buffer of units (bytes on 0-3, words on 5-7) that wraps,
// as an auto-init DMA channel would. Each side has its own copy.
struct Buffer {
    std::vector<uint16_t> data;
    size_t pos = 0;
};
static Buffer memory[2][8]; // [0] RTL, [1] reference
struct Unit {
    uint8_t channel;
    bool write;
    uint16_t value;
};
static std::deque<Unit> units[2][8]; // per side and channel
static DmaChannel ref_dma[8];
static bool ref_input = false; // the reference runs an input command

DmaChannel *DMA_GetChannel(uint8_t n) {
    if (n >= 8 || n == 4) return nullptr;
    return &ref_dma[n];
}
static uint16_t take_unit(int side, uint8_t ch, bool write, uint16_t value) {
    Buffer &b = memory[side][ch];
    if (b.data.empty()) b.data.assign(64, 0);
    if (write) b.data[b.pos] = value;
    else value = b.data[b.pos];
    b.pos = (b.pos + 1) % b.data.size();
    units[side][ch].push_back({ch, write, value});
    if (trace) std::printf("%llu %s unit ch%u %s %04x pos %zu\n", (unsigned long long)now, side ? "ref" : "rtl", ch,
                           write ? "W" : "R", value, b.pos);
    return value;
}
static uint16_t ref_silence() {
    const bool sign = sb.dma.sign;
    if (sb.dma.mode == DmaMode::Pcm16Bit) return sign ? 0x0000 : 0x8000;
    return sign ? 0x00 : 0x80;
}
size_t DmaChannel::Read(size_t n, uint8_t *buffer) {
    for (size_t i = 0; i < n; ++i) {
        uint16_t v;
        if (ref_input) {
            v = ref_silence();
            // 16-bit samples over the 8-bit channel: low byte, then high.
            if (sb.dma.mode == DmaMode::Pcm16BitAliased) v = (i & 1) ? (sb.dma.sign ? 0x00 : 0x80) : 0x00;
            v = take_unit(1, number, true, v);
        } else v = take_unit(1, number, false, 0);
        if (is_16bit) {
            buffer[2 * i] = uint8_t(v);
            buffer[2 * i + 1] = uint8_t(v >> 8);
        } else buffer[i] = uint8_t(v);
    }
    return n;
}
size_t DmaChannel::Write(size_t n, const uint8_t *buffer) {
    for (size_t i = 0; i < n; ++i)
        take_unit(1, number, true, is_16bit ? uint16_t(buffer[2 * i] | buffer[2 * i + 1] << 8) : buffer[i]);
    return n;
}

static void compare_units() {
    for (int ch = 0; ch < 8; ++ch)
    while (!units[0][ch].empty() && !units[1][ch].empty()) {
        Unit a = units[0][ch].front(), b = units[1][ch].front();
        units[0][ch].pop_front();
        units[1][ch].pop_front();
        ++n_units;
        if (a.write) ++n_writes;
        if (a.channel != b.channel || a.write != b.write || a.value != b.value)
            FAIL("DMA unit ch%u %s %04x, reference ch%u %s %04x", a.channel, a.write ? "write" : "read", a.value,
                 b.channel, b.write ? "write" : "read", b.value);
    }
}

// ---- Testbench hooks into the reference ---------------------------------
static bool tb_uart = false, tb_last_auto = false, tb_new_style = false, sb16_speaker = true;
static void prepare_old_sized(DmaMode mode, uint32_t size) {
    sb.dma.sign = false;
    sb.dma.singlesize = size;
    sb.dma.chan = DMA_GetChannel(sb.hw.dma8);
    dsp_do_dma_transfer(mode, sb.freq_hz / (sb.mixer.stereo_enabled ? 2 : 1), false, sb.mixer.stereo_enabled);
}
bool tb_dsp_command_hook() {
    const uint8_t c = sb.dsp.cmd;
    const bool sb16 = sb.type == SbType::SB16;
    auto start = [&](bool input, bool autoinit, bool new_style) {
        ref_input = input;
        tb_last_auto = autoinit;
        tb_new_style = new_style;
    };
    switch (c) {
    case 0x14: case 0x15: case 0x16: case 0x17: case 0x74: case 0x75: case 0x76: case 0x77:
        start(false, false, false);
        return false;
    case 0x1c: case 0x7d: case 0x90:
        start(false, true, false);
        return false;
    case 0x91:
        start(false, false, false);
        prepare_old_sized(DmaMode::Pcm8Bit, sb.dma.autosize);
        return true;
    case 0x24:
        start(true, false, false);
        dsp_prepare_dma_old(DmaMode::Pcm8Bit, false, false);
        return true;
    case 0x2c: case 0x98:
        start(true, true, false);
        dsp_prepare_dma_old(DmaMode::Pcm8Bit, true, false);
        return true;
    case 0x99:
        start(true, false, false);
        prepare_old_sized(DmaMode::Pcm8Bit, sb.dma.autosize);
        return true;
    case 0x1f: case 0x7f:
        start(false, true, false);
        sb.adpcm.haveref = true;
        dsp_prepare_dma_old(c == 0x1f ? DmaMode::Adpcm2Bit : DmaMode::Adpcm3Bit, true, false);
        return true;
    case 0x34: case 0x35: case 0x36: case 0x37:
        tb_uart = true;
        return true;
    case 0x45: case 0x47:
        if (sb16 && tb_last_auto && sb.dma.mode != DmaMode::None) sb.dma.autoinit = true;
        return true;
    case 0xd1: case 0xd3:
        if (!sb16) return false;
        sb16_speaker = c == 0xd1;
        return true;
    case 0xd8:
        if (!sb16) return false;
        dsp_flush_data();
        dsp_add_data(sb16_speaker ? 0xff : 0x00);
        return true;
    default:
        if (sb16 && c >= 0xb0 && c <= 0xcf) start(c & 0x08, c & 0x04, true);
        return false;
    }
}

// ---- Configuration and the mixer reference --------------------------------
struct BoardConfig {
    int type = 6, irq = 5, dma8 = 1, dma16 = 5;
    bool alias = false;
    int dma16_channel() const { return alias ? dma8 : dma16; }
    uint32_t value() const { return uint32_t(type | irq << 4 | dma8 << 8 | dma16_channel() << 12); }
} board;
static void apply_config() {
    sb.hw.irq = uint8_t(board.irq);
    sb.hw.dma8 = uint8_t(board.dma8);
    sb.hw.dma16 = board.alias ? 0xff : uint8_t(board.dma16);
}
static bool type3_stereo = false; // the SB 2.0 DSP ignores the stereo bit
static const uint8_t EXT_DEFAULTS[13] = {0x00, 0x1f, 0x15, 0x0b, 0x00, 0x00, 0x00, 0x00,
                                         0x00, 0x80, 0x80, 0x80, 0x80};
static void ref_mixer_write(uint8_t v);
static void ref_mixer_hardware_defaults() {
    for (int i = 0; i < 13; ++i) sb.mixer.unhandled[0x3b + i] = EXT_DEFAULTS[i];
    // Creative's reset levels, DOSBox resets these four to 31; line and CD
    // start at 24 as well (Creative: 0), so that they play out of the box.
    for (int side = 0; side < 2; ++side)
        sb.mixer.master[side] = sb.mixer.dac[side] = sb.mixer.fm[side] = sb.mixer.cda[side] = sb.mixer.lin[side] = 24;
    sb.mixer.mic = 0;
    sb.mixer.unhandled[0x0c] = 0;
    const uint8_t index = sb.mixer.index;
    sb.mixer.index = 0x0e;
    ref_mixer_write(0x00);
    sb.mixer.index = index;
}
static uint8_t ref_mixer_read() {
    const uint8_t i = sb.mixer.index;
    if (i == 0x3e || i == 0x40) return sb.mixer.unhandled[i];
    const SbType type = sb.type;
    if (i == 0x0c || i == 0x0e) sb.type = SbType::SBPro2;
    else if (i != 0x82) sb.type = SbType::SB16;
    const bool stereo = sb.mixer.stereo_enabled;
    if (card == 3) sb.mixer.stereo_enabled = type3_stereo;
    uint8_t r = ctmixer_read();
    sb.mixer.stereo_enabled = stereo;
    sb.type = type;
    if (i == 0x82) r |= uint8_t(t->mpu_irq << 2);
    return r;
}
static void ref_mixer_write(uint8_t v) {
    const uint8_t i = sb.mixer.index;
    switch (i) {
    case 0x3e: sb.mixer.unhandled[i] = v; return;
    case 0x80:
        if (v & 1) board.irq = 2;
        else if (v & 2) board.irq = 5;
        else if (v & 4) board.irq = 7;
        else if (v & 8) board.irq = 10;
        apply_config();
        return;
    case 0x81:
        if (v & 1) board.dma8 = 0;
        else if (v & 2) board.dma8 = 1;
        else if (v & 8) board.dma8 = 3;
        board.alias = !(v & 0xe0);
        if (v & 0x20) board.dma16 = 5;
        else if (v & 0x40) board.dma16 = 6;
        else if (v & 0x80) board.dma16 = 7;
        apply_config();
        return;
    default: break;
    }
    const SbType type = sb.type;
    sb.type = (i == 0x0c || i == 0x0e) ? SbType::SBPro2 : SbType::SB16;
    ctmixer_write(v);
    sb.type = type;
    if (i == 0x00) ref_mixer_hardware_defaults();
    if (i == 0x0e && card == 3) {
        type3_stereo = sb.mixer.stereo_enabled;
        sb.mixer.stereo_enabled = false;
        dsp_change_stereo(false);
    }
}
static void check_mixer_outputs() {
    if (!reference) return;
    ++n_mixer_checks;
    const bool stereo = card == 3 ? type3_stereo : sb.mixer.stereo_enabled;
    struct {
        const char *name;
        unsigned rtl, ref;
    } f[] = {
        {"master_l", t->master_l, sb.mixer.master[0]}, {"master_r", t->master_r, sb.mixer.master[1]},
        {"voice_l", t->voice_l, sb.mixer.dac[0]},      {"voice_r", t->voice_r, sb.mixer.dac[1]},
        {"fm_l", t->fm_l, sb.mixer.fm[0]},             {"fm_r", t->fm_r, sb.mixer.fm[1]},
        {"line_l", t->line_l, sb.mixer.lin[0]},        {"line_r", t->line_r, sb.mixer.lin[1]},
        {"cd_l", t->cd_l, sb.mixer.cda[0]},            {"cd_r", t->cd_r, sb.mixer.cda[1]},
        {"output_switches", t->output_switches, unsigned(sb.mixer.unhandled[0x3c] & 0x1f)},
        {"output_gain_l", t->output_gain_l, unsigned(sb.mixer.unhandled[0x41] >> 6)},
        {"output_gain_r", t->output_gain_r, unsigned(sb.mixer.unhandled[0x42] >> 6)},
        {"treble_l", t->treble_l, unsigned(sb.mixer.unhandled[0x44] >> 4)},
        {"treble_r", t->treble_r, unsigned(sb.mixer.unhandled[0x45] >> 4)},
        {"bass_l", t->bass_l, unsigned(sb.mixer.unhandled[0x46] >> 4)},
        {"bass_r", t->bass_r, unsigned(sb.mixer.unhandled[0x47] >> 4)},
        {"pcm_stereo", t->pcm_stereo, stereo},
        {"pcm_filter", t->pcm_filter, card == 4 && sb.mixer.filter_enabled},
        {"card_type", t->card_type, unsigned(board.type)},
        {"irq_select", t->irq_select, unsigned(board.irq)},
        {"dma8_channel", t->dma8_channel, unsigned(board.dma8)},
        {"dma16_channel", t->dma16_channel, unsigned(board.dma16_channel())},
    };
    for (auto &x : f)
        if (x.rtl != x.ref) FAIL("mixer output %s %u, expected %u", x.name, x.rtl, x.ref);
}

// ---- Clock ----------------------------------------------------------------
static int dma_latency = 12;
static bool pend8 = false, pend16 = false, last_dack8 = false, last_dack16 = false;
static uint64_t due8 = 0, due16 = 0;
static bool slow_midi = false;
static int midi_queue = 0, midi_timer = 0;
static const int MIDI_BYTE_CLOCKS = CLOCK_HZ / 3125;

static bool last_irq8 = false, last_irq16 = false, last_frame_ready = false;
static long ref_raise8 = 0, ref_raise16 = 0;
static bool ref_last8 = false, ref_last16 = false;
static long pending_units = 0; // taken by the RTL, not yet by the reference
static int16_t built_left = 0, built_right = 0;
static bool built_input = false;
static uint64_t last_tick = 0;
static bool spacing_valid = false;
static uint64_t irq_due = 0;

static void ref_poll_irq() {
    if (!reference) return;
    if (sb.irq.pending_8bit && !ref_last8) ++ref_raise8;
    if (sb.irq.pending_16bit && !ref_last16) ++ref_raise16;
    ref_last8 = sb.irq.pending_8bit;
    ref_last16 = sb.irq.pending_16bit;
}
// Hands the RTL's units to the reference's DMA routine.
static void ref_transfer(long n) {
    if (!reference) return;
    // DOSBox reads all of a single-cycle block's last 3 ms at once.
    sb.dma.min = 0;
    play_dma_transfer(uint32_t(n));
    pending_units = 0;
    ref_poll_irq();
}
static void flush_units() {
    if (pending_units) ref_transfer(pending_units);
}

static int rate_want = -1; // a rate to check once the RTL's increment is current
static void check_rate() {
    if (!reference) return;
    // DOSBox halves the rate on the mixer's stereo bit for every command;
    // the RTL only for the 8-bit PCM commands of DSP 3.xx.
    const bool adpcm = sb.dma.mode >= DmaMode::Adpcm2Bit && sb.dma.mode <= DmaMode::Adpcm4Bit;
    if ((tb_new_style || adpcm) && sb.mixer.stereo_enabled) {
        ++n_rate_skipped;
        return;
    }
    // DOSBox's rate only follows 40h/41h while its transfer runs: frames
    // the RTL still plays after DOSBox's transfer ended are not checked.
    if (sb.dma.mode == DmaMode::None || sb.mode == DspMode::None) return;
    rate_want = std::clamp(ref_request, 1000, 45454);
}
static void check_increment() {
    if (rate_want < 0 || t->phase_hold) return;
    const double inc = double(rate_want) * 4294967296.0 / CLOCK_HZ;
    ++n_rate_checks;
    if (std::fabs(double(t->frame_increment) - inc) > 1.0)
        FAIL("phase increment %u for %d Hz, expected %.1f (DOSBox asks %d Hz, sets %d Hz)", t->frame_increment,
             int(std::lround(double(t->frame_increment) * CLOCK_HZ / 4294967296.0)), inc, ref_request, ref_rate);
    rate_want = -1;
}

static void compare_frame() {
    ++n_frames;
    if (ref_frames.empty()) {
        FAIL("frame %d/%d that the reference does not have", built_left, built_right);
        return;
    }
    const RefFrame rf = ref_frames.front();
    ref_frames.pop_front();
    const int l = int(std::lround(rf.frame.left)), r = int(std::lround(rf.frame.right));
    if (rf.muted && (l != 0 || r != 0)) FAIL("reference frame %d/%d with the speaker off", l, r);
    if (t->dac_muted || rf.muted) {
        ++n_muted;
        return;
    }
    if (l != built_left || r != built_right)
        FAIL("frame %d/%d, reference %d/%d", built_left, built_right, l, r);
}

static void step() {
    // The DMA controller: a request is answered after some clocks if it is
    // still there, never in the clock after an acknowledge.
    bool d8 = false, d16 = false;
    if (pend8 && now >= due8) {
        d8 = t->dreq8;
        pend8 = false;
    } else if (!pend8 && t->dreq8 && !last_dack8) {
        pend8 = true;
        due8 = now + 1 + uint64_t(rnd(dma_latency));
    }
    if (pend16 && now >= due16) {
        d16 = t->dreq16;
        pend16 = false;
    } else if (!pend16 && t->dreq16 && !last_dack16) {
        pend16 = true;
        due16 = now + 1 + uint64_t(rnd(dma_latency));
    }
    t->dack8 = d8;
    t->dack16 = d16;
    const uint8_t ch8 = t->dma8_channel, ch16 = t->dma16_channel;
    if (d8) t->dma8_rdata = uint8_t(memory[0][ch8].data.empty() ? 0 : memory[0][ch8].data[memory[0][ch8].pos]);
    if (d16) t->dma16_rdata = memory[0][ch16].data.empty() ? 0 : memory[0][ch16].data[memory[0][ch16].pos];
    if (slow_midi) {
        if (midi_queue && ++midi_timer >= MIDI_BYTE_CLOCKS) {
            midi_timer = 0;
            --midi_queue;
        }
        t->midi_ready = midi_queue <= 14;
    } else t->midi_ready = 1;

    t->clk = 0;
    t->eval();
    const bool unit = t->unit, frame_done = t->frame_done, block_end = t->block_end, pcm = t->pcm;
    const bool writing = t->identify_pending || t->input_mode;
    if (d8) take_unit(0, ch8, writing, writing ? t->dma8_wdata : t->dma8_rdata);
    if (trace && (d8 || d16))
        std::printf("%llu dack%s writing %d unit %d run %d fmt %d hs %d\n", (unsigned long long)now, d8 ? "8" : "16",
                    writing, t->unit, t->run, t->format, t->highspeed);
    if (d16) take_unit(0, ch16, t->input_mode, t->input_mode ? t->dma16_wdata : t->dma16_rdata);
    t->clk = 1;
    t->eval();
    ++now;
    last_dack8 = d8;
    last_dack16 = d16;

    // Lockstep: a finished frame, an ADPCM byte or the end of a block passes
    // the RTL's units to the reference.
    if (unit) ++pending_units;
    if (reference) {
        if (unit && (!pcm || frame_done)) ref_transfer(pending_units);
        else if (block_end) {
            if (pending_units) ref_transfer(pending_units);
            else if (sb.mode == DspMode::Dma && sb.dma.left == 0 && sb.dma.mode != DmaMode::None) ref_transfer(0);
        }
    }
    compare_units();

    if (t->frame_ready && !last_frame_ready) {
        built_left = int16_t(t->frame_left);
        built_right = int16_t(t->frame_right);
        built_input = t->frame_input;
        if (reference) {
            compare_frame();
            check_rate();
        }
    }
    last_frame_ready = t->frame_ready;
    check_increment();

    if (t->dac_valid) {
        if (t->dac_streaming) {
            if (int16_t(t->dac_left) != built_left || int16_t(t->dac_right) != built_right)
                FAIL("emitted %d/%d, built %d/%d", int16_t(t->dac_left), int16_t(t->dac_right), built_left,
                     built_right);
            const uint32_t phase = uint32_t(t->dac_phase) << 16;
            const uint32_t inc = t->frame_increment;
            if (phase <= inc) {
                // On time: the wrap, one frame period after the previous.
                if (spacing_valid) {
                    const double period = 4294967296.0 / inc, d = double(now - last_tick);
                    ++n_spacing;
                    if (std::fabs(d - period) > 1.0) FAIL("frame after %.0f clocks, period %.2f", d, period);
                }
                last_tick = now;
                spacing_valid = true;
            } else {
                ++n_late;
                spacing_valid = false;
            }
        } else if (reference) {
            ++n_dac;
            spacing_valid = false;
            const int v = sb.speaker_enabled ? int(lut_u8to16[sb.dsp.in.data[0]]) : 0;
            if (sb.mode != DspMode::Dac) FAIL("direct DAC write, reference mode %d", int(sb.mode));
            if (t->dac_muted) {
                if (v != 0) FAIL("DAC muted, reference %d", v);
            } else if (int16_t(t->dac_left) != v || int16_t(t->dac_right) != v)
                FAIL("DAC %d/%d, reference %d", int16_t(t->dac_left), int16_t(t->dac_right), v);
        }
    }
    static uint32_t last_increment = 0;
    if (!t->dac_streaming || t->frame_increment != last_increment) spacing_valid = false;
    last_increment = t->frame_increment;

    if (t->midi_valid) {
        rtl_midi.push_back(t->midi_data);
        if (slow_midi && ++midi_queue > 16) FAIL("MIDI queue overrun");
    }
    while (!rtl_midi.empty() && !ref_midi.empty()) {
        ++n_midi;
        if (rtl_midi.front() != ref_midi.front())
            FAIL("MIDI byte %02x, reference %02x", rtl_midi.front(), ref_midi.front());
        rtl_midi.pop_front();
        ref_midi.pop_front();
    }

    const bool rose8 = t->irq8_pending && !last_irq8;
    if (rose8) ++n_raise8;
    if (t->irq16_pending && !last_irq16) ++n_raise16;
    last_irq8 = t->irq8_pending;
    last_irq16 = t->irq16_pending;
    if (t->irq != (t->irq8_pending || t->irq16_pending)) FAIL("IRQ line differs from the pending bits");

    // F2h and 80h: the RTL raises its interrupt within a few clocks of DOSBox's
    // event (the 80h timer accumulates the rate's rounding).
    if (irq_due && now >= irq_due) {
        if (!t->irq8_pending && sb.irq.pending_8bit) FAIL("F2h/80h interrupt late");
        irq_due = 0;
    }
    // Reference events due by now.
    for (size_t i = 0; i < ref_events.size();) {
        if (ref_events[i].due <= double(now)) {
            RefEvent e = ref_events[i];
            ref_events.erase(ref_events.begin() + long(i));
            if (e.handler == dsp_raise_irq_event && !sb.irq.pending_8bit && !t->irq8_pending) irq_due = now + 8;
            e.handler(e.value);
            ref_poll_irq();
            i = 0;
        } else ++i;
    }
    // Nor early: an 8-bit interrupt the reference does not have must be one
    // of its events about to fall due.
    if (reference && rose8 && !block_end && !sb.irq.pending_8bit) {
        bool soon = false;
        for (auto &e : ref_events) soon |= e.handler == dsp_raise_irq_event && e.due <= double(now) + 8;
        if (!soon) FAIL("8-bit interrupt the reference does not raise");
    }
}
static void idle(long n) {
    while (n-- > 0) step();
}
static void idle_us(double us) { idle(long(us * CLOCK_HZ / 1e6)); }

// Waits until the pending interrupts agree and no reference event is about
// to fall due, so that both sides see the access in the same state.
static long frame_clocks() {
    return t->frame_increment ? long(4294967296.0 / t->frame_increment) + 1 : 1000;
}
static void settle() {
    if (!reference) return;
    for (long n = 0;; ++n) {
        bool near = false;
        for (auto &e : ref_events)
            if (e.due > double(now) - 3 && e.due < double(now) + 4) near = true;
        const bool agree = t->irq8_pending == sb.irq.pending_8bit && t->irq16_pending == sb.irq.pending_16bit;
        if (agree && !near) return;
        if (n > 2 * frame_clocks() + 200) {
            FAIL("pending interrupts 8-bit %d 16-bit %d, reference %d %d", t->irq8_pending, t->irq16_pending,
                 sb.irq.pending_8bit, sb.irq.pending_16bit);
            return;
        }
        step();
    }
}

// ---- Port access ----------------------------------------------------------
static int ref_port_read(uint16_t port) {
    if (!reference && port != 0x52c) return -1;
    switch (port) {
    case 0x224: return sb.mixer.index;
    case 0x225: return ref_mixer_read();
    case 0x52c: return -1;
    default: {
        int v = read_sb(port, io_width_t::byte);
        ref_poll_irq();
        return v;
    }
    }
}
static bool ref_highspeed_reset = false;
static bool flush_before_write = false; // the next DSP write may abandon a partial frame
static void ref_port_write(uint16_t port, uint8_t v) {
    if (!reference) return;
    switch (port) {
    case 0x224: sb.mixer.index = v; return;
    case 0x225: ref_mixer_write(v); return;
    case 0x226:
        if ((v & 1) && sb.dsp.state != DspState::Reset) {
            flush_units();
            ref_frames.clear();
            tb_uart = false;
            if (t->highspeed) {
                // Creative: the reset only ends high-speed mode.
                const auto freq = sb.freq_hz;
                const auto autosize = sb.dma.autosize;
                const bool speaker = sb.speaker_enabled, speaker16 = sb16_speaker;
                const auto e2 = sb.e2;
                write_sb(port, v, io_width_t::byte);
                sb.freq_hz = freq;
                sb.dma.autosize = autosize;
                sb.speaker_enabled = speaker;
                sb16_speaker = speaker16;
                sb.e2 = e2;
                ref_highspeed_reset = true;
            } else {
                write_sb(port, v, io_width_t::byte);
                sb16_speaker = true;
            }
        } else write_sb(port, v, io_width_t::byte);
        ref_poll_irq();
        return;
    case 0x22c:
        if (tb_uart) {
            ref_midi.push_back(v);
            return;
        }
        if (sb.dsp.cmd == DspNoCommand) ++n_cmd[v];
        write_sb(port, v, io_width_t::byte);
        ref_poll_irq();
        return;
    default: write_sb(port, v, io_width_t::byte); return;
    }
}

static uint32_t io(uint16_t port, bool we, uint32_t value, bool dword = false) {
    settle();
    // A command or reset in the clock of a DMA acknowledge would reach the
    // two sides in a different order; let the acknowledge pass first.
    if (we && (port == 0x22c || port == 0x226))
        while (pend8 || pend16 || t->block_end) step();
    if (we && port == 0x22c) {
        if (flush_before_write) flush_units();
        flush_before_write = false;
    }
    const int lane = port & 3;
    t->cyc = 1;
    t->stb = 1;
    t->we = we;
    t->addr = port >> 2;
    t->sel = dword ? 0xf : 1u << lane;
    t->wdata = dword ? value : (value & 0xff) << (8 * lane);
    int ref = -2;
    if (trace)
        std::printf("%llu %s %03x %02x | ref mode %d dma %d left %u auto %d p8 %d | rtl run %d fmt %d p8 %d\n",
                    (unsigned long long)now, we ? "out" : "in ", port, we ? value & 0xff : 0, int(sb.mode),
                    int(sb.dma.mode), sb.dma.left, sb.dma.autoinit, sb.irq.pending_8bit, t->run, t->format,
                    t->irq8_pending);
    if (we) {
        ref_port_write(port, uint8_t(value));
    } else ref = ref_port_read(port);
    step();
    t->stb = 0;
    long n = 0;
    while (!t->ack) {
        if (++n > 1000) {
            FAIL("no acknowledge from %03x", port);
            std::exit(1);
        }
        step();
    }
    const uint32_t rdata = t->rdata;
    t->cyc = 0;
    t->we = 0;
    ++n_access;
    if (we && port == 0x225) {
        step();
        check_mixer_outputs();
    }
    if (dword) return rdata;
    const int got = (rdata >> (8 * lane)) & 0xff;
    if (!we && ref >= 0) {
        ++n_reads;
        int mask = port == 0x22c ? 0x7f : 0xff;
        if ((got & mask) != (ref & mask)) FAIL("read %03x %02x, reference %02x", port, got, ref);
    }
    idle(2 + rnd(6));
    return uint32_t(got);
}
static uint8_t inb(uint16_t port) { return uint8_t(io(port, false, 0)); }
static void outb(uint16_t port, uint8_t v) { io(port, true, v); }

// ---- Driver ---------------------------------------------------------------
// Writes a DSP byte once the busy bit clears. In high-speed mode the DSP
// takes no writes, and none are sent.
static bool dsp_write(uint8_t v, long wait_us = 5000) {
    const long limit = long(wait_us * 1e-6 * CLOCK_HZ);
    for (long n = 0; t->busy; ++n) {
        if (t->highspeed && n > 2000) {
            ++n_skipped_writes;
            return false;
        }
        if (n > limit) {
            FAIL("DSP busy for %ld us", wait_us);
            return false;
        }
        step();
    }
    inb(0x22c);
    if (t->busy) return dsp_write(v, wait_us);
    // A DMA command that abandons a transfer hands over its partial frame.
    outb(0x22c, v);
    return true;
}
static void dsp(std::initializer_list<int> bytes) {
    for (int b : bytes) dsp_write(uint8_t(b));
}
// Sends a command whose last byte may start a transfer: the RTL's units of a
// partial frame go to the reference first, unless the transfer continues.
static void dsp_start(std::initializer_list<int> bytes) {
    std::vector<int> v(bytes);
    for (size_t i = 0; i + 1 < v.size(); ++i) dsp_write(uint8_t(v[i]));
    const bool running = sb.mode == DspMode::Dma || sb.mode == DspMode::DmaPause || sb.mode == DspMode::DmaMasked;
    const uint8_t c = uint8_t(v[0]);
    const bool autoinit = c == 0x1c || c == 0x2c || c == 0x1f || c == 0x7d || c == 0x7f || c == 0x90 ||
                          c == 0x98 || (c >= 0xb0 && c <= 0xcf && (c & 4));
    const bool flush = reference && !(running && sb.dma.autoinit && !autoinit);
    for (long n = 0; t->busy && n < CLOCK_HZ / 100; ++n) step();
    flush_before_write = flush;
    dsp_write(uint8_t(v.back()));
    flush_before_write = false;
}
static int dsp_read(long tries = 2000) {
    for (long n = 0; !(inb(0x22e) & 0x80); ++n) {
        if (n > tries) {
            FAIL("no DSP data");
            return -1;
        }
        idle(50);
    }
    return inb(0x22a);
}
static void expect(int got, int want, const char *what) {
    if (got != want) FAIL("%s: %02x, expected %02x", what, got, want);
}
static void reset_dsp() {
    outb(0x226, 1);
    idle_us(3);
    outb(0x226, 0);
    expect(dsp_read(), 0xaa, "reset");
}
static void mixer_write(uint8_t index, uint8_t v) {
    outb(0x224, index);
    outb(0x225, v);
}
static uint8_t mixer_read(uint8_t index) {
    outb(0x224, index);
    return inb(0x225);
}
// A keyboard volume key: one step of both master volumes.
static void volume_key(bool up) {
    settle();
    (up ? t->volume_up : t->volume_down) = 1;
    step();
    t->volume_up = t->volume_down = 0;
    for (auto &m : sb.mixer.master) m = up ? (m < 31 ? m + 1 : m) : (m > 0 ? m - 1 : m);
    step();
    check_mixer_outputs();
}
static uint32_t config_read() { return io(0x52c, false, 0, true); }
static void config_write(uint32_t v, unsigned sel) {
    settle();
    t->cyc = 1;
    t->stb = 1;
    t->we = 1;
    t->addr = 0x52c >> 2;
    t->sel = sel;
    t->wdata = v;
    step();
    t->stb = 0;
    while (!t->ack) step();
    t->cyc = 0;
    t->we = 0;
    ++n_access;
    // Model.
    if (sel & 1) {
        int ty = v & 0xf, irq = (v >> 4) & 0xf;
        if (ty == 3 || ty == 4 || ty == 6) board.type = ty;
        if (irq == 2 || irq == 5 || irq == 7 || irq == 10) board.irq = irq;
    }
    if (sel & 2) {
        int d8 = (v >> 8) & 0xf, d16 = (v >> 12) & 0xf;
        if (d8 == 0 || d8 == 1 || d8 == 3) board.dma8 = d8;
        if (d16 >= 5 && d16 <= 7) {
            board.dma16 = d16;
            board.alias = false;
        } else if (d16 == board.dma8) board.alias = true;
    }
    if (reference) apply_config();
    idle(4);
    check_mixer_outputs();
}

// Waits for an interrupt of the running transfer and acknowledges it.
static bool wait_irq(bool bits16, double timeout_ms = 200) {
    const long limit = long(timeout_ms * 1e-3 * CLOCK_HZ);
    for (long n = 0; !(bits16 ? t->irq16_pending : t->irq8_pending); ++n) {
        if (n > limit) {
            FAIL("no %d-bit interrupt", bits16 ? 16 : 8);
            return false;
        }
        step();
    }
    if (bits16) {
        expect(mixer_read(0x82) & 2, 2, "82h");
        inb(0x22f);
    } else inb(0x22e);
    return true;
}
// Waits until the RTL has no transfer or frame left.
static void wait_quiet(double timeout_ms = 200) {
    const long limit = long(timeout_ms * 1e-3 * CLOCK_HZ);
    for (long n = 0; t->run == 2 || t->frame_ready || t->dac_streaming; ++n) {
        if (n > limit) {
            FAIL("transfer does not end");
            return;
        }
        step();
    }
    idle(20);
}

static void fill(uint8_t ch, size_t units, int kind) {
    std::vector<uint16_t> d(units);
    for (size_t i = 0; i < units; ++i) {
        switch (kind) {
        case 0: d[i] = uint16_t(rng()); break;
        case 1: d[i] = uint16_t(128 + 100 * std::sin(i * 0.2)); break; // 8-bit wave
        default: d[i] = uint16_t(int16_t(20000 * std::sin(i * 0.05))); break;
        }
        if (ch < 4) d[i] &= 0xff;
    }
    for (int s = 0; s < 2; ++s) {
        memory[s][ch].data = d;
        memory[s][ch].pos = 0;
    }
}
// Programs the DMA controller once the E2h byte has gone out.
static void dma_program(uint8_t ch, size_t units, int kind = 0) {
    for (long n = 0; (t->identify_pending || pend8 || pend16) && n < 100000; ++n) step();
    fill(ch, units, kind);
}

// End of a scenario: everything taken by one side was taken by the other.
static void finish() {
    for (long n = 0; (t->dac_streaming || t->frame_ready) && n < CLOCK_HZ / 20; ++n) step();
    idle(200);
    settle();
    flush_units();
    compare_units();
    for (int ch = 0; ch < 8; ++ch)
        if (!units[0][ch].empty() || !units[1][ch].empty())
            FAIL("channel %d: %zu DMA units left on the RTL side, %zu on the reference side", ch,
                 units[0][ch].size(), units[1][ch].size());
    if (!ref_frames.empty()) FAIL("%zu reference frames the RTL never built", ref_frames.size());
    if (!rtl_midi.empty() || !ref_midi.empty())
        FAIL("%zu MIDI bytes left on the RTL side, %zu on the reference side", rtl_midi.size(), ref_midi.size());
    if (reference && (n_raise8 != ref_raise8 || n_raise16 != ref_raise16))
        FAIL("interrupts raised 8-bit %ld 16-bit %ld, reference %ld %ld", n_raise8, n_raise16, ref_raise8,
             ref_raise16);
    if (reference)
        for (int ch = 0; ch < 8; ++ch)
            if (memory[0][ch].data != memory[1][ch].data) FAIL("DMA memory of channel %d differs", ch);
}

// ---- Scenarios ------------------------------------------------------------
static int dma8() { return board.dma8; }
static int dma16() { return board.dma16_channel(); }

static void scenario_detect() {
    reset_dsp();
    dsp({0xe1});
    const int major = dsp_read(), minor = dsp_read();
    expect(major << 8 | minor, card == 3 ? 0x0201 : card == 4 ? 0x0302 : 0x0405, "version");
    for (int v : {0x00, 0x55, 0xaa, 0xff}) {
        dsp({0xe0, v});
        expect(dsp_read(), uint8_t(~v), "E0h");
    }
    dsp({0xe4, 0x5a});
    dsp({0xe8});
    expect(dsp_read(), 0x5a, "test register");
    inb(0x22a); // empty: the last value again
    inb(0x22a);
    dsp({0xe3});
    std::string s;
    for (int c; (c = dsp_read()) > 0;) s += char(c);
    if (s != "COPYRIGHT (C) CREATIVE TECHNOLOGY LTD, 1992.") FAIL("copyright '%s'", s.c_str());
    dsp({0xf8});
    dsp_read();
    dsp({0xd8});
    dsp_read();
    if (card == 6) {
        // Creative's driver looks for the ASP like this.
        dsp({0x04, 0xf1});
        dsp({0x0e, 0x83, 0x12});
        for (int i = 0; i < 3; ++i) {
            dsp({0x0f, 0x83});
            dsp_read();
        }
        dsp({0x04, 0x00});
        dsp({0x0f, 0x83});
        dsp_read();
        dsp({0x0f, 0x09});
        dsp_read();
        dsp({0x05, 0x01, 0x02});
        dsp({0x08, 0x03});
        dsp_read();
        dsp({0x08, 0x05});
        for (int v : {0x0b, 0x0e, 0x0f, 0x23, 0x37, 0x99}) {
            dsp({0xf9, v});
            dsp_read();
        }
    } else {
        dsp({0x04});
        dsp_read();
    }
    // A reset in the middle of a command.
    dsp_write(0x40);
    reset_dsp();
    dsp({0xe8});
    expect(dsp_read(), 0x5a, "test register after reset");
    // DMA channel identification.
    dma_program(uint8_t(dma8()), 64);
    for (int v : {0xa5, 0x00, 0xff, 0x37, 0x81, 0x10, 0x42, 0x99, 0x24}) {
        dsp({0xe2, v});
        for (long n = 0; t->identify_pending && n < 10000; ++n) step();
    }
    reset_dsp();
    dsp({0xe2, 0x5a});
    for (long n = 0; t->identify_pending && n < 10000; ++n) step();
    // Mixer.
    for (int i = 0; i < 0x90; ++i) mixer_read(uint8_t(i));
    inb(0x224);
    for (int i : {0x04, 0x22, 0x26, 0x28, 0x2e}) {
        for (int v : {0x00, 0xff, 0x99, 0x5a, 0x13})
            mixer_write(uint8_t(i), uint8_t(v)), mixer_read(uint8_t(i));
        for (int j = 0x30; j <= 0x3a; ++j) mixer_read(uint8_t(j));
    }
    for (int i = 0x30; i <= 0x47; ++i) {
        mixer_write(uint8_t(i), uint8_t(rng()));
        mixer_read(uint8_t(i));
    }
    for (int i : {0x02, 0x06, 0x08, 0x0a, 0x0c, 0x0e, 0x14, 0x40, 0x3e}) {
        mixer_write(uint8_t(i), uint8_t(rng()));
        mixer_read(uint8_t(i));
        for (int j = 0x22; j <= 0x3a; ++j) mixer_read(uint8_t(j));
    }
    // CT1335 registers read the right channel.
    for (int i : {0x30, 0x34, 0x36}) {
        mixer_write(uint8_t(i), 0x48);
        mixer_write(uint8_t(i + 1), 0xb0);
    }
    for (int i : {0x02, 0x06, 0x08}) mixer_read(uint8_t(i));
    // The volume keys step both master volumes, each between 0 and 31.
    for (int n = 0; n < 75; ++n) {
        volume_key(n < 25 || n >= 65);
        for (int i : {0x30, 0x31, 0x22, 0x02}) mixer_read(uint8_t(i));
    }
    mixer_write(0x0e, 0x00);
    mixer_write(0x00, 0x00);
    for (int i = 0; i < 0x90; ++i) mixer_read(uint8_t(i));
    // 80h-82h: interrupt and DMA selection, interrupt status.
    for (int v : {0x01, 0x04, 0x08, 0x06, 0x00, 0x02}) {
        mixer_write(0x80, uint8_t(v));
        mixer_read(0x80);
    }
    for (int v : {0x01, 0x08, 0x20, 0x42, 0x80, 0x0b, 0x00, 0x22}) {
        mixer_write(0x81, uint8_t(v));
        mixer_read(0x81);
    }
    mixer_read(0x82);
    t->mpu_irq = 1;
    mixer_read(0x82);
    t->mpu_irq = 0;
    expect(config_read() & 0xffff, board.value(), "52Ch");
}

static void play8(int command, int length, int tc_or_rate, bool auto_init, int blocks) {
    dma_program(uint8_t(dma8()), size_t(length * 2 + 7), 1);
    if (tc_or_rate < 256) dsp({0x40, tc_or_rate});
    else dsp({0x41, tc_or_rate >> 8, tc_or_rate & 0xff});
    if (auto_init) {
        dsp({0x48, (length - 1) & 0xff, (length - 1) >> 8});
        dsp_start({command});
        for (int i = 0; i < blocks; ++i) wait_irq(false);
        dsp({0xda});
        wait_irq(false);
    } else {
        for (int i = 0; i < blocks; ++i) {
            dsp_start({command, (length - 1) & 0xff, (length - 1) >> 8});
            wait_irq(false);
        }
    }
    wait_quiet();
}

static void scenario_pcm8() {
    reset_dsp();
    dsp({0xd1});
    play8(0x14, 40, 0xa5, false, 3);
    play8(0x14, 1, 0xd3, false, 2);
    play8(0x15, 17, 0x83, false, 1);
    play8(0x1c, 32, 0xc0, true, 3);
    play8(0x14, 64, 0x06, false, 1); // 4,000 Hz
    play8(0x14, 30, 0xff, false, 1); // 1 MHz, limited
    // Single-cycle blocks queued during auto-init.
    dma_program(uint8_t(dma8()), 300, 1);
    dsp({0x40, 0xd3, 0x48, 19, 0});
    dsp_start({0x1c});
    wait_irq(false);
    dsp_start({0x14, 9, 0});
    wait_irq(false);
    wait_irq(false);
    wait_quiet();
    // A new single-cycle block before the old one ends.
    dsp_start({0x14, 99, 0});
    idle_us(300);
    dsp_start({0x14, 20, 0});
    wait_irq(false);
    wait_quiet();
    // Auto-init without a block size, then a zero-length auto block.
    reset_dsp();
    dsp_start({0x1c});
    wait_irq(false);
    wait_quiet();
    if (card == 6) {
        dsp({0x41, 0xac, 0x44});
        dma_program(uint8_t(dma8()), 500, 1);
        dsp_start({0xc6, 0x00, 49, 0});
        wait_irq(false);
        wait_irq(false);
        dsp({0xda});
        wait_irq(false);
        wait_quiet();
        dsp_start({0xc0, 0x10, 29, 0}); // signed mono
        wait_irq(false);
        dsp_start({0xc2, 0x00, 29, 0});
        wait_irq(false);
        wait_quiet();
    }
}

static void scenario_stereo() {
    reset_dsp();
    dsp({0xd1});
    mixer_write(0x0e, mixer_read(0x0e) | 0x22);
    // Creative's procedure: one silent byte, then the data.
    dma_program(uint8_t(dma8()), 1);
    memory[0][dma8()].data[0] = memory[1][dma8()].data[0] = 0x80;
    dsp_start({0x14, 0, 0});
    wait_irq(false);
    dma_program(uint8_t(dma8()), 600, 0);
    dsp({0x40, 0xd3, 0x48, 63, 0});
    dsp_start({0x1c});
    wait_irq(false);
    wait_irq(false);
    dsp({0xda});
    wait_irq(false);
    wait_quiet();
    // An odd block leaves a sample for the next one.
    dsp_start({0x14, 6, 0});
    wait_irq(false);
    dsp_start({0x14, 8, 0});
    wait_irq(false);
    wait_quiet();
    dsp({0x48, 4, 0});
    dsp_start({0x1c});
    for (int i = 0; i < 4; ++i) wait_irq(false);
    dsp({0xda});
    wait_irq(false);
    wait_quiet();
    if (card == 6) {
        // The SB16's own stereo commands, the mixer bit off.
        mixer_write(0x0e, 0x00);
        dsp({0x41, 0x56, 0x22});
        dsp_start({0xc6, 0x20, 39, 0});
        wait_irq(false);
        wait_irq(false);
        dsp({0xda});
        wait_irq(false);
        wait_quiet();
        dsp_start({0xc0, 0x30, 15, 0});
        wait_irq(false);
        wait_quiet();
    }
    mixer_write(0x0e, 0x00);
}

static void scenario_highspeed() {
    reset_dsp();
    dsp({0xd1});
    dma_program(uint8_t(dma8()), 400, 1);
    dsp({0x40, 0xe9, 0x48, 99, 0});
    dsp_start({0x91});
    dsp_write(0xe1); // ignored while busy
    wait_irq(false);
    wait_quiet();
    dsp({0xe1});
    dsp_read();
    dsp_read();
    if (card != 3) {
        mixer_write(0x0e, 0x02);
        dsp({0x40, 0xd3});
        dsp_start({0x91});
        wait_irq(false);
        wait_quiet();
        mixer_write(0x0e, 0x00);
    }
    dsp({0x40, 0xe0, 0x48, 49, 0});
    dsp_start({0x90});
    wait_irq(false);
    wait_irq(false);
    dsp_write(0xd3); // ignored
    // The reset ends high-speed mode and keeps the settings.
    reset_dsp();
    dsp({0xd8});
    dsp_read();
    dsp_start({0x1c});
    wait_irq(false);
    dsp({0xda});
    wait_irq(false);
    wait_quiet();
    // High-speed input.
    dsp({0x48, 29, 0});
    dsp_start({0x99});
    wait_irq(false);
    wait_quiet();
    dsp_start({0x98});
    wait_irq(false);
    reset_dsp();
}

static void scenario_adpcm() {
    reset_dsp();
    dsp({0xd1});
    struct {
        int ref, plain, autoref;
    } kinds[] = {{0x17, 0x16, 0x1f}, {0x77, 0x76, 0x7f}, {0x75, 0x74, 0x7d}};
    for (auto k : kinds) {
        for (int pass = 0; pass < 2; ++pass) {
            dma_program(uint8_t(dma8()), 400, pass ? 0 : 1);
            dsp({0x40, 0xa6});
            dsp_start({k.ref, 20, 0});
            wait_irq(false);
            dsp_start({k.plain, 30, 0});
            wait_irq(false);
            dsp_start({k.plain, 0, 0});
            wait_irq(false);
            wait_quiet();
            dsp({0x48, 24, 0});
            dsp_start({k.autoref});
            wait_irq(false);
            wait_irq(false);
            dsp_start({k.plain, 24, 0});
            wait_irq(false);
            wait_irq(false);
            wait_quiet();
        }
    }
    // Only the reference byte.
    dsp_start({0x75, 0, 0});
    wait_irq(false);
    wait_quiet();
    // Steep data that reaches the top and bottom of the step tables.
    for (auto k : kinds) {
        dma_program(uint8_t(dma8()), 200);
        for (int s = 0; s < 2; ++s)
            for (size_t i = 0; i < 200; ++i) memory[s][dma8()].data[i] = (i / 8) & 1 ? 0x77 : 0xff;
        dsp_start({k.ref, 150, 0});
        wait_irq(false);
        wait_quiet();
    }
}

static void scenario_pcm16() {
    if (card != 6) return;
    reset_dsp();
    dma_program(uint8_t(dma16()), 1000, 2);
    dsp({0x41, 0xac, 0x44});
    dsp_start({0xb6, 0x30, 63, 0}); // 16-bit stereo signed auto-init
    wait_irq(true);
    wait_irq(true);
    dsp({0xd9});
    wait_irq(true);
    wait_quiet();
    dsp_start({0xb0, 0x10, 99, 0}); // mono signed single
    wait_irq(true);
    wait_quiet();
    dsp_start({0xb0, 0x00, 49, 0}); // mono unsigned
    wait_irq(true);
    dsp_start({0xb2, 0x20, 30, 0}); // stereo unsigned, odd count
    wait_irq(true);
    dsp_start({0xb2, 0x20, 30, 0});
    wait_irq(true);
    wait_quiet();
    // Exit and continue auto-init.
    dsp({0x41, 0x2b, 0x11});
    dsp_start({0xb6, 0x10, 31, 0});
    wait_irq(true);
    dsp({0xd9});
    idle_us(100);
    dsp({0x47});
    wait_irq(true);
    wait_irq(true);
    dsp({0xd9});
    wait_irq(true);
    wait_quiet();
    // Pause and continue.
    dsp_start({0xb6, 0x10, 199, 0});
    idle_us(1000);
    dsp({0xd5});
    idle_us(500);
    mixer_read(0x82);
    dsp({0xd6});
    wait_irq(true);
    dsp_start({0xb0, 0x10, 9, 0});
    wait_irq(true);
    wait_quiet();
    // F3h and 22Fh.
    dsp({0xf3});
    idle(50);
    mixer_read(0x82);
    inb(0x22f);
    mixer_read(0x82);
    // 16-bit over the 8-bit channel.
    mixer_write(0x81, uint8_t(1 << dma8()));
    dma_program(uint8_t(dma8()), 1000, 0);
    dsp_start({0xb6, 0x30, 31, 0});
    wait_irq(true);
    wait_irq(true);
    dsp({0xd9});
    wait_irq(true);
    wait_quiet();
    dsp_start({0xb0, 0x10, 40, 0});
    wait_irq(true);
    dsp_start({0xb0, 0x00, 20, 0});
    wait_irq(true);
    wait_quiet();
    // Back to a 16-bit channel.
    mixer_write(0x81, uint8_t(1 << dma8() | 0x40));
    dma_program(uint8_t(dma16()), 300, 2);
    dsp_start({0xb0, 0x10, 30, 0});
    wait_irq(true);
    wait_quiet();
}

static void scenario_pause() {
    reset_dsp();
    dsp({0xd1});
    dma_program(uint8_t(dma8()), 2000, 1);
    dsp({0x40, 0xa6, 0x48, 199, 0});
    dsp_start({0x1c});
    idle_us(3000);
    dsp({0xd0});
    idle_us(2000);
    dsp({0xd4});
    wait_irq(false);
    dsp({0xd0});
    dsp({0xda});
    dsp({0xd4});
    wait_irq(false);
    wait_quiet();
    dsp_start({0x14, 99, 0});
    idle_us(1000);
    dsp({0xd0});
    idle_us(500);
    dsp({0xd4});
    wait_irq(false);
    wait_quiet();
    // Pause without a transfer, then continue.
    dsp({0xd0});
    dsp({0xd4});
    dsp_start({0x14, 9, 0});
    wait_irq(false);
    wait_quiet();
    // A new transfer while paused.
    dsp_start({0x14, 99, 0});
    idle_us(500);
    dsp({0xd0});
    dsp_start({0x14, 19, 0});
    wait_irq(false);
    wait_quiet();
}

static void scenario_irq() {
    reset_dsp();
    for (int i = 0; i < 3; ++i) {
        dsp({0xf2});
        wait_irq(false);
    }
    dsp({0xf2});
    idle_us(30);
    mixer_read(0x82);
    inb(0x22e);
    mixer_read(0x82);
    if (card == 6) {
        dsp({0xf3});
        idle(20);
        mixer_read(0x82);
        dsp({0xf2});
        idle_us(20);
        mixer_read(0x82);
        inb(0x22e);
        mixer_read(0x82);
        inb(0x22f);
        mixer_read(0x82);
    }
    // A transfer start clears pending interrupts.
    dsp({0xf2});
    idle_us(20);
    dma_program(uint8_t(dma8()), 100, 1);
    dsp_start({0x14, 9, 0});
    wait_irq(false);
    wait_quiet();
    // Silence.
    dsp({0x40, 0xd3});
    dsp({0x80, 99, 0});
    wait_irq(false);
    dsp({0x40, 0x9c});
    dsp({0x80, 0, 1});
    wait_irq(false);
    // A reset clears them.
    dsp({0xf2});
    idle_us(20);
    reset_dsp();
    mixer_read(0x82);
}

static void scenario_record() {
    reset_dsp();
    dma_program(uint8_t(dma8()), 300, 0);
    dsp({0x40, 0xa6});
    dsp_start({0x24, 49, 0});
    wait_irq(false);
    wait_quiet();
    dsp({0x48, 29, 0});
    dsp_start({0x2c});
    wait_irq(false);
    wait_irq(false);
    dsp({0xda});
    wait_irq(false);
    wait_quiet();
    dsp({0x20});
    dsp_read();
    if (card == 6) {
        dsp({0x42, 0x2b, 0x11});
        dma_program(uint8_t(dma8()), 300, 1);
        dsp_start({0xc0, 0x00, 39, 0});
        wait_irq(false);
        wait_quiet();
        dsp({0x42, 0x56, 0x22});
        dsp_start({0xc8, 0x10, 39, 0});
        wait_irq(false);
        dsp_start({0xce, 0x20, 19, 0});
        wait_irq(false);
        wait_irq(false);
        dsp({0xda});
        wait_irq(false);
        wait_quiet();
        dma_program(uint8_t(dma16()), 300, 0);
        dsp_start({0xb8, 0x00, 39, 0});
        wait_irq(true);
        dsp_start({0xbe, 0x30, 19, 0});
        wait_irq(true);
        dsp({0xd9});
        wait_irq(true);
        wait_quiet();
        mixer_write(0x81, uint8_t(1 << dma8()));
        dma_program(uint8_t(dma8()), 300, 0);
        dsp_start({0xb8, 0x00, 19, 0});
        wait_irq(true);
        dsp_start({0xbe, 0x30, 19, 0});
        wait_irq(true);
        dsp({0xd9});
        wait_irq(true);
        wait_quiet();
        mixer_write(0x81, uint8_t(1 << dma8() | 0x20));
    }
}

static void scenario_speaker() {
    reset_dsp();
    dsp({0xd8});
    dsp_read();
    for (int v : {0x80, 0xff, 0x00, 0x40}) dsp({0x10, v});
    dsp({0xd1});
    dsp({0xd8});
    dsp_read();
    for (int v : {0x80, 0xff, 0x00, 0x40}) dsp({0x10, v});
    dma_program(uint8_t(dma8()), 300, 1);
    dsp({0x40, 0xa6, 0x48, 39, 0});
    dsp_start({0x1c});
    wait_irq(false);
    dsp({0xd3});
    wait_irq(false);
    dsp({0xd1});
    wait_irq(false);
    dsp({0xda});
    wait_irq(false);
    wait_quiet();
    dsp({0xd3});
    dsp({0xd8});
    dsp_read();
    dsp_start({0x14, 30, 0});
    wait_irq(false);
    wait_quiet();
    dsp({0x10, 0x33});
    reset_dsp();
    dsp({0xd8});
    dsp_read();
}

static void scenario_midi() {
    reset_dsp();
    for (int i = 0; i < 20; ++i) dsp({0x38, int(rng() & 0xff)});
    slow_midi = true;
    for (int i = 0; i < 40; ++i) dsp({0x38, int(rng() & 0xff)});
    dsp({0x35});
    for (int i = 0; i < 40; ++i) dsp_write(uint8_t(rng()), 2000);
    reset_dsp();
    dsp({0xe1});
    dsp_read();
    dsp_read();
    dsp({0x34});
    for (int i = 0; i < 5; ++i) dsp_write(uint8_t(rng()), 2000);
    reset_dsp();
    for (int c : {0x36, 0x37}) {
        dsp({c});
        for (int i = 0; i < 3; ++i) dsp_write(uint8_t(rng()), 2000);
        reset_dsp();
    }
    slow_midi = false;
    for (int i = 0; i < 4; ++i) dsp({0x38, 0x90 + i});
    idle_us(2000);
}

// The configuration register and card type switch, RTL only.
static void scenario_config() {
    reference = false;
    expect(config_read() & 0xffff, 0x5156, "power-on 52Ch");
    config_write(0x7354, 0x3);
    expect(config_read() & 0xffff, board.value(), "52Ch");
    config_write(0x0f9b, 0x3); // nothing valid
    expect(config_read() & 0xffff, board.value(), "52Ch, invalid values");
    config_write(0x3306, 0x3); // 16-bit over DMA 3
    expect(config_read() & 0xffff, board.value(), "52Ch, high DMA on the 8-bit channel");
    config_write(0x0100, 0x2); // DMA 1: the 16-bit channel follows
    expect(config_read() & 0xffff, board.value(), "52Ch, 16-bit follows");
    config_write(0x6a00, 0x3);
    config_write(0x0000a3, 0x1);
    expect(config_read() & 0xffff, board.value(), "52Ch, byte lanes");
    for (int ty : {3, 4, 6}) {
        config_write(uint32_t(ty | 5 << 4), 0x1);
        reset_dsp();
        dsp({0xe1});
        int v = dsp_read() << 8;
        v |= dsp_read();
        expect(v, ty == 3 ? 0x201 : ty == 4 ? 0x302 : 0x405, "version after the type switch");
        outb(0x224, 0x82);
        expect(inb(0x225) & 0x20, ty == 6 ? 0x20 : 0, "82h bit 5");
        outb(0x224, 0x0e);
        outb(0x225, 0x20);
        if (t->pcm_filter) FAIL("filter with 0Eh bit 5 set");
        outb(0x225, 0x00);
        if (t->pcm_filter != (ty == 4)) FAIL("pcm_filter %d on card type %d", t->pcm_filter, ty);
    }
    // 80h and 81h write the register.
    outb(0x224, 0x80);
    outb(0x225, 0x04);
    outb(0x224, 0x81);
    outb(0x225, 0x28);
    if (t->irq_select != 7 || t->dma8_channel != 3 || t->dma16_channel != 5) FAIL("80h/81h");
    // The CPU reset keeps it, config_reset restores the default.
    const uint32_t before = config_read();
    t->reset = 1;
    idle(3);
    t->reset = 0;
    idle(3);
    if (config_read() != before) FAIL("CPU reset changed 52Ch");
    if (t->line_l != 24 || t->line_r != 24) FAIL("line volume after reset");
    if (t->cd_l != 24 || t->cd_r != 24) FAIL("CD volume after reset");
    if ((t->output_switches & 0x1e) != 0x1e) FAIL("line and CD switches after reset");
    // So does a guest mixer reset, as drivers do at their start.
    for (int r : {0x36, 0x37, 0x38, 0x39, 0x3c}) {
        outb(0x224, uint8_t(r));
        outb(0x225, 0x00);
    }
    if (t->line_l || t->cd_r || t->output_switches) FAIL("mixer writes before the mixer reset");
    outb(0x224, 0x00);
    outb(0x225, 0x00);
    if (t->line_l != 24 || t->line_r != 24 || t->cd_l != 24 || t->cd_r != 24) FAIL("line or CD after 00h");
    if (t->output_switches != 0x1f) FAIL("output switches %02x after 00h", t->output_switches);
    t->config_reset = 1;
    idle(3);
    t->config_reset = 0;
    idle(3);
    expect(config_read() & 0xffff, 0x5156, "52Ch after config_reset");
}

// ---- Random runs ----------------------------------------------------------
static bool silence_pending() {
    for (auto &e : ref_events)
        if (e.handler == dsp_raise_irq_event) return true;
    return false;
}
static bool running() {
    return sb.mode == DspMode::Dma || sb.mode == DspMode::DmaPause || sb.mode == DspMode::DmaMasked;
}
struct Format {
    int width; // 8 or 16 (PCM), 2/3/4 ADPCM
    bool stereo, old_style;
};
static Format last_format{0, false, false};

static void fuzz(long steps) {
    reset_dsp();
    std::vector<uint8_t> unknown;
    for (int c = 0; c < 256; ++c) {
        bool known = (c >= 0x10 && c <= 0x1f) || (c >= 0x20 && c <= 0x2f) || (c >= 0x34 && c <= 0x37) ||
                     (c >= 0x74 && c <= 0x7f) || (c >= 0x90 && c <= 0x9f) || (c >= 0xb0 && c <= 0xcf) ||
                     (c >= 0xd0 && c <= 0xdf) || c == 0x80 || c == 0xf2 || c == 0xe2 || (c >= 0x40 && c <= 0x48);
        const uint8_t length = card == 6 ? dsp_cmd_len_sb16[c] : dsp_cmd_len_sb[c];
        if (!known && length == 0) unknown.push_back(uint8_t(c));
    }
    bool dma_ready = false;
    for (long s = 0; s < steps; ++s) {
        const long r = rnd(100);
        const bool idle_dsp = !running() && sb.mode != DspMode::Dac ? true : !running();
        if (t->highspeed) {
            // The DSP takes no commands: wait for the block or reset it.
            if (rnd(3) == 0) reset_dsp();
            else {
                for (long n = 0; !t->irq8_pending && n < CLOCK_HZ / 200; ++n) step();
                if (t->irq8_pending) inb(0x22e);
            }
            continue;
        }
        if (tb_uart) {
            if (rnd(8) == 0) reset_dsp();
            else dsp_write(uint8_t(rng()), 2000);
            continue;
        }
        if (r < 30) {
            // A transfer.
            const bool sb16 = card == 6;
            const int kind = int(rnd(sb16 ? 12 : 8));
            const bool stereo_bit = sb.mixer.stereo_enabled && card != 3;
            Format f{8, stereo_bit, true};
            std::vector<int> cmd;
            const int len = int(1 + rnd(rnd(4) == 0 ? 300 : 40));
            switch (kind) {
            case 0: cmd = {0x14, (len - 1) & 0xff, (len - 1) >> 8}; break;
            case 1: cmd = {0x1c}; break;
            case 2: cmd = {0x24, (len - 1) & 0xff, (len - 1) >> 8}; break;
            case 3: cmd = {0x2c}; break;
            case 4: case 5: {
                static const int adpcm[] = {0x16, 0x17, 0x74, 0x75, 0x76, 0x77, 0x1f, 0x7d, 0x7f};
                int c = adpcm[rnd(9)];
                f = {c == 0x16 || c == 0x17 || c == 0x1f ? 2 : c == 0x74 || c == 0x75 || c == 0x7d ? 4 : 3, false, true};
                if (stereo_bit) continue;
                if (c == 0x1f || c == 0x7d || c == 0x7f) cmd = {c};
                else cmd = {c, (len - 1) & 0xff, (len - 1) >> 8};
                break;
            }
            case 6: cmd = {rnd(2) ? 0x91 : 0x99}; break;
            case 7: cmd = {rnd(2) ? 0x90 : 0x98}; break;
            default: {
                int c = 0xb0 | int(rnd(32));
                int mode = int(rnd(4)) << 4;
                f = {c & 0x10 ? 16 : 8, bool(mode & 0x20), false};
                int n = len;
                if ((c & 0x10) && f.stereo && board.alias && (n & 1)) ++n;
                cmd = {c, mode, (n - 1) & 0xff, (n - 1) >> 8};
                break;
            }
            }
            const uint8_t c0 = uint8_t(cmd[0]);
            const bool input = c0 == 0x24 || c0 == 0x2c || c0 == 0x98 || c0 == 0x99 || (c0 >= 0xb0 && (c0 & 8));
            const bool is_auto = cmd.size() == 1 ? (cmd[0] != 0x91 && cmd[0] != 0x99)
                                                  : (cmd[0] >= 0xb0 && (cmd[0] & 4));
            if (running()) {
                // Only the same format may follow a running transfer.
                if (f.width != last_format.width || f.stereo != last_format.stereo ||
                    f.old_style != last_format.old_style || input != ref_input || cmd[0] == 0x90 || cmd[0] == 0x91 ||
                    cmd[0] == 0x98 || cmd[0] == 0x99)
                    continue;
                (void)is_auto;
            } else {
                if (sb.dma.remain_size &&
                    !(f.stereo && (f.width == last_format.width) && (f.width == 8 || f.width == 16)))
                    continue;
                const bool alias16 = f.width == 16 && board.alias;
                dma_program(uint8_t(f.width == 16 && !alias16 ? dma16() : dma8()), size_t(64 + rnd(2000)), int(rnd(3)));
                dma_ready = true;
            }
            if (rnd(3) == 0) {
                if (card == 6 && rnd(2)) dsp({0x41, int(rnd(256)), int(rnd(256))});
                else dsp({0x40, int(rnd(256))});
            }
            if (rnd(3) == 0) {
                int b = int(rnd(rnd(4) == 0 ? 400 : 40));
                dsp({0x48, b & 0xff, b >> 8});
            }
            last_format = f;
            std::vector<int> v = cmd;
            switch (v.size()) {
            case 1: dsp_start({v[0]}); break;
            case 3: dsp_start({v[0], v[1], v[2]}); break;
            default: dsp_start({v[0], v[1], v[2], v[3]}); break;
            }
        } else if (r < 42) {
            // Transfer control.
            static const int ctl[] = {0xd0, 0xd4, 0xda, 0xd5, 0xd6, 0xd9, 0x45, 0x47, 0xd1, 0xd3, 0xd8};
            int c = ctl[rnd(card == 6 ? 11 : 3)];
            if (rnd(4) == 0) c = rnd(2) ? 0xd1 : 0xd3;
            dsp({c});
            if (c == 0xd8) dsp_read();
        } else if (r < 52) {
            // Other commands with replies or effects.
            switch (rnd(14)) {
            case 0: dsp({0xe1}); dsp_read(); dsp_read(); break;
            case 1: dsp({0xe0, int(rnd(256))}); dsp_read(); break;
            case 2: dsp({0xe4, int(rnd(256))}); break;
            case 3: dsp({0xe8}); dsp_read(); break;
            case 4: dsp({0xe3}); for (int i = 0; i < 50 && rnd(20); ++i) inb(0x22a); break;
            case 5: if (!silence_pending()) dsp({0xf2}); break;
            case 6: if (card == 6) dsp({0xf3}); break;
            case 7: if (!silence_pending()) dsp({0x80, int(rnd(60)), 0}); break;
            case 8: dsp({0x10, int(rnd(256))}); break;
            case 9: dsp({0x38, int(rnd(256))}); break;
            case 10: dsp({0x20}); break;
            case 11: if (!t->identify_pending) dsp({0xe2, int(rnd(256))}); break;
            case 12:
                if (card == 6) {
                    static const int asp[][3] = {{0x04, 0xf1, -1}, {0x04, 0x00, -1}, {0x0e, 0x83, 0x55},
                                                 {0x0f, 0x83, -1}, {0x0f, 0x05, -1}, {0x08, 0x03, -1},
                                                 {0x05, 1, 2},     {0xf9, 0x0e, -1}, {0xf9, 0x37, -1}};
                    auto &a = asp[rnd(9)];
                    if (a[2] >= 0) dsp({a[0], a[1], a[2]});
                    else dsp({a[0], a[1]});
                } else dsp({0x04});
                break;
            default:
                dsp({unknown[size_t(rnd(long(unknown.size())))]});
                if (rnd(3) == 0) dsp({0xf8});
                break;
            }
        } else if (r < 64) {
            static const uint16_t ports[] = {0x22e, 0x22a, 0x22c, 0x226, 0x22f, 0x224};
            inb(ports[rnd(6)]);
        } else if (r < 74) {
            // Mixer.
            uint8_t i = uint8_t(rnd(4) ? rnd(0x48) : rnd(256));
            if (rnd(2)) mixer_read(i);
            else {
                uint8_t v = uint8_t(rng());
                if ((i == 0x0e || i == 0x00) && (running() || sb.dma.remain_size)) continue;
                if (i == 0x80 && !(v & 0x0f)) v |= 2;
                if (i == 0x81) {
                    if (running() || t->identify_pending) continue;
                    if (!(v & 0x0b)) v |= 2;
                }
                mixer_write(i, v);
            }
            if (rnd(10) == 0) t->mpu_irq = !t->mpu_irq;
        } else if (r < 90) {
            if (rnd(2) && (t->irq8_pending || t->irq16_pending)) {
                if (t->irq16_pending) inb(0x22f);
                else inb(0x22e);
            } else if (running() && sb.mode == DspMode::Dma && rnd(2)) {
                const bool b16 = sb.dma.mode >= DmaMode::Pcm16Bit;
                for (long n = 0; !(b16 ? t->irq16_pending : t->irq8_pending) && n < 3 * CLOCK_HZ / 100; ++n) step();
                if (b16) inb(0x22f);
                else inb(0x22e);
            } else idle_us(double(rnd(300)));
        } else if (r < 92) {
            reset_dsp();
            last_format = {0, false, false};
        } else if (!running() && !t->identify_pending && rnd(2)) {
            static const int tcs[] = {0x06, 0x83, 0xa5, 0xd3, 0xe9, 0xf0, 0xff, 0x00};
            dsp({0x40, tcs[rnd(8)]});
        } else idle_us(double(rnd(100)));
        (void)idle_dsp;
        (void)dma_ready;
    }
    if (tb_uart || t->highspeed) reset_dsp();
    // Let it run out.
    dsp({0xda});
    if (card == 6) dsp({0xd9});
    dsp({0xd4});
    for (long n = 0; n < 3 * CLOCK_HZ / 10 && (t->run == 2 || t->frame_ready); ++n) {
        step();
        if (t->irq8_pending && rnd(64) == 0) inb(0x22e);
        if (t->irq16_pending && rnd(64) == 0) inb(0x22f);
    }
    if (t->run == 2) reset_dsp();
}

int main(int argc, char **argv) {
    if (argc < 3) {
        std::fprintf(stderr, "usage: %s CARD SCENARIO [SEED] [STEPS]\n", argv[0]);
        return 2;
    }
    card = std::atoi(argv[1]);
    trace = std::getenv("SB_TRACE") != nullptr;
    const std::string scenario = argv[2];
    const long seed = argc > 3 ? std::atol(argv[3]) : 1;
    const long steps = argc > 4 ? std::atol(argv[4]) : 2000;
    rng.seed(uint64_t(seed) * 1000 + uint64_t(card));
    if (card != 3 && card != 4 && card != 6) return 2;

    for (int i = 0; i < 256; ++i) {
        lut_u8to16[i] = int16_t((i - 128) * 256);
    }
    for (int i = 0; i < 8; ++i) {
        ref_dma[i].number = uint8_t(i);
        ref_dma[i].is_16bit = i >= 4;
    }
    t = new Vsb_tb;
    t->config_reset = 1;
    t->reset = 1;
    t->midi_ready = 1;
    idle(4);
    t->config_reset = 0;
    idle(2);
    t->reset = 0;
    idle(60);
    if (scenario != "config") {
        reference = false;
        config_write(uint32_t(card | 5 << 4), 0x1);
        reference = true;
        ref_section.values = {{"sbtype", card == 3 ? "sb2" : card == 4 ? "sbpro2" : "sb16"},
                              {"sbbase", "220"}, {"irq", "5"}, {"dma", "1"}, {"hdma", "5"}, {"sbmixer", "true"},
                              {"sbwarmup", "0"}, {"oplmode", "none"}, {"cms", "off"}, {"sb_filter", "modern"},
                              {"sb_filter_always_on", "false"}, {"opl_filter", "auto"}};
        sblaster = std::make_unique<SoundBlaster>(&ref_section);
        apply_config();
        ref_mixer_hardware_defaults();
        ref_poll_irq();
        check_mixer_outputs();
    }

    if (scenario == "detect") scenario_detect();
    else if (scenario == "pcm8") scenario_pcm8();
    else if (scenario == "stereo") scenario_stereo();
    else if (scenario == "highspeed") scenario_highspeed();
    else if (scenario == "adpcm") scenario_adpcm();
    else if (scenario == "pcm16") scenario_pcm16();
    else if (scenario == "pause") scenario_pause();
    else if (scenario == "irq") scenario_irq();
    else if (scenario == "record") scenario_record();
    else if (scenario == "speaker") scenario_speaker();
    else if (scenario == "midi") scenario_midi();
    else if (scenario == "config") scenario_config();
    else if (scenario == "fuzz") fuzz(steps);
    else {
        std::fprintf(stderr, "unknown scenario %s\n", scenario.c_str());
        return 2;
    }
    if (reference) finish();

    int distinct = 0;
    for (long c : n_cmd) distinct += c != 0;
    char name[64];
    std::snprintf(name, sizeof name, "%s%s%ld", scenario.c_str(), scenario == "fuzz" ? " " : "",
                  scenario == "fuzz" ? seed : 0L);
    if (scenario != "fuzz") std::snprintf(name, sizeof name, "%s", scenario.c_str());
    std::printf("%s card %d %s: %llu clocks, %ld accesses (%ld reads compared), %d distinct commands, %ld frames "
                "(%ld muted, %ld late, %ld spacings), %ld direct DAC, %ld DMA units (%ld written), %ld rate checks "
                "(%ld skipped), %ld MIDI bytes, IRQ 8-bit %ld 16-bit %ld, %ld mixer output checks, %ld writes "
                "skipped in high-speed mode\n",
                errors ? "FAIL" : "PASS", card, name, (unsigned long long)now, n_access, n_reads, distinct, n_frames,
                n_muted, n_late, n_spacing, n_dac, n_units, n_writes, n_rate_checks, n_rate_skipped, n_midi,
                n_raise8, n_raise16, n_mixer_checks, n_skipped_writes);
    delete t;
    return errors ? 1 : 0;
}
