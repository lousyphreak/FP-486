// SPDX-License-Identifier: GPL-2.0-or-later
// The few DOSBox Staging declarations that src/hardware/audio/mpu401.cpp
// needs, so mpu_tb.cpp can compile it as the reference. Port handlers are
// called directly, events go to the testbench's scheduler and MIDI bytes to
// its capture. The Makefile points the reference's own includes at empty
// files.
#pragma once
#include <algorithm>
#include <cassert>
#include <cstdint>
#include <memory>
#include <optional>
#include <string>

using io_port_t = uint16_t;
using io_val_t = uint32_t;
using Bitu = uintptr_t;
enum class io_width_t { byte, word, dword };

template <typename T, typename U> constexpr T check_cast(U value) { return static_cast<T>(value); }
using std::clamp;

struct LogDiscard {
    template <typename... Args> void operator()(Args &&...) const {}
};
#define LOG(...) LogDiscard{}
#define LOG_MSG(...) ((void)0)

using PIC_EventHandler = void (*)(uint32_t);
void PIC_ActivateIRQ(uint8_t irq);
void PIC_DeActivateIRQ(uint8_t irq);
void PIC_SetIRQMask(uint8_t irq, bool masked);
void PIC_AddEvent(PIC_EventHandler handler, double delay_ms, uint32_t value = 0);
void PIC_RemoveEvents(PIC_EventHandler handler);

void MIDI_RawOutByte(uint8_t data);
void MIDI_Reset();
namespace MidiStatus {
constexpr uint8_t ControlChange = 0xb0;
constexpr uint8_t EndOfExclusive = 0xf7;
constexpr uint8_t Start = 0xfa;
constexpr uint8_t Continue = 0xfb;
constexpr uint8_t Stop = 0xfc;
} // namespace MidiStatus
namespace MidiChannelMode {
constexpr uint8_t AllNotesOff = 123;
}
constexpr uint8_t FirstMidiChannel = 0;
constexpr uint8_t LastMidiChannel = 15;

// Configuration and port registration, unused by the testbench.
struct Section {
    virtual ~Section() = default;
};
struct SectionProp : Section {
    std::string GetString(const std::string &) const { return "intelligent"; }
};
inline std::optional<bool> parse_bool_setting(const std::string &) { return {}; }
inline SectionProp *get_section(const char *) {
    static SectionProp section;
    return &section;
}
struct IO_ReadHandleObject {
    template <typename F> void Install(io_port_t, F, io_width_t) {}
    void Uninstall() {}
};
struct IO_WriteHandleObject {
    template <typename F> void Install(io_port_t, F, io_width_t) {}
    void Uninstall() {}
};
