// Plays traces on 86Box's Voodoo and writes each buffer checked as
// <trace>.<number>.ref: u32 width, u32 height, then 16-bit words.
//   play [-fill] [-ppm] [-screen] [-fb MB] [-tex MB] [-tmus N] trace...
// -fill puts what the reads return into the trace; without it they are
// compared. -ppm writes pictures too, -screen what the monitor shows at the
// end. The memory sizes are part of a trace's name: it ends in .fb4, .tmu2.
#include "box86.h"
#include "trace.h"
#include <cstring>
#include <sys/wait.h>
#include <unistd.h>

static bool fill, ppm, screen;
static int frame = 2, texture = 4, units = 1;

static void picture(const std::string &name, uint32_t width, uint32_t height, const uint16_t *words, bool depth) {
    FILE *file = fopen(name.c_str(), "wb");
    fprintf(file, "P6 %u %u 255\n", width, height);
    for (uint32_t i = 0; i < width * height; i++) {
        uint32_t v = words[i];
        uint8_t rgb[3] = {uint8_t(v >> 11 << 3), uint8_t(v >> 5 << 2), uint8_t(v << 3)};
        if (depth) rgb[0] = rgb[1] = rgb[2] = v >> 8;
        fwrite(rgb, 3, 1, file);
    }
    fclose(file);
}
static int play(const std::string &name) {
    Trace trace = load(name);
    if (name.find(".fb4") != name.npos) frame = 4;
    if (name.find(".tmu2") != name.npos) units = 2;
    box_open(frame, texture, units);
    int checks = 0, reads = 0, wrong = 0;
    for (Record &r : trace) {
        uint32_t got = 0;
        switch (r.op) {
            case WRITE32: box_write32(r.address, r.data); break;
            case WRITE16: box_write16(r.address, r.data); break;
            case READ32: got = box_read32(r.address); break;
            case READ16: got = box_read16(r.address); break;
            case CONFIG: box_config(r.data); break;
            case RETRACE: box_retrace(); break;
            case CHECK: {
                uint32_t size[2];
                const uint16_t *words = box_buffer(r.address, &size[0], &size[1]);
                std::string to = name + "." + std::to_string(r.data);
                FILE *file = fopen((to + ".ref").c_str(), "wb");
                fwrite(size, 4, 2, file);
                fwrite(words, 2, size[0] * size[1], file);
                fclose(file);
                if (ppm) picture(to + ".ppm", size[0], size[1], words, r.address == 2);
                checks++;
                break;
            }
            default: fprintf(stderr, "%s: 86Box has no operation %u\n", name.c_str(), r.op);
        }
        if (r.op == READ32 || r.op == READ16) {
            reads++;
            if (!fill && r.data != got && wrong++ < 5) fprintf(stderr, "%s: read of %06x gives %08x, not %08x\n", name.c_str(), r.address, got, r.data);
            r.data = got;
        }
    }
    if (fill) store(name, trace);
    if (screen) {
        uint32_t width, height;
        const uint32_t *lines = box_screen(&width, &height);
        FILE *file = fopen((name + ".screen.ppm").c_str(), "wb");
        fprintf(file, "P6 %u %u 255\n", width, height);
        for (uint32_t y = 0; y < height; y++)
            for (uint32_t x = 0; x < width; x++) {
                uint32_t v = lines[y * 2100 + x];
                uint8_t rgb[3] = {uint8_t(v >> 16), uint8_t(v >> 8), uint8_t(v)};
                fwrite(rgb, 3, 1, file);
            }
        fclose(file);
    }
    printf("%s: %zu operations, %d checks, %d reads%s\n", name.c_str(), trace.size(), checks, reads, wrong ? ", DIFFERENT" : "");
    return wrong != 0;
}
int main(int argc, char **argv) {
    int bad = 0;
    for (int i = 1; i < argc; i++) {
        std::string a = argv[i];
        if (a == "-fill") fill = true;
        else if (a == "-ppm") ppm = true;
        else if (a == "-screen") screen = true;
        else if (a == "-fb") frame = atoi(argv[++i]);
        else if (a == "-tex") texture = atoi(argv[++i]);
        else if (a == "-tmus") units = atoi(argv[++i]);
        else {
            fflush(stdout);
            pid_t child = fork();          // a new card for each
            if (!child) { int r = play(a); fflush(stdout); _exit(r); }
            int status;
            waitpid(child, &status, 0);
            if (status) { bad = 1; printf("%s: failed\n", a.c_str()); }
        }
    }
    return bad;
}
