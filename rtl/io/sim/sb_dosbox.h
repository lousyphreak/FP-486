// SPDX-License-Identifier: GPL-2.0-or-later
// The DOSBox Staging declarations that src/hardware/audio/soundblaster.cpp
// needs, so sb_tb.cpp can compile it as the reference. The mixer channel and
// output queue hand frames and rates to the testbench, the DMA channels read
// and write the testbench's memory, PIC events go to its scheduler, and the
// configuration, OPL, CMS, logging and message functions do nothing. The
// Makefile points the reference's own includes at empty files.
#pragma once
#include <algorithm>
#include <array>
#include <atomic>
#include <cassert>
#include <cmath>
#include <cstdarg>
#include <cstdint>
#include <cstdio>
#include <functional>
#include <map>
#include <memory>
#include <optional>
#include <set>
#include <string>
#include <string_view>
#include <vector>

using io_port_t = uint16_t;
using io_val_t = uint32_t;
using Bitu = uintptr_t;
enum class io_width_t { byte, word, dword };

template <typename T, typename U> constexpr T check_cast(U value) { return static_cast<T>(value); }
#define assertm(cond, msg) assert(cond)
#define ARRAY_LEN(a) (sizeof(a) / sizeof((a)[0]))
using std::clamp;
inline int iround(double v) { return int(std::lround(v)); }
inline int ifloor(double v) { return int(std::floor(v)); }
inline int iceil(double v) { return int(std::ceil(v)); }
constexpr double MillisInSecond = 1000.0;
constexpr uint16_t le16_to_host(uint16_t v) { return v; }
constexpr uint8_t high_nibble(uint8_t v) { return v >> 4; }
constexpr uint8_t low_nibble(uint8_t v) { return v & 0xf; }
template <typename... Args> std::string format_str(const char *, Args...) { return {}; }
template <size_t N, typename... Args> void safe_sprintf(char (&buf)[N], const char *fmt, Args... args) {
    std::snprintf(buf, N, fmt, args...);
}
inline std::vector<std::string> split(const std::string &s) {
    std::vector<std::string> out;
    size_t i = 0;
    while (i < s.size()) {
        while (i < s.size() && s[i] == ' ') ++i;
        size_t j = i;
        while (j < s.size() && s[j] != ' ') ++j;
        if (j > i) out.push_back(s.substr(i, j - i));
        i = j;
    }
    return out;
}
inline bool has_false(const std::string &s) { return s == "false" || s == "off" || s == "none" || s == "0"; }

namespace bit {
namespace literals {
constexpr uint8_t b0 = 1 << 0, b1 = 1 << 1, b2 = 1 << 2, b3 = 1 << 3, b4 = 1 << 4, b5 = 1 << 5, b6 = 1 << 6,
                  b7 = 1 << 7;
}
template <typename T, typename M> constexpr bool is(T v, M mask) { return (v & mask) == mask; }
template <typename T, typename M> constexpr bool cleared(T v, M mask) { return (v & mask) == 0; }
} // namespace bit
template <int Pos, int Width> struct bit_view {
    uint8_t val;
    bit_view &operator=(unsigned v) {
        const uint8_t mask = uint8_t(((1u << Width) - 1) << Pos);
        val = uint8_t((val & ~mask) | ((v << Pos) & mask));
        return *this;
    }
};

struct LogDiscard {
    template <typename... Args> void operator()(Args &&...) const {}
};
#define LOG(...) LogDiscard{}
#define LOG_MSG(...) ((void)0)
#define LOG_DEBUG(...) ((void)0)
#define LOG_TRACE(...) ((void)0)
#define LOG_WARNING(...) ((void)0)

namespace Notification {
enum class Source { Console };
}
template <typename... Args> void NOTIFY_DisplayWarning(Notification::Source, Args...) {}
inline void MSG_Add(const char *, const char *) {}
inline void AUTOEXEC_SetVariable(const std::string &, const std::string &) {}
inline bool BIOS_ConfigureTandyDacCallbacks() { return false; }

// MIDI: the testbench captures the reference's bytes.
void MIDI_RawOutByte(uint8_t data);
inline bool MIDI_IsAvailable() { return true; }

// OPL and CMS are not part of this test.
enum class OplMode { None, Opl2, DualOpl2, Opl3, Opl3Gold, Esfm };
inline void OPL_Init(OplMode) {}
inline void OPL_Destroy() {}
struct Section {
    virtual ~Section() = default;
};
inline void CMS_Init(Section *) {}
inline void CMS_Destroy() {}
inline void GUS_MirrorAdLibCommandPortWrite(io_port_t, io_val_t, io_width_t) {}
namespace Port {
namespace AdLib {
constexpr io_port_t Command = 0x388;
}
} // namespace Port

// Configuration: the testbench fills the values.
struct Prop {
    void SetValues(const std::vector<std::string> &) {}
    void SetHelp(const std::string &) {}
    void SetMinMax(int, int) {}
};
namespace Property {
enum class Changeable { WhenIdle };
}
struct SectionProp : Section {
    std::map<std::string, std::string> values;
    std::string GetString(const std::string &k) const { return values.at(k); }
    int GetInt(const std::string &k) const { return std::stoi(values.at(k)); }
    int GetHex(const std::string &k) const { return std::stoi(values.at(k), nullptr, 16); }
    bool GetBool(const std::string &k) const { return values.at(k) == "true"; }
    Prop prop;
    Prop *AddString(const std::string &, Property::Changeable, const char *) { return &prop; }
    Prop *AddHex(const std::string &, Property::Changeable, int) { return &prop; }
    Prop *AddInt(const std::string &, Property::Changeable, int) { return &prop; }
    Prop *AddBool(const std::string &, Property::Changeable, bool) { return &prop; }
    template <typename F> void AddUpdateHandler(F) {}
};
struct Config {
    SectionProp section;
    SectionProp *AddSection(const char *) { return &section; }
};
using ConfigPtr = std::shared_ptr<Config>;
SectionProp *get_section(const char *);
inline std::optional<bool> parse_bool_setting(const std::string &s) {
    if (s == "on" || s == "true") return true;
    if (s == "off" || s == "false") return false;
    return {};
}
inline void set_section_property_value(std::string_view, std::string_view, std::string_view) {}

// Port handlers: the testbench calls read_sb and write_sb itself.
struct IO_ReadHandleObject {
    template <typename F> void Install(io_port_t, F, io_width_t) {}
    void Uninstall() {}
};
struct IO_WriteHandleObject {
    template <typename F> void Install(io_port_t, F, io_width_t) {}
    void Uninstall() {}
};

// PIC and timer.
using PIC_EventHandler = void (*)(uint32_t);
void PIC_ActivateIRQ(uint8_t irq);
void PIC_DeActivateIRQ(uint8_t irq);
void PIC_AddEvent(PIC_EventHandler handler, double delay_ms, uint32_t value = 0);
void PIC_RemoveEvents(PIC_EventHandler handler);
double PIC_FullIndex();
using TIMER_TickHandler = void (*)();
inline void TIMER_AddTickHandler(TIMER_TickHandler) {}
inline void TIMER_DelTickHandler(TIMER_TickHandler) {}

// DMA: one channel per number, always unmasked, wrapping in the testbench's
// buffer for it.
enum class DmaEvent { ReachedTerminalCount, IsMasked, IsUnmasked };
struct DmaChannel;
using DMA_Callback = void (*)(const DmaChannel *, DmaEvent);
struct DmaChannel {
    uint8_t number = 0;
    bool is_16bit = false;
    bool is_autoiniting = true;
    uint16_t curr_count = 0xffff, base_count = 0xffff;
    DMA_Callback callback = nullptr;
    void RegisterCallback(DMA_Callback cb) {
        callback = cb;
        if (cb) cb(this, DmaEvent::IsUnmasked);
    }
    void ClearRequest() {}
    template <typename F> void ReserveFor(const char *, F) {}
    size_t Read(size_t units, uint8_t *buffer);
    size_t Write(size_t units, const uint8_t *buffer);
};
DmaChannel *DMA_GetChannel(uint8_t number);
inline void DMA_ResetChannel(uint8_t) {}

// Mixer.
struct AudioFrame {
    float left = 0, right = 0;
    AudioFrame() = default;
    AudioFrame(float l, float r) : left(l), right(r) {}
    AudioFrame(float m) : left(m), right(m) {}
};
// 8-bit samples as {sample, 00h} (SPEC). DOSBox's mixer scales positive
// values to reach 32767 instead; that is its output stage, not the card's.
inline int16_t lut_u8to16[256];
static constexpr int16_t *lut_s8to16 = lut_u8to16 + 128;
template <typename T> constexpr T Mixer_GetSilentDOSSample() { return T(0x8000); }
enum class FilterState { Off, On };
enum class ResampleMethod { LerpUpsampleOrResample, ZeroOrderHoldAndResample, Resample };
namespace ChannelName {
constexpr const char *SoundBlasterDac = "SB";
constexpr const char *Opl = "OPL";
constexpr const char *CdAudio = "CDAUDIO";
} // namespace ChannelName
enum class ChannelFeature { ReverbSend, ChorusSend, DigitalAudio, Sleep, Stereo };
void tb_ref_rate(int rate_hz);
struct MixerChannel {
    bool is_enabled = true;
    int rate = 0;
    FilterState lpf = FilterState::Off;
    void ConfigureHighPassFilter(int, int) {}
    void SetHighPassFilter(FilterState) {}
    void ConfigureLowPassFilter(int, int) {}
    void SetLowPassFilter(FilterState s) { lpf = s; }
    FilterState GetLowPassFilterState() const { return lpf; }
    void SetZeroOrderHoldUpsamplerTargetRate(int) {}
    void SetResampleMethod(ResampleMethod) {}
    bool TryParseAndSetCustomFilter(const std::string &) { return false; }
    int GetSampleRate() const { return rate; }
    void SetSampleRate(int r) {
        rate = r;
        tb_ref_rate(r);
    }
    bool WakeUp() { return false; }
    double GetMillisPerFrame() const { return 1000.0 / rate; }
    float GetFramesPerTick() const { return float(rate) / 1000.0f; }
    float GetFramesPerBlock() const { return 512; }
    void SetAppVolume(const AudioFrame &) {}
    void Enable(bool e) { is_enabled = e; }
};
using MixerChannelPtr = std::shared_ptr<MixerChannel>;
MixerChannelPtr MIXER_AddChannel(std::function<void(int)>, int rate, const char *name,
                                 const std::set<ChannelFeature> &);
inline MixerChannelPtr MIXER_FindChannel(const char *) { return nullptr; }
inline void MIXER_DeregisterChannel(MixerChannelPtr) {}
inline void MIXER_LockMixerThread() {}
inline void MIXER_UnlockMixerThread() {}
inline bool MIXER_FastForwardModeEnabled() { return false; }
template <typename T, typename F, bool A, bool B, bool C> void MIXER_PullFromQueueCallback(int, T *) {}

// The output queue hands every frame to the testbench.
void tb_ref_frame(const AudioFrame &frame);
template <typename T> struct RWQueue {
    bool running = true;
    explicit RWQueue(size_t) {}
    void Start() { running = true; }
    void Stop() { running = false; }
    bool IsRunning() const { return running; }
    size_t Size() const { return 0; }
    void Resize(size_t) {}
    void NonblockingBulkEnqueue(std::vector<T> &v) {
        for (const auto &f : v) tb_ref_frame(f);
    }
    void NonblockingEnqueue(T &&f) { tb_ref_frame(f); }
};

// Testbench hooks added to the reference by sb_reference_patch.py.
bool tb_dsp_command_hook();
void tb_requested_rate(int rate_hz);
