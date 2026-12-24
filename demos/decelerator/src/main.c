/* DECELERATOR - a demo for the S3 ViRGE/DX and a Roland MT-32, for DOS */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <conio.h>
#include <float.h>
#include "scenes.h"
#include "music.h"

typedef struct { u32 frames, late, busy, worst, triangles, pixels; int least; float time; } score;     /* pixels in 256s */
static score scores[16];

/* The BIOS keyboard buffer, without a call to the BIOS */
static int key_waiting(void) { return *(volatile u16 *)0x41a != *(volatile u16 *)0x41c; }

static int scene_at(float frame)
{
    int i = scene_count - 1;
    while (i > 0 && frame < scenes[i].bar * BAR) i--;
    return i;
}

int main(int argc, char **argv)
{
    int i, port = 0x330, music = 1, report = 0, first = 0, last = 0, quit = 0;
    float frame, drift;
    int now_at = 0, step = 1;
    u32 now, before, missed = 0;

    last = demo_bars;
    for (i = 1; i < argc; i++) {
        char *a = argv[i];
        if (*a == '/' || *a == '-') a++;
        switch (*a) {
            case 'p': case 'P': port = (int)strtol(a + (a[1] == ':' ? 2 : 1), 0, 16); break;
            case 'q': case 'Q': music = 0; break;
            case 'n': case 'N': show_stats = 0; break;
            case 'r': case 'R': report = 1; break;
            case 'v': case 'V': free_running = 1; break;
            case 'b': case 'B': sscanf(a + (a[1] == ':' ? 2 : 1), "%d,%d", &first, &last); break;
            /* A batch file hands /B:32,40 on as two arguments. */
            case '0': case '1': case '2': case '3': case '4': case '5': case '6': case '7': case '8': case '9': last = atoi(a); break;
            default:
                puts("DECEL [/P:330] [/Q] [/N] [/R] [/V] [/B:first[,last]]\n"
                     "  /P  MPU-401 port in hex (default 330)\n"
                     "  /Q  no music\n"
                     "  /N  hide the live statistics, skip some pixel counts\n"
                     "  /R  print scene timings on exit\n"
                     "  /V  do not wait for the vertical retrace\n"
                     "  /B  start at bar first (0 to 95), stop before bar last\n"
                     "Esc quits.");
                return 1;
        }
    }
    puts("DECELERATOR");
    setup_tables();
    if (find_textures() || build_scenes()) {
        puts("Not enough memory.");
        return 1;
    }
    if (music) {
        printf("\nMPU-401 at %Xh", port);
        if (music_init(port)) puts(": no response, continuing without music");
        else music_setup();
    }
    if (virge_init()) {
        printf("\n%s\n", virge_error);
        return 1;
    }
    _control87(_PC_24 | _RC_NEAR, _MCW_PC | _MCW_RC);       /* faster division */
    timer_start();
    ring_ready = !ring_init();
    frame = (float)(first * BAR);
    demo_frame_prepare(frame);
    music_play(first * BAR * (TICKS / 60));
    before = counts();
    for (;;) {
        score *s = &scores[now_at];
        float took;
        int late;
        frame_begin();                                  /* waits for a free buffer */
        now = counts();
        took = MICROSECONDS(now - before) * (1 / 16667.0f);     /* in retraces */
        before = now;
        late = retraces_missed - missed; missed += late;
        if (s->frames) {
            s->time += took;
            s->late += late;
            stat_fps += (60 / (took > .1f ? took : .1f) - stat_fps) * .05f;
            if (!free_running && stat_fps > 60) stat_fps = 60;
            /* Fewer copies and particles when the time runs out */
            if (late > 0 && s->frames > 8 && detail > 128) detail -= 8;
            if (detail < s->least) s->least = detail;
            /* The next picture is as much later as it will be seen later, and
             * that stays near the music's clock. A frame is drawn for the time
             * it will be seen, some retraces after the CPU has begun it. */
            frame += free_running ? took : step + late;
            drift = music_tick * (60.0f / TICKS) + (free_running ? 2.5f + step * .5f : 1 + step * 2.5f) - frame;
            if (drift > 6 || drift < -6) frame += drift;
            else frame += drift * .04f;
        }
        if (quit || frame >= last * BAR) break;
        i = scene_at(frame);
        if (i != now_at || !scores[i].frames) {
            now_at = i; s = &scores[i]; step = scenes[i].step;
            s->least = detail = 256;
        }
        demo_frame(frame);
        now = MICROSECONDS(counts() - now);
        frame_end(step);
        s->frames++;
        s->busy += now;
        if (now > s->worst) s->worst = now;
        s->triangles += stat_tris;
        s->pixels += stat_pixels + stat_clipped >> 8;
        if (key_waiting()) quit = getch() == 27;
    }
    music_stop();
    engine_idle();
    ring_stop();
    timer_stop();
    virge_text();
    {
        float triangles = 0, pixels = 0, time = 0;
        u32 frames = 0, late = 0;
        for (i = 0; i < scene_count; i++) {
            triangles += scores[i].triangles; pixels += scores[i].pixels * 256.0f; time += scores[i].time;
            frames += scores[i].frames; late += scores[i].late;
        }
        printf("DECELERATOR\n\n%u frames drawn, %.1f a second", frames, time > 0 ? frames * 60 / time : 0);
        if (!free_running) printf(", %u retraces missed", late);
        printf(". %.2f million triangles, %.0f million pixels.\n\n", triangles / 1e6, pixels / 1e6);
    }
    if (report) {
        puts("bar  frames miss    fps   CPU ms   max ms  tris/frame  pixels/frame  min %");
        for (i = 0; i < scene_count; i++) {
            score *s = &scores[i];
            if (s->frames)
                printf("%3d  %6u %4u  %5.1f  %7.2f  %7.2f  %10.0f  %12.0f  %4d%%\n", scenes[i].bar, s->frames, s->late,
                       s->time > 0 ? s->frames * 60 / s->time : 0, s->busy / 1000.0 / s->frames, s->worst / 1000.0,
                       (float)s->triangles / s->frames, s->pixels * 256.0f / s->frames, s->least * 100 / 256);
        }
    }
    return 0;
}
