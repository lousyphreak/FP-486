// sd_host and sd_link against a model of an SDHC card on the CMD and DAT0
// lines (sd_host_tb.sv). The card checks every command's framing and CRC and
// that it arrives in a state that allows it, answers with the response the
// command takes, and moves data blocks with their CRC16. Response, data and
// busy delays are random within the SD specification's limits, from the
// shortest the card may use to long programming times. After the card is
// initialised, random reads and writes of 1 to 32 sectors (CMD17/18 and
// CMD24/25, ended by CMD12 and checked by CMD13) must move exactly the data
// they should. Some transfers get a data CRC error on one block: a read then
// fails with error 5, a write with error 6, and only the blocks before it may
// have reached the card.
//
// Usage: Vsd_host_tb SEED OPERATIONS
#include "Vsd_host_tb.h"
#include "verilated.h"

#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <random>
#include <vector>

static Vsd_host_tb *t;
static std::mt19937_64 rng;
static unsigned long long now;
static int errors;

static unsigned rnd(unsigned n) { return n ? rng() % n : 0; }
static bool chance(unsigned percent) { return rnd(100) < percent; }

#define FAIL(...)                                                                                                     \
    do {                                                                                                              \
        errors++;                                                                                                     \
        std::printf("FAIL at clock %llu: ", now);                                                                     \
        std::printf(__VA_ARGS__);                                                                                     \
        std::printf("\n");                                                                                            \
        if (errors > 10) std::exit(1);                                                                                \
    } while (0)

static uint8_t crc7(uint8_t crc, int bit) {
    int top = (crc >> 6) & 1;
    crc = (crc << 1) & 0x7f;
    return (top ^ bit) ? crc ^ 0x09 : crc;
}
static uint16_t crc16(uint16_t crc, int bit) {
    int top = crc >> 15;
    crc <<= 1;
    return (top ^ bit) ? crc ^ 0x1021 : crc;
}

// ---- Card ----------------------------------------------------------------
constexpr uint32_t C_SIZE = 63;                       // (C_SIZE + 1) x 512 KiB
constexpr uint32_t CARD_SECTORS = (C_SIZE + 1) * 1024;
static std::vector<uint8_t> image(size_t(CARD_SECTORS) * 512);

enum State { IDLE = 0, READY = 1, IDENT = 2, STBY = 3, TRAN = 4, DATA = 5, RCV = 6, PRG = 7 };
static const char *state_name[] = {"idle", "ready", "ident", "stby", "tran", "data", "rcv", "prg"};

struct Card {
    State state = IDLE;
    bool app = false;
    int op_cond_calls = 0;
    uint16_t rca = 0x5a3c;
    bool high_speed = false;

    // Command receiver.
    bool cmd_rx = false;
    int cmd_bits = 0;
    uint64_t cmd_shift = 0;

    // Line outputs, one entry per falling edge: 0, 1, or -1 for released.
    std::deque<int> cmd_out, dat_out;
    int cmd_level = -1, dat_level = -1;

    // Reads: the next block's sector, the blocks left (0: until CMD12).
    bool reading = false, read_multi = false;
    uint32_t read_lba = 0;
    int read_left = 0;
    int read_crc_fault = -1;   // block of this transfer whose CRC is wrong
    int read_index = 0;

    // Writes: blocks arrive while in RCV.
    bool write_multi = false;
    uint32_t write_lba = 0;
    int write_index = 0;
    int write_crc_fault = -1;  // block answered with a CRC error token
    bool block_rx = false;
    int block_bits = 0;
    std::vector<int> block;
    bool write_failed = false;

    long n_commands = 0, n_blocks_read = 0, n_blocks_written = 0, n_busy = 0;
} card;

static void queue_bits(std::deque<int> &q, uint64_t value, int bits) {
    for (int i = bits - 1; i >= 0; i--) q.push_back((value >> i) & 1);
}

static void queue_release(std::deque<int> &q, int n) {
    for (int i = 0; i < n; i++) q.push_back(-1);
}

// Response delay NCR: 2 to 64 clocks.
static int ncr() { return chance(30) ? 2 : 2 + rnd(63); }

// Busy time after a block or an R1b command.
static int busy_time() {
    if (chance(60)) return rnd(20);
    if (chance(85)) return 20 + rnd(500);
    return 500 + rnd(5000);
}

static void respond_short(int index, uint32_t value) {
    queue_release(card.cmd_out, ncr());
    uint64_t frame = (uint64_t)(index & 0x3f) << 32 | value;  // start and direction bits 0
    uint8_t crc = 0;
    for (int i = 39; i >= 0; i--) crc = crc7(crc, (frame >> i) & 1);
    queue_bits(card.cmd_out, frame, 40);
    queue_bits(card.cmd_out, crc, 7);
    card.cmd_out.push_back(1);
}

// R3: no CRC, all ones.
static void respond_r3(uint32_t ocr) {
    queue_release(card.cmd_out, ncr());
    queue_bits(card.cmd_out, 0x3full << 32 | ocr, 40);
    queue_bits(card.cmd_out, 0xff, 8);
}

// R2: a 128-bit register whose bits 7..1 are its CRC7, bit 0 the end bit.
static void respond_r2(const uint8_t reg[16]) {
    queue_release(card.cmd_out, ncr());
    queue_bits(card.cmd_out, 0x3f, 8);
    uint8_t crc = 0;
    for (int i = 0; i < 15; i++)
        for (int b = 7; b >= 0; b--) crc = crc7(crc, (reg[i] >> b) & 1);
    for (int i = 0; i < 15; i++) queue_bits(card.cmd_out, reg[i], 8);
    queue_bits(card.cmd_out, crc, 7);
    card.cmd_out.push_back(1);
}

static uint32_t card_status(bool app_cmd) {
    return (uint32_t)card.state << 9 | (card.state == TRAN ? 1u << 8 : 0) | (app_cmd ? 1u << 5 : 0);
}

// A data block of bytes on DAT0 after a delay, with its CRC16 (inverted on
// request).
static void queue_block(const uint8_t *data, int bytes, int delay, bool bad_crc) {
    queue_release(card.dat_out, delay);
    card.dat_out.push_back(0);
    uint16_t crc = 0;
    for (int i = 0; i < bytes; i++)
        for (int b = 7; b >= 0; b--) {
            int bit = (data[i] >> b) & 1;
            crc = crc16(crc, bit);
            card.dat_out.push_back(bit);
        }
    queue_bits(card.dat_out, bad_crc ? crc ^ 1 : crc, 16);
    card.dat_out.push_back(1);
}

static void queue_read_block() {
    // NAC before the first block, a short gap between blocks.
    int delay = card.read_index == 0 ? 2 + rnd(chance(80) ? 50 : 2000) : 2 + rnd(chance(80) ? 4 : 40);
    queue_block(&image[size_t(card.read_lba) * 512], 512, delay, card.read_index == card.read_crc_fault);
    card.n_blocks_read++;
    card.read_lba++;
    card.read_index++;
    if (card.read_left > 0) card.read_left--;
}

static void busy(int clocks) {
    card.dat_out.clear();
    card.dat_out.push_back(0);
    for (int i = 0; i < clocks; i++) card.dat_out.push_back(0);
    card.dat_out.push_back(1);
    card.dat_out.push_back(-1);
    card.n_busy++;
}

static void command(int index, uint32_t arg) {
    card.n_commands++;
    bool app = card.app;
    card.app = false;
    auto expect_state = [&](std::initializer_list<State> ok) {
        for (State s : ok)
            if (card.state == s) return true;
        FAIL("CMD%d%s in state %s", index, app ? " (app)" : "", state_name[card.state]);
        return false;
    };
    if (app && index == 41) {
        if (!expect_state({IDLE, READY})) return;
        card.op_cond_calls++;
        bool ready = card.op_cond_calls >= 3;
        respond_r3((ready ? 0x80000000u : 0) | 0x40000000u | 0xff8000u);
        if (ready) card.state = READY;
        return;
    }
    switch (index) {
    case 0:
        card = Card{.n_commands = card.n_commands};
        return;
    case 8:
        if (!expect_state({IDLE})) return;
        respond_short(8, arg & 0xfff);
        return;
    case 55: {
        uint32_t s = card_status(true);
        respond_short(55, s);
        card.app = true;
        return;
    }
    case 2: {
        if (!expect_state({READY})) return;
        uint8_t cid[16] = {0x03, 'S', 'D', 'F', 'P', '4', '8', '6', 0x10, 1, 2, 3, 4, 0x01, 0x4c, 0};
        respond_r2(cid);
        card.state = IDENT;
        return;
    }
    case 3:
        if (!expect_state({IDENT, STBY})) return;
        respond_short(3, (uint32_t)card.rca << 16 | (uint32_t)card.state << 9);
        card.state = STBY;
        return;
    case 9: {
        if (!expect_state({STBY})) return;
        if (arg >> 16 != card.rca) FAIL("CMD9 for RCA %04x", arg >> 16);
        uint8_t csd[16] = {0x40, 0x0e, 0x00, 0x32, 0x5b, 0x59, 0x00, 0x00,
                           0x00, 0x00, 0x7f, 0x80, 0x0a, 0x40, 0x00, 0x00};
        // C_SIZE: CSD bits 69..48, bytes 7..9 counted from bit 127.
        csd[7] = (C_SIZE >> 16) & 0x3f;
        csd[8] = C_SIZE >> 8;
        csd[9] = C_SIZE;
        respond_r2(csd);
        return;
    }
    case 7:
        if (!expect_state({STBY})) return;
        if (arg >> 16 != card.rca) FAIL("CMD7 for RCA %04x", arg >> 16);
        respond_short(7, card_status(false));
        card.state = TRAN;
        busy(busy_time() / 8);
        return;
    case 6: {
        if (!expect_state({TRAN})) return;
        respond_short(6, card_status(false));
        uint8_t status[64] = {};
        status[0] = 0x00, status[1] = 0x64;   // 100 mA
        status[13] = 0x03;                    // group 1 supports functions 0 and 1 (bits 401, 400)
        status[16] = 0x01;                    // group 1 selects function 1 (bits 379..376)
        if (arg >> 31 && (arg & 0xf) == 1) card.high_speed = true;
        queue_block(status, 64, 2 + rnd(50), false);
        return;
    }
    case 13:
        if (!expect_state({TRAN})) return;
        if (arg >> 16 != card.rca) FAIL("CMD13 for RCA %04x", arg >> 16);
        respond_short(13, card_status(false));
        return;
    case 17:
    case 18:
        if (!expect_state({TRAN})) return;
        if (arg >= CARD_SECTORS) {
            FAIL("CMD%d at sector %u, past the card", index, arg);
            return;
        }
        respond_short(index, card_status(false));
        card.state = DATA;
        card.reading = true;
        card.read_multi = index == 18;
        card.read_lba = arg;
        card.read_left = index == 18 ? 0 : 1;
        card.read_index = 0;
        card.dat_out.clear();
        queue_read_block();
        return;
    case 24:
    case 25:
        if (!expect_state({TRAN})) return;
        if (arg >= CARD_SECTORS) {
            FAIL("CMD%d at sector %u, past the card", index, arg);
            return;
        }
        respond_short(index, card_status(false));
        card.state = RCV;
        card.write_multi = index == 25;
        card.write_lba = arg;
        card.write_index = 0;
        card.write_failed = false;
        card.block_rx = false;
        return;
    case 12:
        if (!expect_state({DATA, RCV})) return;
        respond_short(12, card_status(false));
        if (card.state == DATA) {
            card.reading = false;
            card.dat_out.clear();
            card.state = TRAN;
            busy(rnd(4));
        } else {
            if (!card.write_multi) FAIL("CMD12 after CMD24");
            if (card.block_rx) FAIL("CMD12 in the middle of a block");
            card.block_rx = false;
            card.state = TRAN;
            busy(busy_time() + ncr() + 48);
        }
        return;
    default:
        FAIL("unexpected CMD%d%s", index, app ? " (app)" : "");
    }
}

// A whole command has arrived: check its framing and CRC.
static void command_frame(uint64_t frame) {
    if (frame >> 46 != 1) FAIL("command frame starts %llx", (unsigned long long)(frame >> 46));
    if (!(frame & 1)) FAIL("command without end bit");
    uint8_t crc = 0;
    for (int i = 47; i >= 8; i--) crc = crc7(crc, (frame >> i) & 1);
    if (crc != ((frame >> 1) & 0x7f)) {
        FAIL("command CRC %02x, expected %02x", (unsigned)((frame >> 1) & 0x7f), crc);
        return;
    }
    command((frame >> 40) & 0x3f, (uint32_t)(frame >> 8));
}

// A whole write block has arrived.
static void write_block() {
    uint16_t crc = 0;
    uint8_t data[512];
    for (int i = 0; i < 4096; i++) crc = crc16(crc, card.block[i]);
    for (int i = 0; i < 512; i++) {
        data[i] = 0;
        for (int b = 0; b < 8; b++) data[i] = data[i] << 1 | card.block[i * 8 + b];
    }
    uint16_t sent = 0;
    for (int i = 0; i < 16; i++) sent = sent << 1 | card.block[4096 + i];
    if (sent != crc) FAIL("write block CRC %04x, expected %04x", sent, crc);
    if (!card.block[4112]) FAIL("write block without end bit");
    bool fault = card.write_index == card.write_crc_fault;
    // Two clocks, then the CRC status token and busy.
    queue_release(card.dat_out, 2);
    card.dat_out.push_back(0);
    queue_bits(card.dat_out, fault ? 0b101 : 0b010, 3);
    card.dat_out.push_back(1);
    for (int i = busy_time(); i > 0; i--) card.dat_out.push_back(0);
    card.dat_out.push_back(1);
    card.dat_out.push_back(-1);
    if (fault) {
        card.write_failed = true;
    } else if (card.write_failed) {
        FAIL("write block after a CRC error token");
    } else {
        if (card.write_lba >= CARD_SECTORS) FAIL("write past the card");
        else std::memcpy(&image[size_t(card.write_lba) * 512], data, 512);
        card.n_blocks_written++;
    }
    card.write_lba++;
    card.write_index++;
    if (!card.write_multi) card.state = TRAN;
}

static void card_rising() {
    int cmd = t->cmd_line, dat = t->dat_line;
    if (card.cmd_level < 0) {
        if (!card.cmd_rx && !cmd) {
            card.cmd_rx = true;
            card.cmd_bits = 1;
            card.cmd_shift = 0;
        } else if (card.cmd_rx) {
            card.cmd_shift = card.cmd_shift << 1 | cmd;
            if (++card.cmd_bits == 48) {
                card.cmd_rx = false;
                command_frame(card.cmd_shift);
            }
        }
    }
    if (card.state == RCV && card.dat_level < 0 && card.dat_out.empty()) {
        if (!card.block_rx && !dat) {
            card.block_rx = true;
            card.block_bits = 0;
            card.block.assign(4113, 0);
        } else if (card.block_rx) {
            card.block[card.block_bits++] = dat;
            if (card.block_bits == 4113) {
                card.block_rx = false;
                write_block();
            }
        }
    }
}

static void card_falling() {
    if (!card.cmd_out.empty()) {
        card.cmd_level = card.cmd_out.front();
        card.cmd_out.pop_front();
    } else
        card.cmd_level = -1;
    if (card.dat_out.empty() && card.reading && card.state == DATA) {
        if (card.read_multi ? card.read_lba < CARD_SECTORS : card.read_left > 0) queue_read_block();
        else if (!card.read_multi) {
            card.reading = false;
            card.state = TRAN;
        }
    }
    if (!card.dat_out.empty()) {
        card.dat_level = card.dat_out.front();
        card.dat_out.pop_front();
    } else
        card.dat_level = -1;
    t->card_cmd_oe = card.cmd_level >= 0;
    t->card_cmd_out = card.cmd_level > 0;
    t->card_dat_oe = card.dat_level >= 0;
    t->card_dat_out = card.dat_level > 0;
}

// ---- Clock and host buffer ------------------------------------------------
static uint32_t buffer[4096];

static void tick() {
    uint32_t addr = t->buffer_addr;
    bool we = t->buffer_we;
    uint32_t wdata = t->buffer_wdata;
    int sd_clk = t->sd_clk;
    t->clk = 1;
    t->eval();
    // The buffer reads one cycle after the address, as ide_disk's does.
    t->buffer_rdata = buffer[addr];
    if (we) buffer[addr] = wdata;
    if (!sd_clk && t->sd_clk) card_rising();
    if (sd_clk && !t->sd_clk) card_falling();
    t->clk = 0;
    t->eval();
    if (t->host_cmd_oe && t->card_cmd_oe) FAIL("host and card both drive CMD");
    if (t->host_dat_oe && t->card_dat_oe) FAIL("host and card both drive DAT0");
    now++;
}

// ---- Transfers --------------------------------------------------------------
static long n_reads, n_writes, n_sectors, n_faults;

static uint8_t transfer(bool write, uint32_t lba, unsigned count) {
    while (!t->ready) tick();
    t->start = 1;
    t->write = write;
    t->sector = lba;
    t->count = count;
    tick();
    t->start = 0;
    for (long n = 0; !t->done; n++) {
        tick();
        if (n > 50000000) {
            FAIL("%s of %u sectors at %u does not end", write ? "write" : "read", count, lba);
            std::exit(1);
        }
    }
    return t->error;
}

static void random_transfer() {
    bool write = chance(50);
    unsigned count = chance(30) ? 1 : chance(50) ? 1 + rnd(32) : 32;
    uint32_t lba = chance(50) ? rnd(256) : rnd(CARD_SECTORS - count + 1);
    if (chance(5)) lba = CARD_SECTORS - count;
    int fault = chance(10) ? (int)rnd(count) : -1;
    if (fault >= 0) n_faults++;
    (write ? n_writes : n_reads)++;
    n_sectors += count;
    if (write) {
        std::vector<uint8_t> before(image.begin() + size_t(lba) * 512, image.begin() + size_t(lba + count) * 512);
        for (unsigned w = 0; w < count * 128; w++) buffer[w] = (uint32_t)rng();
        card.write_crc_fault = fault;
        uint8_t error = transfer(true, lba, count);
        card.write_crc_fault = -1;
        if (error != (fault >= 0 ? 6 : 0))
            FAIL("write of %u sectors at %u (fault at %d): error %u", count, lba, fault, error);
        for (unsigned s = 0; s < count; s++) {
            const uint8_t *want = fault >= 0 && (int)s >= fault ? &before[s * 512] : (const uint8_t *)&buffer[s * 128];
            if (std::memcmp(&image[size_t(lba + s) * 512], want, 512))
                FAIL("write of %u sectors at %u (fault at %d): sector %u %s", count, lba, fault, s,
                     fault >= 0 && (int)s >= fault ? "was written" : "differs");
        }
    } else {
        std::memset(buffer, 0xee, sizeof buffer);
        card.read_crc_fault = fault;
        uint8_t error = transfer(false, lba, count);
        card.read_crc_fault = -1;
        if (error != (fault >= 0 ? 5 : 0))
            FAIL("read of %u sectors at %u (fault at %d): error %u", count, lba, fault, error);
        unsigned good = fault >= 0 ? fault : count;
        for (unsigned s = 0; s < good; s++)
            if (std::memcmp(&image[size_t(lba + s) * 512], &buffer[s * 128], 512))
                FAIL("read of %u sectors at %u: sector %u differs", count, lba, s);
    }
}

int main(int argc, char **argv) {
    unsigned long long seed = argc > 1 ? std::strtoull(argv[1], nullptr, 0) : 1;
    long operations = argc > 2 ? std::strtol(argv[2], nullptr, 0) : 200;
    rng.seed(seed);
    for (auto &b : image) b = rng();
    t = new Vsd_host_tb;
    t->reset = 1;
    for (int i = 0; i < 4; i++) tick();
    t->reset = 0;
    for (long n = 0; !t->ready; n++) {
        tick();
        if (n > 20000000) {
            FAIL("the card is never ready (state %s)", state_name[card.state]);
            return 1;
        }
    }
    if (t->last_sector != CARD_SECTORS - 1) FAIL("last sector %u, expected %u", t->last_sector, CARD_SECTORS - 1);
    if (!card.high_speed) FAIL("the host did not switch to high speed");
    for (long i = 0; i < operations; i++) random_transfer();
    for (int i = 0; i < 20000; i++) tick();
    if (card.state != TRAN) FAIL("card left in state %s", state_name[card.state]);
    std::printf("%s seed %llu: %ld reads %ld writes, %ld sectors, %ld CRC faults; card %ld commands, %ld blocks read, "
                "%ld written, %ld busy; %llu clocks, %d errors\n",
                errors ? "FAILED" : "PASSED", seed, n_reads, n_writes, n_sectors, n_faults, card.n_commands,
                card.n_blocks_read, card.n_blocks_written, card.n_busy, now, errors);
    delete t;
    return errors != 0;
}
