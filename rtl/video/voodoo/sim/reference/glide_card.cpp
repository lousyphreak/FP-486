// The card that Glide finds: 86Box's Voodoo behind Glide's register macros and
// PCI functions, and a recorder that writes all it does into a trace. The
// card's address range cannot be touched, so an access that goes around the
// macros stops the program.
#include "box86.h"
#include "glide_card.h"
#include "trace.h"
#include <cstring>
#include <sys/mman.h>
extern "C" {
#include <3dfx.h>
#include <fxpci.h>
}

static Trace trace;
static uint8_t *range;
static uint32_t checks, command, latency, position = 0xfd000000;
static int units;

void card_open(int frame, int texture_units) {
    units = texture_units;
    box_open(frame, 4, units);
    // at a multiple of its size as on the bus: Glide looks at bits of addresses
    range = (uint8_t *) mmap(nullptr, 32 << 20, PROT_NONE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    range += -(uintptr_t) range & 0xffffff;
}
void card_check(int which) { trace.push_back({CHECK, uint32_t(which), checks++}); }
void card_retrace() { trace.push_back({RETRACE, 0, 0}); box_retrace(); }
void card_store(const char *name) { store(name, trace); }

extern "C" {
void voodoo_set(volatile void *to, const void *value, int size) {
    uint32_t address = (uint8_t *) to - range;
    if (address >= 16 << 20) memcpy((void *) to, value, size);     // Glide's and the program's own memory
    else if (size == 4) {
        uint32_t data;
        memcpy(&data, value, 4);
        trace.push_back({WRITE32, address, data});
        box_write32(address, data);
    } else {
        uint16_t data;
        memcpy(&data, value, 2);
        trace.push_back({WRITE16, address, data});
        box_write16(address, data);
    }
}
void voodoo_get(const volatile void *from, void *value, int size) {
    uint32_t address = (const uint8_t *) from - range;
    if (address >= 16 << 20) memcpy(value, (const void *) from, size);
    else {
        uint32_t data = size == 4 ? box_read32(address) : box_read16(address);
        // Glide passes time by reading the status register 800000 times during
        // its start. Of such a run only the last read is kept.
        if (trace.size() && address == 0 && trace.back().op == READ32 && trace.back().address == 0) trace.pop_back();
        trace.push_back({size == 4 ? READ32 : READ16, address, data});
        memcpy(value, &data, size);
    }
}
FxU32 sst1InitRead32(FxU32 *from) { FxU32 v; voodoo_get(from, &v, 4); return v; }
void sst1InitWrite32(FxU32 *to, FxU32 v) { voodoo_set(to, &v, 4); }

// One card on the bus, as the BIOS leaves it
#define R(name, address, size) extern const PciRegister name; const PciRegister name = {address, size, READ_WRITE};
R(PCI_VENDOR_ID, 0, 2) R(PCI_DEVICE_ID, 2, 2) R(PCI_COMMAND, 4, 2) R(PCI_REVISION_ID, 8, 1) R(PCI_LATENCY_TIMER, 13, 1)
R(PCI_BASE_ADDRESS_0, 16, 4) R(SST1_PCI_INIT_ENABLE, 64, 4) R(SST1_PCI_BUS_SNOOP_0, 68, 4) R(SST1_PCI_BUS_SNOOP_1, 72, 4)
R(SST1_PCI_CFG_STATUS, 76, 4) R(SST1_PCI_VCLK_ENABLE, 0xc0, 4) R(SST1_PCI_VCLK_DISABLE, 0xe0, 4)
FxBool pciOpen(void) { return FXTRUE; }
FxBool pciClose(void) { return FXTRUE; }
FxU32 pciGetErrorCode(void) { return PCI_ERR_NOERR; }
const char *pciGetErrorString(void) { return ""; }
FxBool pciDeviceExists(FxU32 device) { return device == 5; }
FxBool pciFindCardMulti(FxU32 vendor, FxU32 device, FxU32 *number, FxU32 card) {
    *number = 5;
    return card == 0 && vendor == 0x121a && device == 1;
}
FxU32 *pciMapCardMulti(FxU32 vendor, FxU32 device, FxI32 length, FxU32 *number, FxU32 card, FxU32) {
    return pciFindCardMulti(vendor, device, number, card) ? (FxU32 *) range : nullptr;
}
FxBool pciGetConfigData(PciRegister reg, FxU32 device, FxU32 *data) {
    if (device != 5) return FXFALSE;
    switch (reg.regAddress) {
        case 0: *data = 0x121a; break;
        case 2: *data = 1; break;
        case 4: *data = command; break;
        case 13: *data = latency; break;
        case 16: *data = position; break;
        default: *data = box_config_read(reg.regAddress) >> (8 * (reg.regAddress & 3)) & (reg.sizeInBytes == 4 ? ~0u : (1u << 8 * reg.sizeInBytes) - 1);
    }
    return FXTRUE;
}
FxBool pciSetConfigData(PciRegister reg, FxU32 device, FxU32 *data) {
    if (device != 5) return FXFALSE;
    switch (reg.regAddress) {
        case 4: command = *data; break;
        case 13: latency = *data; break;
        case 16: position = *data; break;
        case 64: trace.push_back({CONFIG, 0x40, *data}); box_config(*data); break;
        case 68: case 72: case 0xc0: case 0xe0: break;             // no part of a trace: snooping and a switch for the clock
        default: fprintf(stderr, "configuration register %02x written with %08x\n", reg.regAddress, *data);
    }
    return FXTRUE;
}
FxBool pciFindMTRRMatch(FxU32, FxU32, PciMemType, FxU32 *) { return FXTRUE; }
FxBool pciFindFreeMTRR(FxU32 *) { return FXFALSE; }
FxBool pciSetMTRR(FxU32, FxU32, FxU32, PciMemType) { return FXFALSE; }

int _cpu_detect_asm(void) { return 5; }
void single_precision_asm(void) {}
void double_precision_asm(void) {}
}
