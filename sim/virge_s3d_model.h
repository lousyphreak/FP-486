// Databook model of the S3d engine's 3D unit (virge_s3d_model.c).
#pragma once
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// The registers a 3D command reads, as the core stores them (documented
// bits only). l3d holds B140h-B17Ch and tri B500h-B57Ch, indexed by dword
// (entry 0 of each is CMD_SET's slot and unused).
struct s3d_model_regs {
    uint32_t z_base, dest_base, clip_lr, clip_tb, stride, z_stride;
    uint32_t tex_base, tex_bdr, fog, color0, color1, cmd;
    uint32_t l3d[16];
    uint32_t tri[32];
};

// Runs the 3D command in regs->cmd on 4 MiB of video memory.
void s3d_model_draw(uint8_t *vram, const struct s3d_model_regs *regs);

// Pixels the commands have reached so far (inside the clipping rectangle
// and line masks, drawn or not), for throughput figures.
extern uint64_t s3d_model_pixels;
extern uint32_t s3d_model_trace;

#ifdef __cplusplus
}
#endif
