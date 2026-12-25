// Draws the scenes with the model: g3d_pictures g3d_sfu.mem directory
#include "g3d_model.h"
#include "g3d_scenes.h"
#include <cstdio>
using namespace g3d;
int main(int, char **v) {
    load_tables(v[1]);
    struct { const char *name; void (*f)(Scene &); } list[] = {{"lit", scene_lit}, {"textured", scene_textured}, {"effects", scene_effects}, {"voodootex", scene_voodootex}, {"vcomb", scene_vcomb}, {"gradients", scene_gradients}};
    for (auto &t : list) {
        u8 *mem = (u8 *)calloc(1, 1 << 28);
        Scene s(mem); t.f(s); s.end();
        Model m(mem); m.run(s.cmd.data(), s.cmd.size());
        FILE *f = fopen((std::string(v[2]) + "/" + t.name + ".ppm").c_str(), "wb");
        fprintf(f, "P6 %d %d 255\n", s.w, s.h);
        for (int y = 0; y < s.h; y++) for (int x = 0; x < s.w; x++) {
            int p = *(uint16_t *)(mem + s.color + y * s.pitch() + 2 * x);
            fputc((p >> 11) * 255 / 31, f); fputc((p >> 5 & 63) * 255 / 63, f); fputc((p & 31) * 255 / 31, f);
        }
        fclose(f);
        printf("%s: %zu dwords, %lu vertices, %lu triangles, %lu drawn, %lu clipped, %lu pixels, %lu pass, %lu quads, %lu tiles\n", t.name, s.cmd.size(), m.stats.vertices, m.stats.triangles,
               m.stats.drawn, m.stats.clipped, m.stats.pixels, m.stats.zpass, m.stats.quads, m.stats.tiles);
        free(mem);
    }
}
