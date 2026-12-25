// Shared types of the G3D core: see README.md for the programming model.
package g3d_pkg;
    // ------------------------------------------------------------ registers
    // Pixel state, applied between triangles.
    localparam logic [7:0]
        R_COLOR_BASE = 8'h00, R_COLOR_PITCH = 8'h01, R_Z_BASE = 8'h02, R_Z_PITCH = 8'h03,
        R_SCISSOR0 = 8'h04, R_SCISSOR1 = 8'h05, R_RASTER = 8'h06, R_ZMODE = 8'h07,
        R_STENCIL0 = 8'h08, R_STENCIL1 = 8'h09, R_BLEND = 8'h0a, R_ZOFFSET = 8'h0b,
        R_STIPPLE = 8'h0c, R_DETAIL0 = 8'h0d, R_DETAIL1 = 8'h0e,
        R_TEX0 = 8'h10, R_TEX1 = 8'h14, R_COMB2 = 8'h18,
        R_COMB = 8'h20, R_FINAL0 = 8'h28, R_FINAL1 = 8'h29, R_CONST0 = 8'h2a, R_CONST1 = 8'h2b, R_FOG = 8'h2c,
        R_KEY = 8'h2d,
        R_CLEAR_COLOR = 8'h30, R_CLEAR_Z = 8'h31,
    // Vertex state, applied between draws.
        R_VTX_BASE = 8'h40, R_VTX_FORMAT = 8'h41, R_VS_PC = 8'h42, R_CLIP_PC = 8'h43;

    typedef logic [27:4] line_t;           // a 16-byte line of the board's DDR3

    localparam int CTX = 8;                // pixel states in flight
    localparam int CTXW = 3;
    localparam int TRIS = 32;              // triangles between setup and the interpolators
    localparam int TRIW = 5;
    localparam int SLOTW = 6;              // the vertex buffer: slots, of which the last ten are the clipper's
    localparam int SLOTS = 54;
    localparam int THW = 6;                // threads of the vertex engine
    localparam int VERS = 4;               // versions of the constants and the vertex state in use at once
    localparam int VERW = 2;
    // What a word of the primitive queue changes: a register, or an entry of a table
    localparam int SAW = 12;               // {kind, address}
    localparam logic [3:0] K_REG = 0, K_PAL = 1, K_FOG = 2, K_PAL0 = 4, K_PAL1 = 8;      // K_PALn + bank: of one texture unit
    typedef struct packed {
        logic [27:2] base;
        logic [7:0] format;
        logic [5:0] stride;                // dwords
        logic [8:0] pc;
    } vtx_t;

    // Pixel state as the units hold it, one entry per context.
    typedef struct packed {
        logic [27:4] base;
        logic [15:4] pitch;
        logic wide;                        // 32 bits a pixel, otherwise 16
        logic rgb555;
    } surface_t;

    typedef struct packed {
        logic [27:7] base;                 // 8x4 pixel tiles of 128 bytes
        logic [8:0] pitch;                 // tiles in a row
        logic hiz;                         // the surface has entries in the tile store
        logic ztest, zwrite;
        logic [2:0] zfunc;
        logic stencil;
        logic [2:0] sfunc, sfail, zfail, zpass;
        logic [7:0] sref, smask, swmask;
        logic late;                        // written after the alpha test
        logic wide16;                      // 16 bits of depth, in bits 23-8
        logic float;                       // the depth is 1/w: as a float of 4.12 bits
        logic bias, konst;                 // offset[15:0] is added; offset[31:16] is what is compared
        logic [31:0] offset;
        logic stippled;
        logic [31:0] stipple;              // of a tile: rows of 8
    } zstate_t;

    typedef struct packed {
        logic [27:3] base;
        logic [3:0] fmt, logw, logh;
        logic [1:0] wraps, wrapt;          // 0 repeat, 1 clamp, 2 mirror
        logic maglin, minlin;
        logic [1:0] mip;                   // 0 none, 1 nearest, 2 linear
        logic [3:0] maxlevel;
        logic en, cube, proj;
        logic [7:0] bias;                  // s4.4
        // The Voodoo's textures
        logic voodoo;                      // its coordinates, layout and levels
        logic fmt4;                        // the format's top bit
        logic [5:0] lodmin, lodmax;        // 4.2
        logic split, odd;                  // only the even or odd levels are there
        logic [1:0] bank;                  // of the palette
        logic own_q;                       // q is the divisor
        logic flip;                        // the factor is inverted at odd levels
        logic detail;                      // the factor is the detail's, otherwise the level's fraction
        logic positive;                    // coordinates are 0 where the divisor is negative
        logic [16:0] tdetail;              // scale 3, bias 6, max 8
    } tstate_t;

    typedef struct packed {
        logic [3:0][7:0] rgbin, ain;       // D C B A
        logic [19:0] rgbout, aout;
        logic [7:0] rgbplus, aplus;        // E, added to the sum
    } stage_t;
    typedef struct packed {
        stage_t [2:0] stage;
        logic [1:0] stages;                // general stages in use, less one
        logic factors;                     // the textures' factors are in the alphas of secondary (unit 0) and spare 1 (unit 1)
        logic override;                    // the last stage sees constant 0 as the primary colour where texture 0's alpha is 128 or more
        logic [30:0] key;                  // see R_KEY
        logic table_fog;                   // the fog's alpha comes from the table
        logic [3:0][7:0] fin0;             // D C B A
        logic [2:0][7:0] fin1;             // G F E
        logic [31:0] const0, const1;
        logic [23:0] fog;
        logic [1:0] tex;                   // units in use
    } cstate_t;

    typedef struct packed {
        surface_t surface;
        logic blend;
        logic [3:0] src, dst;
        logic dither;
        logic [3:0] mask;                  // a r g b
        logic atest;
        logic [2:0] afunc;
        logic [7:0] aref;
        logic late;
        logic kill;                        // the combiners' kill counts
        logic matrix, two;                 // the Voodoo's dither: 4x4, or 2x2
    } rstate_t;

    typedef struct packed {
        zstate_t z;
        tstate_t [1:0] t;
        cstate_t c;
        rstate_t r;
    } ctx_t;

    typedef struct packed {                // what the setup unit needs of the state
        logic [1:0] cull;
        logic flat;
        logic [1:0] tex, rq;               // coordinates s t, and r q
        logic primary, secondary;
        logic [23:0] zoffset;
        logic [10:0] x0, y0, x1, y1;       // scissor, inclusive
    } sctx_t;
    // ---------------------------------------------------- the Voodoo's part
    // Without FULL (g3d.sv) the core has only what a Voodoo Graphics uses. All
    // else in the state has a fixed value then. These functions stand behind
    // every table that holds state, so that synthesis sees it and drops the
    // logic. `units` is how many texture units there are.
    function automatic zstate_t z_part(input zstate_t s, input logic full);
        z_part = s;
        if (!full) begin
            {z_part.hiz, z_part.stencil, z_part.sfunc, z_part.sfail, z_part.zfail, z_part.zpass, z_part.sref, z_part.smask, z_part.swmask} = '0;
            z_part.wide16 = 1'b1;
        end
    endfunction
    function automatic tstate_t t_part(input tstate_t s, input logic full);
        t_part = s;
        if (!full) begin
            {t_part.cube, t_part.proj, t_part.mip, t_part.maxlevel, t_part.wraps[1], t_part.wrapt[1]} = '0;
            {t_part.voodoo, t_part.own_q} = '1;
        end
    endfunction
    function automatic logic [7:0] arg_part(input logic [7:0] a);          // mapped: not at all, 1 - x, or -x with its sign
        return {a[7], a[7], a[5:0]};
    endfunction
    function automatic cstate_t c_part(input cstate_t s, input logic full, input int units);
        c_part = s;
        if (!full) begin
            for (int k = 0; k < 3; k++) begin
                for (int j = 0; j < 4; j++) begin
                    c_part.stage[k].rgbin[j] = arg_part(s.stage[k].rgbin[j]);
                    c_part.stage[k].ain[j] = arg_part(s.stage[k].ain[j]);
                end
                {c_part.stage[k].rgbplus[7:5], c_part.stage[k].aplus[7:5]} = '0;
                {c_part.stage[k].rgbout[19:12], c_part.stage[k].rgbout[7:0]} = '0;         // only the sum, as it is
                {c_part.stage[k].aout[19:12], c_part.stage[k].aout[7:0]} = '0;
            end
            c_part.fin1[1:0] = '0;
            c_part.factors = 1'b1;
        end
        if (units == 1) {c_part.stage[2], c_part.stages[1], c_part.tex[1]} = '0;
    endfunction
    function automatic rstate_t r_part(input rstate_t s, input logic full);
        r_part = s;
        if (!full) begin
            {r_part.surface.wide, r_part.surface.rgb555} = '0;
            {r_part.mask, r_part.matrix} = {{4{s.mask[0]}}, 1'b1};
        end
    endfunction
    function automatic sctx_t s_part(input sctx_t s, input logic full, input int units);
        s_part = s;
        if (!full) {s_part.cull, s_part.flat, s_part.zoffset, s_part.rq} = {27'b0, s.tex};
        if (units == 1) {s_part.tex[1], s_part.rq[1]} = '0;
    endfunction

    typedef struct packed {                // work for the setup unit
        logic null_job;                    // no triangle, or a rejected one
        logic marker;                      // ends the context
        logic release_slots;               // the last job of a triangle in the queue
        // With one of these the corners have start values, changes along x and
        // along y: a triangle with grad, all of the box from a to b and c
        // with rect. Pixels are a rect without grad: their 1/w is 1, and
        // they have no texture.
        logic grad;
        logic rect;
        logic [CTXW-1:0] ctx;
        logic [SLOTW-1:0] prov, c, b, a;
    } sjob_t;

    // ------------------------------------------------------------ triangles
    localparam int VW = 36;                // attribute planes: see g3d_setup
    localparam int CW = 24;
    typedef struct packed {
        logic signed [VW-1:0] base, dx, dy;
    } plane_t;
    typedef struct packed {
        logic signed [CW-1:0] base, dx, dy;
    } cplane_t;
    // Attribute pairs in the order the setup unit works them out.
    localparam logic [3:0] P_ZW = 0, P_ST0 = 1, P_RQ0 = 2, P_ST1 = 3, P_RQ1 = 4, P_RG = 5, P_BA = 6, P_SRG = 7, P_SBF = 8,
                           P_SB = 9;       // P_SBF's first half, flat

    typedef struct packed {                // a triangle for the rasterizer
        logic marker;
        logic [TRIW-1:0] tri_id;
        logic [CTXW-1:0] ctx;
        logic [10:0] x0, y0, x1, y1;       // pixels to draw, inclusive
        logic [2:0][33:0] e;               // edges at the first pixel of the tile of (x0, y0)
        logic [2:0][17:0] ex, ey;          // and their steps
    } rjob_t;
    typedef struct packed {                // a tile of 8x4 pixels
        logic [TRIW-1:0] tri_id;
        logic [CTXW-1:0] ctx;
        logic [7:0] tx;
        logic [8:0] ty;
        logic [7:0] dx;                    // tiles from the triangle's reference
        logic [8:0] dy;
        logic [31:0] cov;                // rows of 8
        logic last;                        // the triangle's last tile (may cover nothing)
        logic marker;                      // no pixels: ends the context
    } tile_t;

    typedef struct packed {                // 2x2 pixels
        logic [TRIW-1:0] tri_id;
        logic [CTXW-1:0] ctx;
        logic [9:0] qx;                    // on the surface
        logic [9:0] qy;
        logic [9:0] dqx, dqy;              // from the triangle's reference
        logic [3:0] cov;                 // {(1,1), (0,1), (1,0), (0,0)}, (x, y)
        logic last;                        // the triangle's last quad (may cover nothing)
        logic marker;                      // no pixels: ends the context
    } quad_t;

    localparam int NW = 11;                // counts more than the pipeline holds
    typedef struct packed {                // a quad with its place in the colour cache
        quad_t q;
        logic color;                       // it has one
        logic [4:0] slot;
        logic filled;                      // its line is read from memory before
        logic [NW-1:0] evict, fill;        // victims and fills that have to be through
    } cquad_t;
    // Combiner values: -1 to 1 are -256 to 256
    typedef logic signed [9:0] val_t;
    typedef val_t [3:0] reg_t;             // b g r a
    typedef struct packed {                // the registers that change
        reg_t primary, secondary, tex0, tex1, spare0, spare1;
    } regs_t;
    typedef struct packed {                // and its colours, a r g b, each 0 to 255
        cquad_t c;
        logic [3:0][3:0][7:0] argb;        // pixel, channel (b first)
        logic [3:0] kill;
    } pixel_t;

    // --------------------------------------------------------------- memory
    localparam int WRITERS = 3;            // depth, colour, clear
    typedef struct packed {
        logic [27:4] line;
        logic [15:0] sel;
        logic [127:0] data;
        logic mark;                        // the writer wants to know when this one has left
    } write_t;
    localparam int READERS = 6;            // command, vertex, texture 0 and 1, Z, colour
    localparam int RD_CP = 0, RD_VTX = 1, RD_T0 = 2, RD_T1 = 3, RD_Z = 4, RD_C = 5;

    // ------------------------------------------------------------ functions
    // Where a level of a Voodoo texture starts, in texels from the base. The
    // long side of level 0 is 256, `aspect` its log2 ratio to the other one.
    function automatic logic [16:0] level_size(input logic [1:0] aspect, input logic [3:0] level);
        logic [4:0] n;                     // log2; a level has 4 texels at least, and 8x1 and 4x1 count double
        logic [3:0] w, h;
        w = level > 4'd8 ? 4'd0 : 4'd8 - level;
        h = w > 4'(aspect) ? w - 4'(aspect) : 4'd0;
        n = 5'(w) + 5'(h);
        if (w >= 4'd2 && w < 4'd4 && h == 0) n = 5'(w) + 5'd1;
        return 17'd1 << (n < 5'd2 ? 5'd2 : n);
    endfunction
    function automatic logic [17:0] level_start(input logic [1:0] aspect, input logic [3:0] level, input logic split, input logic odd);
        logic [17:0] at;
        at = '0;
        for (int k = 0; k < 9; k++)
            if (4'(k) < level && (!split || k[0] == odd)) at += 18'(level_size(aspect, 4'(k)));
        return at;
    endfunction
    function automatic logic compare(input logic [2:0] f, input logic lt, input logic eq);
        return (f[0] && lt) || (f[1] && eq) || (f[2] && !lt && !eq);
    endfunction
    function automatic val_t up(input logic [7:0] c);
        return val_t'({2'b0, c}) + val_t'({9'b0, c[7]});
    endfunction
    function automatic reg_t color(input logic [31:0] c);
        return {up(c[31:24]), up(c[23:16]), up(c[15:8]), up(c[7:0])};
    endfunction
    // An argument of a combiner as the state has it: register 4, alpha, mapping 3
    typedef struct packed {
        logic [2:0] sel, asel;             // the registers in order, or 6 a value that all pixels share; for alpha also 7, the pixel's fog
        logic alpha;                       // the alpha for all channels (otherwise blue is alpha's)
        val_t [3:0] k;
        logic twice, minus, signs;         // mapping: +-(x or 2x) + offset, x >= 0 or not
        logic [9:0] offset;
    } arg_t;
    function automatic arg_t decode(input logic [7:0] a, input logic [31:0] const0, input logic [31:0] const1, input logic [23:0] fog);
        arg_t d;
        case (a[3:0])
            4'd4: d.sel = 3'd0;
            4'd5: d.sel = 3'd1;
            4'd8: d.sel = 3'd2;
            4'd9: d.sel = 3'd3;
            4'd12: d.sel = 3'd4;
            4'd13: d.sel = 3'd5;
            default: d.sel = 3'd6;
        endcase
        d.asel = a[3:0] == 4'd3 ? 3'd7 : d.sel;
        d.alpha = a[4];
        d.k = a[3:0] == 4'd1 ? color(const0) : a[3:0] == 4'd2 ? color(const1) : a[3:0] == 4'd3 ? color({8'h00, fog}) : '0;
        d.twice = a[7:6] == 2'd1;
        d.minus = a[5];
        d.signs = a[7:6] == 2'd3;
        case (a[7:5])
            3'd1, 3'd3: d.offset = 10'd256;
            3'd2: d.offset = -10'sd256;
            3'd4: d.offset = -10'sd128;
            3'd5: d.offset = 10'd128;
            default: d.offset = '0;
        endcase
        return d;
    endfunction

    // ------------------------------------------------------------- counters
    // What g3d_counters counts, in clocks. tools/g3dstat.py has the same
    // list. First the core's; every handshake has a pair: handed over, and
    // waiting for the unit behind it.
    localparam int EV_LINKS = 0;           // commands, vertex threads, assembled triangles, setup, rasterizer, tiles, quads after the depth
                                           // test, quads with a colour slot, quads into blending
    localparam int LINKS = 9;
    localparam int EV_BUSY = EV_LINKS + 2*LINKS;   // units: commands, vertex fetch, vertex engine, clipper, setup, rasterizer, depth, colour,
                                           // interpolation, texture 0 and 1, combiners, memory, and all of the core
    localparam int BUSY = 14;
    localparam int EV_VERTICES = EV_BUSY + BUSY;
    localparam int EV_TILES_KEPT = EV_VERTICES + 1;        // by Hi-Z
    localparam int EV_Z_LOOKUPS = EV_TILES_KEPT + 1;       // of tiles in the depth cache, and misses
    localparam int EV_TEX_LOOKUPS = EV_Z_LOOKUPS + 2;      // of quads, units 0 and 1, and those with a miss
    localparam int EV_C_LOOKUPS = EV_TEX_LOOKUPS + 4;      // of quads in the colour cache, and slots given out for a miss
    localparam int EV_TESTED = EV_C_LOOKUPS + 2;           // pixels in three bits, 1, 2 and 4: into the depth test
    localparam int EV_PASSED = EV_TESTED + 3;              // to texturing
    localparam int EV_DRAWN = EV_PASSED + 3;               // to blending, not killed
    localparam int EV_TEX_ROOM = EV_DRAWN + 3;             // a quad waits for a texture unit,
    localparam int EV_TEXEL_WAITS = EV_TEX_ROOM + 1;       // for its texels,
    localparam int EV_COMBINE_WAITS = EV_TEXEL_WAITS + 1;  // with them for the combiners
    localparam int EV_CLEARING = EV_COMBINE_WAITS + 1, EV_FLUSHING = EV_CLEARING + 1;
    localparam int EV_READ = EV_FLUSHING + 1;              // lines: commands and vertices, texture 0 and 1, depth, colour
    localparam int EV_WRITE = EV_READ + 5;                 // depth, colour, clear
    localparam int EV_WRITES_FULL = EV_WRITE + 3;          // of 16 bytes
    localparam int EV_MEM_WAITS = EV_WRITES_FULL + 1;
    localparam int EVENTS = EV_MEM_WAITS + 1;
    // The ones of g3d_device
    localparam int EV_CLOCKS = EVENTS;
    localparam int EV_CPU = EV_CLOCKS + 1;                 // the 486 has a bus cycle: to a device, RAM read, RAM write
    localparam int EV_NATIVE = EV_CPU + 3;                 // native interface: writes, clocks they wait, clocks of reads
    localparam int EV_HOST = EV_NATIVE + 3;                // the Voodoo's: the same, reads, and those of the frame buffer
    localparam int EV_PORT = EV_HOST + 5;                  // the DDR3 port: lines, clocks a line waits
    localparam int EV_OWNERS = EV_PORT + 2;                // lines of the ViRGE, core reads, core writes, uploads, CPU reads
    localparam int EV_UPLOADS = EV_OWNERS + 5;             // lines, and full ones
    localparam int EV_VOODOO = EV_UPLOADS + 2;             // as in voodoo.sv
    localparam int VOODOO_EVENTS = 22;
    localparam int ALL_EVENTS = EV_VOODOO + VOODOO_EVENTS;
endpackage
