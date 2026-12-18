// Directed testbench for dual_pic + pic8259 including PIIX3 ELCR (4D0h/4D1h).
#include "Vdual_pic.h"
#include <cstdint>
#include <cstdio>

static Vdual_pic dut;
static int errors = 0;

#define CHECK(cond, ...) do { \
    if (!(cond)) { \
        std::printf("FAIL: " __VA_ARGS__); \
        std::printf("\n"); \
        errors++; \
    } \
} while (0)

static void tick() {
    dut.clk = 0;
    dut.eval();
    dut.clk = 1;
    dut.eval();
}

static void io_write(bool slave_port, bool elcr_port, uint8_t sel, uint16_t wdata) {
    dut.cyc = 1;
    dut.stb = 1;
    dut.we = 1;
    dut.slave_port = slave_port;
    dut.elcr_port = elcr_port;
    dut.sel = sel;
    dut.wdata = wdata;
    tick();
    dut.cyc = 0;
    dut.stb = 0;
    dut.we = 0;
    dut.elcr_port = 0;
    tick();
}

static uint32_t io_read(bool slave_port, bool elcr_port, uint8_t sel) {
    dut.cyc = 1;
    dut.stb = 1;
    dut.we = 0;
    dut.slave_port = slave_port;
    dut.elcr_port = elcr_port;
    dut.sel = sel;
    tick();
    uint32_t val = dut.rdata;
    dut.cyc = 0;
    dut.stb = 0;
    dut.elcr_port = 0;
    tick();
    return val;
}

static uint8_t inta() {
    dut.inta_start = 1;
    tick();
    dut.inta_start = 0;
    tick();
    uint8_t vec = dut.irq_vector;
    dut.inta_second = 1;
    tick();
    dut.inta_second = 0;
    tick();
    return vec;
}

static void init_at_pics(uint8_t master_base, uint8_t slave_base) {
    // Master ICW1..ICW4
    io_write(false, false, 1, 0x0011);
    io_write(false, false, 2, uint16_t(master_base) << 8);
    io_write(false, false, 2, 0x0400);
    io_write(false, false, 2, 0x0100);
    io_write(false, false, 2, 0x0000); // unmask all
    // Slave ICW1..ICW4
    io_write(true, false, 1, 0x0011);
    io_write(true, false, 2, uint16_t(slave_base) << 8);
    io_write(true, false, 2, 0x0200);
    io_write(true, false, 2, 0x0100);
    io_write(true, false, 2, 0x0000); // unmask all
}

int main() {
    dut.reset = 1;
    dut.irq_inputs = 0;
    dut.inta_start = 0;
    dut.inta_second = 0;
    for (int i = 0; i < 4; i++) tick();
    dut.reset = 0;
    tick();

    // 1. ELCR resets to 0 and enforces PIIX3 writable masks (0xF8 master, 0xDE slave).
    CHECK((io_read(false, true, 3) & 0xffff) == 0x0000, "ELCR reset value != 0");
    io_write(false, true, 1, 0x00ff);
    io_write(false, true, 2, 0xff00);
    uint32_t elcr = io_read(false, true, 3) & 0xffff;
    CHECK(elcr == 0xdef8, "ELCR masks wrong: got 0x%04x expected 0xdef8", elcr);

    // Program PCI IRQs 10 & 11 level-triggered (ELCR2 = 0x0c), ELCR1 = 0x00.
    io_write(false, true, 3, 0x0c00);
    CHECK((io_read(false, true, 3) & 0xffff) == 0x0c00, "ELCR 16-bit write failed");

    // 2. ICW1-ICW4 reinit must preserve PIIX3 ELCR registers.
    init_at_pics(0x50, 0x58);
    CHECK((io_read(false, true, 3) & 0xffff) == 0x0c00, "ELCR lost across ICW init");

    // 3. Edge-triggered IRQ 14 held high fires once and does NOT re-fire after EOI.
    dut.irq_inputs = 1u << 14;
    for (int i = 0; i < 4; i++) tick();
    CHECK(dut.irq == 1, "IRQ14 edge did not assert");
    CHECK(inta() == 0x5e, "IRQ14 vector mismatch");
    io_write(true, false, 1, 0x20);  // slave EOI
    io_write(false, false, 1, 0x20); // master EOI
    for (int i = 0; i < 4; i++) tick();
    CHECK(dut.irq == 0, "Edge-triggered IRQ14 unexpectedly re-fired while held high");
    dut.irq_inputs = 0;
    for (int i = 0; i < 4; i++) tick();

    // 4. Level-triggered IRQ 11 held high MUST re-fire after EOI (slave-then-master EOI).
    dut.irq_inputs = 1u << 11;
    for (int i = 0; i < 4; i++) tick();
    CHECK(dut.irq == 1, "IRQ11 level did not assert");
    CHECK(inta() == 0x5b, "IRQ11 vector mismatch (1st)");
    io_write(true, false, 1, 0x20);  // slave EOI
    io_write(false, false, 1, 0x20); // master EOI
    for (int i = 0; i < 4; i++) tick();
    CHECK(dut.irq == 1, "Level-triggered IRQ11 did not re-fire (slave->master EOI)");
    CHECK(inta() == 0x5b, "IRQ11 vector mismatch (2nd)");

    // Also verify master-then-slave EOI order while still held high.
    io_write(false, false, 1, 0x20); // master EOI
    io_write(true, false, 1, 0x20);  // slave EOI
    for (int i = 0; i < 4; i++) tick();
    CHECK(dut.irq == 1, "Level-triggered IRQ11 did not re-fire (master->slave EOI)");
    CHECK(inta() == 0x5b, "IRQ11 vector mismatch (3rd)");

    // Deassert IRQ11 before EOI -> must stay idle.
    dut.irq_inputs = 0;
    tick();
    io_write(true, false, 1, 0x20);
    io_write(false, false, 1, 0x20);
    for (int i = 0; i < 4; i++) tick();
    CHECK(dut.irq == 0, "IRQ11 remained asserted after deassert + EOI");

    // 5. Level-triggered master IRQ 5 held high re-fires after master EOI.
    io_write(false, true, 1, 0x0020);
    dut.irq_inputs = 1u << 5;
    for (int i = 0; i < 4; i++) tick();
    CHECK(dut.irq == 1, "IRQ5 level did not assert");
    CHECK(inta() == 0x55, "IRQ5 vector mismatch (1st)");
    io_write(false, false, 1, 0x20);
    for (int i = 0; i < 4; i++) tick();
    CHECK(dut.irq == 1, "Level-triggered IRQ5 did not re-fire after EOI");
    CHECK(inta() == 0x55, "IRQ5 vector mismatch (2nd)");
    dut.irq_inputs = 0;
    tick();
    io_write(false, false, 1, 0x20);
    for (int i = 0; i < 4; i++) tick();
    CHECK(dut.irq == 0, "IRQ5 remained asserted after deassert + EOI");

    if (errors) {
        std::printf("FAILED: %d errors\n", errors);
        return 1;
    }
    std::printf("PASSED: dual_pic + ELCR checks (0 errors)\n");
    return 0;
}
