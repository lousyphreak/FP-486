/* Redraw pacing and passive capture. The FPGA clock is 100 MHz. Period and
 * idle ticks are 4096 clocks, capture ticks are 8192 clocks. */
#include <stdlib.h>
#include <string.h>

#include "fp486.h"
#include "hw.h"

enum { RUNNING = 0x400, WRAPPED = 0x200, FLIP = 1u << 28 };
static const unsigned kib[] = { 1, 2, 4, 8, 12, 16, 24, 32, 48, 64 };
static const unsigned gaps[] = { 6, 12, 18, 24, 50, 74, 98, 122 };
enum { COLS = sizeof(kib) / sizeof(*kib), ROWS = sizeof(gaps) / sizeof(*gaps) };

static unsigned ticks_us(unsigned ticks)
{
    return (ticks * 4096 + 50) / 100;
}

static void show_pace(void)
{
    u32 config = in32(PACE_CONFIG), period = config & 4095;
    if (period)
        out("Pacing %u fps, %u bytes, idle %u us, page flips %s\n",
            (100000000 + period * 2048) / (period * 4096),
            (256 - ((config >> 12) & 255)) * 256, ticks_us(config >> 20 & 255),
            config & FLIP ? "on" : "off");
    else
        outs("Pacing off.");
    if (in32(PACE_CAPTURE) & RUNNING)
        outs("Recording. Press Ctrl+Alt+F12 in the game to freeze the capture.");
}

/* Prefer a region where moving either knob one step makes little difference.
 * Start near 8 KiB and 4 ms. A higher threshold leaves fewer bytes over
 * which the hardware can spread its delay. */
static void recommend(unsigned hits[ROWS][COLS], unsigned flip)
{
    int row, col, r, c, best = 100, best_row = 0, best_col = 0;
    for (row = 1; row < ROWS - 1; ++row)
        for (col = 1; col < COLS - 1; ++col) {
            unsigned lo = hits[row][col], hi = lo;
            int distance = abs(row - 4) + abs(col - 3);
            for (r = row - 1; r <= row + 1; ++r)
                for (c = col - 1; c <= col + 1; ++c) {
                    if (hits[r][c] < lo) lo = hits[r][c];
                    if (hits[r][c] > hi) hi = hits[r][c];
                }
            if (lo >= 3 && (hi - lo) * 20 <= hi && distance < best) {
                best = distance;
                best_row = row;
                best_col = col;
            }
        }
    if (best == 100)
        outs("No stable region. Capture a steady scene and try again.");
    else
        out("Try FP486 PACE fps %u %u %u   (replace fps with your target rate)\n",
            kib[best_col] * 1024, ticks_us(2 * gaps[best_row]), flip);
}

static int analyze(void)
{
    u32 runs[512], status = in32(PACE_CAPTURE);
    unsigned count, elapsed = 0, flips = 0, waits = 0, i, r, c;
    unsigned hits[ROWS][COLS] = { { 0 } };

    if (status & RUNNING) {
        out32(PACE_CAPTURE, 0);
        status = in32(PACE_CAPTURE);
        outs("Capture stopped here. For gameplay only, freeze in the game with Ctrl+Alt+F12.");
    }
    /* Use the last four seconds or stop at the most recent saturated
       interval (about 168 ms), often a loading pause or scene change. */
    count = status & WRAPPED ? 512 : status & 511;
    for (i = 0; i < count && elapsed < 48828; ++i) {
        u32 word, dt;
        out32(PACE_DATA, (status - 1 - i) & 511);
        word = in32(PACE_DATA);
        dt = word >> 12 & 2047;
        if (dt == 2047)
            break;
        runs[i] = word;
        elapsed += dt;
        flips += word >> 30 & 1;
        waits += word >> 31;
    }
    count = i;
    if (!elapsed) {
        outs("No timed runs. Use FP486 PACE /CAPTURE, then Ctrl+Alt+F12 during play.");
        return 1;
    }
    out("%u runs in %u ms, %u page changes, %u runs with pacing waits.\n",
        count, (ticks_us(2 * elapsed) + 500) / 1000, flips, waits);
    outs("Estimated redraws/sec by idle gap and minimum write size (KiB)");
    out("Gap us");
    for (c = 0; c < COLS; ++c)
        out("%7u", kib[c]);
    out("\n");
    for (r = 0; r < ROWS; ++r) {
        unsigned size = 0;
        /* Replay oldest first. A flip or a long enough gap ends the group. */
        for (i = count; i; --i) {
            u32 word = runs[i - 1];
            size += word & 4095;
            if (i == 1 || (word & (1u << 30)) || ((word >> 23) & 127) >= gaps[r]) {
                for (c = 0; c < COLS; ++c)
                    hits[r][c] += size >= kib[c] * 8;
                size = 0;
            }
        }
        out("%6u", ticks_us(2 * gaps[r]));
        for (c = 0; c < COLS; ++c) {
            /* 12207.03 capture ticks per second. */
            unsigned tenths = (hits[r][c] * 122070 + elapsed / 2) / elapsed;
            out("%5u.%u", tenths / 10, tenths % 10);
        }
        out("\n");
    }
    if (waits)
        outs("Pacing altered the gaps. Use /OFF before capturing for tuning.");
    else
        recommend(hits, flips != 0);
    return 0;
}

int cmd_pace(int argc, char **argv)
{
    unsigned v[] = { 0, 8192, 4096, 1 };
    unsigned period, gap;
    int i;
    if (in32(PACE_CAPTURE) >> 16 != 0x5043) {
        outs("This bitstream has no VGA pacer.");
        return 1;
    }
    if (argc == 1 && !stricmp(argv[0], "/ANALYZE"))
        return analyze();
    if (argc == 1 && !stricmp(argv[0], "/CAPTURE"))
        out32(PACE_CAPTURE, 1);
    else if (argc == 1 && !stricmp(argv[0], "/OFF"))
        out32(PACE_CONFIG, 0);
    else if (argc) {
        if (argc > 4)
            return usage_error(argv[4]);
        for (i = 0; i < argc; ++i) {
            char *end;
            v[i] = strtoul(argv[i], &end, 10);
            if (*end || end == argv[i])
                return usage_error(argv[i]);
        }
        if (v[0] < 6 || v[0] > 24414) return usage_error(argv[0]);
        if (!v[1] || v[1] > 65536 || v[1] % 256) return usage_error(argv[1]);
        if (v[2] > 10445 || (v[2] && v[2] < 41)) return usage_error(argv[2]);
        if (v[3] > 1) return usage_error(argv[3]);
        period = (100000000 + 2048 * v[0]) / (4096 * v[0]);
        gap = (100 * v[2] + 2048) / 4096;
        out32(PACE_CONFIG, period | ((256 - v[1] / 256) << 12) | (gap << 20) | (v[3] << 28));
    }
    show_pace();
    return 0;
}
