/* Plays song.h through Munt into a WAV file, at MIDI's byte rate and with the
 * pauses the DOS player makes.
 *   munt CONTROL.rom PCM.rom OUT.wav [first bar [last bar [channel mask, hex]]] */
#include <mt32emu.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "song.h"

#define RATE 32000
#define BAR (RATE * 60 / 150 * 4)
static mt32emu_context synth;
static short *out;
static int size, most, stolen, clipped;
static mt32emu_boolean MT32EMU_C_CALL quiet(void *d, const char *f, va_list l) { (void)d; (void)f; (void)l; return 0; }

static void render(int frames)
{
    while (frames > 0) {
        int n = frames < 64 ? frames : 64, i, used = 0;
        mt32emu_bit8u states[8] = { 0 };
        out = realloc(out, (size + n) * 4);
        mt32emu_render_bit16s(synth, out + size * 2, n);
        for (i = 0; i < 2 * n; i++) if (abs(out[size * 2 + i]) > 32766) clipped++;
        size += n; frames -= n;
        mt32emu_get_partial_states(synth, states);
        for (i = 0; i < 32; i++) used += (states[i >> 2] >> (i & 3) * 2 & 3) != 0;
        if (used > most) most = used;
        if (used == 32) stolen += n;
    }
}
int main(int argc, char **argv)
{
    mt32emu_report_handler_i handler = { 0 };
    int first = argc > 4 ? atoi(argv[4]) : 0, last = argc > 5 ? atoi(argv[5]) : 999, mask = argc > 6 ? strtol(argv[6], 0, 16) : 0xffff;
    int time = 0, busy = 0, start, longest = 0, bar, i;
    const unsigned char *p = song_setup, *end = song_setup + sizeof song_setup;
    FILE *f;
    (void)quiet;
    synth = mt32emu_create_context(handler, 0);
    if (mt32emu_add_rom_file(synth, argv[1]) < 0 || mt32emu_add_rom_file(synth, argv[2]) < 0) return printf("ROMs?\n"), 1;
    if (mt32emu_open_synth(synth) < 0) return printf("synth?\n"), 1;
    while (p < end) {
        int n = 0;
        while (p[n++] != 0xf7) ;
        mt32emu_parse_stream(synth, p, n);
        render((n * 32 / 100 + 45) * RATE / 1000);
        p += n;
    }
    size = most = stolen = clipped = 0;
    for (p = song_events; ; ) {
        int n;
        while (*p == 255) { time += 255; p++; }
        time += *p++;
        if (!(n = *p++) || time >= last * 960) break;
        start = (int)((long long)time * RATE / 600);
        if (time >= first * 960 && size < start - first * BAR) render(start - first * BAR - size);
        busy = busy < start ? start : busy;
        for (i = 0; i < n; ) {
            int bytes = (p[i] & 0xe0) == 0xc0 ? 2 : 3, keep = time >= first * 960 || ((p[i] & 0xf0) != 0x90 && (p[i] & 0xf0) != 0x80);
            if (p[i] < 0x80) return printf("bad song at tick %d\n", time), 1;
            if (time >= first * 960) busy += bytes * RATE / 3125;
            if (keep && mask >> (p[i] & 15) & 1)
                mt32emu_parse_stream(synth, p + i, bytes);
            i += bytes;
        }
        if (busy - start > longest) longest = busy - start;
        p += n;
    }
    render(RATE * 2);
    f = fopen(argv[3], "wb");
    { int h[11] = { 0x46464952, 36 + size * 4, 0x45564157, 0x20746d66, 16, 0x20001, RATE, RATE * 4, 0x100004, 0x61746164, size * 4 }; fwrite(h, 4, 11, f); }
    fwrite(out, 4, size, f);
    fclose(f);
    printf("%.1f s, %d of 32 partials at most, all in use for %.1f s, %d samples clipped, longest MIDI burst %.1f ms\n",
           size / (float)RATE, most, stolen / (float)RATE, clipped, longest * 1000.f / RATE);
    for (bar = 0; bar * BAR < size && getenv("LEVELS"); bar++) {
        double sum = 0; int peak = 0, n = size - bar * BAR < BAR ? size - bar * BAR : BAR;
        for (i = 0; i < n * 2; i++) { int v = out[bar * BAR * 2 + i]; sum += (double)v * v; if (abs(v) > peak) peak = abs(v); }
        printf("bar %2d  rms %5.0f  peak %5d\n", first + bar, __builtin_sqrt(sum / (n * 2 + 1)), peak);
    }
    return 0;
}
