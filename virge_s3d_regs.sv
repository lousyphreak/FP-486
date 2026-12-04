// S3d engine register file (databook 19) and the consumer of the S3d FIFO.
//
// Registers with the same mnemonic are one physical register with several
// addresses (19.1): SRC_BASE for the three 2D commands, DEST_BASE, CLIP_L_R
// and CLIP_T_B for all five, DEST_SRC_STR for all five, PAT_FG_CLR for the 2D
// ones, CMD_SET for all five, and so on. Only the documented bits are stored;
// reserved bits read as 0.
//
// There is one register set. The 2D unit works in it and updates the
// coordinates and counts as it draws, which is what makes autoexecute launch
// "the same command with new parameters", and why a read while the engine is
// busy returns working values ("undefined", 19). Register writes therefore
// wait in the FIFO while the 2D unit is busy, and while the 3D unit walks a
// command (it keeps what it needs after that). A write that launches a 2D
// command waits until the whole engine is idle. Image transfer data goes to
// the engine; with no command running it is dropped.
//
// A command launches when CMD_SET is written with AE (bit 0) clear, or, with
// AE set, when the last register of a command's set is written: RDEST_XY
// (A50C), LYCNT (A97C), PYCNT (AD7C), 3YCNT (B17C) or TY_01_Y12 (B57C).
module virge_s3d_regs (
    input  wire clk, reset,
    // S3d FIFO head.
    input  wire fifo_empty,
    input  virge_pkg::s3d_write_t fifo_head,
    output logic fifo_pop,
    // Register reads, answered at once.
    input  wire [12:2] rd_addr,
    output logic [31:0] rd_data,
    // Engine.
    input  wire engine_busy,
    input  wire regs_hold,             // register writes wait
    input  wire engine_data_ready,     // the running command takes image data
    output logic launch,
    output logic data_valid,
    output logic [31:0] data,
    output logic [3:0] data_sel,
    output virge_pkg::s3d_regs_t regs,
    output logic [31:0] pattern [48],
    input  wire engine_update,         // the engine writes back working registers
    input  virge_pkg::s3d_regs_t engine_regs
);
    import virge_pkg::*;

    typedef enum logic [5:0] {
        R_NONE, R_SRC_BASE, R_DEST_BASE, R_CLIP_LR, R_CLIP_TB, R_STRIDE, R_MONO0, R_MONO1,
        R_PAT_BG, R_PAT_FG, R_SRC_BG, R_SRC_FG, R_CMD, R_RWH, R_RSRC, R_RDEST,
        R_LXEND, R_LDX, R_LXSTART, R_LYSTART, R_LYCNT,
        R_PRDX, R_PRXSTART, R_PLDX, R_PLXSTART, R_PYSTART, R_PYCNT,
        R_Z_BASE, R_Z_STRIDE, R_TEX_BASE, R_TEX_BDR, R_FOG, R_COLOR0, R_COLOR1,
        R_L3D, R_TRI, R_PATTERN
    } reg_id_t;

    // Address decode: block A0/A4/A8/AC/B0/B4 from bits 12-10, register
    // offset D4h-17Ch from bits 9-2.
    function automatic reg_id_t decode(input logic [12:2] a);
        logic [2:0] block = a[12:10];
        logic [9:0] off = {a[9:2], 2'b00};
        if (block == 3'd0)
            return off >= 10'h100 && off <= 10'h1BC ? R_PATTERN : R_NONE;
        if (block > 3'd5) return R_NONE;
        case (off)
            10'h0D4: return block <= 3'd3 ? R_SRC_BASE : R_Z_BASE;
            10'h0D8: return R_DEST_BASE;
            10'h0DC: return R_CLIP_LR;
            10'h0E0: return R_CLIP_TB;
            10'h0E4: return R_STRIDE;
            10'h0E8: return block == 3'd1 || block == 3'd3 ? R_MONO0 : block >= 3'd4 ? R_Z_STRIDE : R_NONE;
            10'h0EC: return block == 3'd1 || block == 3'd3 ? R_MONO1 : block == 3'd5 ? R_TEX_BASE : R_NONE;
            10'h0F0: return block == 3'd1 || block == 3'd3 ? R_PAT_BG : block == 3'd5 ? R_TEX_BDR : R_NONE;
            10'h0F4: return block <= 3'd3 ? R_PAT_FG : R_FOG;
            10'h0F8: return block == 3'd1 ? R_SRC_BG : block == 3'd5 ? R_COLOR0 : R_NONE;
            10'h0FC: return block == 3'd1 ? R_SRC_FG : block == 3'd5 ? R_COLOR1 : R_NONE;
            10'h100: return R_CMD;
            default: ;
        endcase
        case (block)
            3'd1: case (off)
                10'h104: return R_RWH;
                10'h108: return R_RSRC;
                10'h10C: return R_RDEST;
                default: return R_NONE;
            endcase
            3'd2: case (off)
                10'h16C: return R_LXEND;
                10'h170: return R_LDX;
                10'h174: return R_LXSTART;
                10'h178: return R_LYSTART;
                10'h17C: return R_LYCNT;
                default: return R_NONE;
            endcase
            3'd3: case (off)
                10'h168: return R_PRDX;
                10'h16C: return R_PRXSTART;
                10'h170: return R_PLDX;
                10'h174: return R_PLXSTART;
                10'h178: return R_PYSTART;
                10'h17C: return R_PYCNT;
                default: return R_NONE;
            endcase
            3'd4: return off >= 10'h144 && off <= 10'h17C && off != 10'h154 && off != 10'h160 &&
                         off != 10'h164 && off != 10'h168 ? R_L3D : R_NONE;
            3'd5: return off >= 10'h104 && off <= 10'h17C ? R_TRI : R_NONE;
            default: return R_NONE;
        endcase
    endfunction

    function automatic logic [31:0] l3d_mask(input logic [9:0] off);
        case (off)
            10'h16C: return 32'h07FF_07FF;
            10'h178: return 32'h0000_07FF;
            10'h17C: return 32'h8000_07FF;
            default: return 32'hFFFF_FFFF;
        endcase
    endfunction
    function automatic logic [31:0] tri_mask(input logic [9:0] off);
        case (off)
            10'h104, 10'h108: return 32'h000F_FFFF;
            10'h178: return 32'h0000_07FF;
            10'h17C: return 32'h87FF_07FF;
            default: return 32'hFFFF_FFFF;
        endcase
    endfunction

    localparam logic [31:0] BASE_MASK = 32'h003F_FFF8, XY_MASK = 32'h07FF_07FF,
                            STRIDE_MASK = 32'h0FF8_0FF8, COLOR_MASK = 32'h00FF_FFFF;

    // --------------------------------------------------------- FIFO consumer
    wire head_image = !fifo_empty && fifo_head.image;
    wire head_register = !fifo_empty && !fifo_head.image;
    // A launch blocks the next write until the engine reports busy.
    wire reg_id_t wid = decode(fifo_head.reg_addr);
    wire [9:0] woff = {fifo_head.reg_addr[9:2], 2'b00};
    wire [31:0] cmd_next;
    wire last_reg = wid == R_RDEST || wid == R_LYCNT || wid == R_PYCNT ||
                    ((wid == R_L3D || wid == R_TRI) && woff == 10'h17C);
    wire launches_2d = wid == R_CMD ? !cmd_next[0] && !cmd_next[31] : last_reg && r.cmd[0] && !r.cmd[31];
    wire reg_write = head_register && !regs_hold && !(launches_2d && engine_busy) && !launch;
    assign fifo_pop = reg_write || (head_image && (!(engine_busy || launch) || engine_data_ready));
    assign data_valid = head_image && engine_busy && engine_data_ready;
    assign data = fifo_head.data;
    assign data_sel = fifo_head.sel;

    function automatic logic [31:0] merge(input logic [31:0] old, input logic [31:0] mask);
        return merge32(old, fifo_head.data, fifo_head.sel) & mask;
    endfunction

    s3d_regs_t r;

    assign cmd_next = merge(r.cmd, 32'hFFFF_FFFF);
    always_ff @(posedge clk) begin
        launch <= 1'b0;
        if (reset) begin
            r <= '0;
            for (int i = 0; i < 48; i++) pattern[i] <= '0;
        end else if (reg_write) begin
            case (wid)
                R_SRC_BASE: r.src_base <= merge(r.src_base, BASE_MASK);
                R_DEST_BASE: r.dest_base <= merge(r.dest_base, BASE_MASK);
                R_CLIP_LR: r.clip_lr <= merge(r.clip_lr, XY_MASK);
                R_CLIP_TB: r.clip_tb <= merge(r.clip_tb, XY_MASK);
                R_STRIDE: r.stride <= merge(r.stride, STRIDE_MASK);
                R_MONO0: r.mono0 <= merge(r.mono0, '1);
                R_MONO1: r.mono1 <= merge(r.mono1, '1);
                R_PAT_BG: r.pat_bg <= merge(r.pat_bg, COLOR_MASK);
                R_PAT_FG: r.pat_fg <= merge(r.pat_fg, COLOR_MASK);
                R_SRC_BG: r.src_bg <= merge(r.src_bg, COLOR_MASK);
                R_SRC_FG: r.src_fg <= merge(r.src_fg, COLOR_MASK);
                R_CMD: begin
                    r.cmd <= cmd_next;
                    launch <= !cmd_next[0];
                end
                R_RWH: r.rwh <= merge(r.rwh, XY_MASK);
                R_RSRC: r.rsrc <= merge(r.rsrc, XY_MASK);
                R_RDEST: begin
                    r.rdest <= merge(r.rdest, XY_MASK);
                    launch <= r.cmd[0];
                end
                R_LXEND: r.lxend <= merge(r.lxend, XY_MASK);
                R_LDX: r.ldx <= merge(r.ldx, '1);
                R_LXSTART: r.lxstart <= merge(r.lxstart, '1);
                R_LYSTART: r.lystart <= merge(r.lystart, 32'h0000_07FF);
                R_LYCNT: begin
                    r.lycnt <= merge(r.lycnt, 32'h8000_07FF);
                    launch <= r.cmd[0];
                end
                R_PRDX: r.prdx <= merge(r.prdx, '1);
                R_PRXSTART: r.prxstart <= merge(r.prxstart, '1);
                R_PLDX: r.pldx <= merge(r.pldx, '1);
                R_PLXSTART: r.plxstart <= merge(r.plxstart, '1);
                R_PYSTART: r.pystart <= merge(r.pystart, 32'h0000_07FF);
                R_PYCNT: begin
                    r.pycnt <= merge(r.pycnt, 32'h3000_07FF);
                    launch <= r.cmd[0];
                end
                R_Z_BASE: r.z_base <= merge(r.z_base, BASE_MASK);
                R_Z_STRIDE: r.z_stride <= merge(r.z_stride, 32'h0000_0FF8);
                R_TEX_BASE: r.tex_base <= merge(r.tex_base, BASE_MASK);
                R_TEX_BDR: r.tex_bdr <= merge(r.tex_bdr, COLOR_MASK);
                R_FOG: r.fog <= merge(r.fog, COLOR_MASK);
                R_COLOR0: r.color0 <= merge(r.color0, COLOR_MASK);
                R_COLOR1: r.color1 <= merge(r.color1, COLOR_MASK);
                R_L3D: begin
                    r.l3d[woff[5:2]] <= merge(r.l3d[woff[5:2]], l3d_mask(woff));
                    if (woff == 10'h17C) launch <= r.cmd[0];
                end
                R_TRI: begin
                    r.triangle[woff[6:2]] <= merge(r.triangle[woff[6:2]], tri_mask(woff));
                    if (woff == 10'h17C) launch <= r.cmd[0];
                end
                R_PATTERN: pattern[woff[7:2]] <= merge(pattern[woff[7:2]], '1);
                default: ;
            endcase
        end else if (engine_update)
            r <= engine_regs;
    end

    // ------------------------------------------------------------------ reads
    wire reg_id_t rid = decode(rd_addr);
    wire [9:0] roff = {rd_addr[9:2], 2'b00};
    always_comb begin
        case (rid)
            R_SRC_BASE: rd_data = r.src_base;
            R_DEST_BASE: rd_data = r.dest_base;
            R_CLIP_LR: rd_data = r.clip_lr;
            R_CLIP_TB: rd_data = r.clip_tb;
            R_STRIDE: rd_data = r.stride;
            R_MONO0: rd_data = r.mono0;
            R_MONO1: rd_data = r.mono1;
            R_PAT_BG: rd_data = r.pat_bg;
            R_PAT_FG: rd_data = r.pat_fg;
            R_SRC_BG: rd_data = r.src_bg;
            R_SRC_FG: rd_data = r.src_fg;
            R_CMD: rd_data = r.cmd;
            R_RWH: rd_data = r.rwh;
            R_RSRC: rd_data = r.rsrc;
            R_RDEST: rd_data = r.rdest;
            R_LXEND: rd_data = r.lxend;
            R_LDX: rd_data = r.ldx;
            R_LXSTART: rd_data = r.lxstart;
            R_LYSTART: rd_data = r.lystart;
            R_LYCNT: rd_data = r.lycnt;
            R_PRDX: rd_data = r.prdx;
            R_PRXSTART: rd_data = r.prxstart;
            R_PLDX: rd_data = r.pldx;
            R_PLXSTART: rd_data = r.plxstart;
            R_PYSTART: rd_data = r.pystart;
            R_PYCNT: rd_data = r.pycnt;
            R_Z_BASE: rd_data = r.z_base;
            R_Z_STRIDE: rd_data = r.z_stride;
            R_TEX_BASE: rd_data = r.tex_base;
            R_TEX_BDR: rd_data = r.tex_bdr;
            R_FOG: rd_data = r.fog;
            R_COLOR0: rd_data = r.color0;
            R_COLOR1: rd_data = r.color1;
            R_L3D: rd_data = r.l3d[roff[5:2]];
            R_TRI: rd_data = r.triangle[roff[6:2]];
            R_PATTERN: rd_data = pattern[roff[7:2]];
            default: rd_data = 32'hFFFF_FFFF;
        endcase
    end

    assign regs = r;
endmodule
