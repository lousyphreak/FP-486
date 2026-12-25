// S3 ViRGE/DX (86C375) top level.
//
// Host side: a PCI-target-like port. Each access names its space (memory, I/O
// or configuration), a dword address and byte enables. Writes are posted:
// host_ready accepts them into the right path. A read is accepted the same way
// and answered later with host_rvalid; no new access is accepted meanwhile.
// host_hit says, combinationally, whether the current address is claimed;
// unclaimed reads return all ones and unclaimed writes are dropped, as a PCI
// master abort would.
//
// The BIU follows databook Figure 15-1:
//   - command FIFO (8): VGA and extended register writes, streams, MPC and
//     LPB register writes, and linear-address writes to video memory;
//   - S3d FIFO (S3D_FIFO, 16 on the chip): S3d register writes and image
//     transfer data;
//   - status registers (MM8504, MM850C, DMA) and PCI configuration in the BIU,
//     reached at once.
// The command DMA (virge_cmd_dma) puts S3d writes from a ring in system memory
// into the S3d FIFO, between the CPU's.
// Reads bypass the FIFOs. VGA, extended, MMIO-register and memory reads wait
// until the command FIFO is empty (15.3); S3d register reads are answered at
// once and give working values while the engine runs.
//
// Every CPU access to video memory, through the VGA aperture (A0000h-BFFFFh
// as GR6 selects, or a fixed 64 KiB at A0000h when CR31 bit 3 is set) or the
// linear window, passes the VGA graphics controller (virge_vga_mem) at the
// head of the command FIFO, so it sees the register writes queued before it.
//
// The address decode uses the mapping registers (CR53, CR58-CR5A, CR31,
// CR6A, misc, SR09) as they are when the access is decoded, so any access
// waits until no register write is still queued ahead of it.
//
// Not built: the big-endian upper half of BAR0, which decodes as unclaimed.
module virge #(
    parameter int CLK_HZ = 100_000_000,
    parameter int IDLE_FLUSH = 16,
    parameter int OUTSTANDING = 64,
    // Entries of the S3d FIFO, a power of two from 16.
    parameter int S3D_FIFO = 4096,
    // The 4 MiB of the memory port that are video memory.
    parameter logic [27:22] VRAM_PAGE = 6'h3e,
    // The display can show the Voodoo's picture instead.
    parameter bit WITH_VOODOO = 0
) (
    input  wire clk, reset,
    // Host.
    input  wire host_valid,
    output logic host_ready,
    input  virge_pkg::space_t host_space,
    input  wire host_we,
    input  wire [31:2] host_addr,
    input  wire [3:0] host_sel,
    input  wire [31:0] host_wdata,
    output logic host_rvalid,
    output logic [31:0] host_rdata,
    output wire host_hit,
    output wire [7:0] crtc_start_high,
    // Video BIOS ROM, 32 KiB, one clock read latency.
    output logic rom_read,
    output logic [14:2] rom_addr,
    input  wire [31:0] rom_data,
    // Memory: 16-byte lines. Video memory is page VRAM_PAGE; the command DMA
    // reads system memory anywhere.
    output wire mem_cyc, mem_stb, mem_we,
    output wire [27:22] mem_page,
    output virge_pkg::line_t mem_addr,
    output wire [15:0] mem_sel,
    output wire [127:0] mem_wdata,
    input  wire mem_stall, mem_ack,
    input  wire [127:0] mem_rdata,
    // The command DMA's ring, see virge_cmd_dma.sv. ring_sync holds until
    // ring_synced.
    output wire [31:12] ring_base,
    output wire ring_large, ring_sync,
    input  wire ring_synced, ring_fault,
    output wire irq,
    output virge_pkg::ext_config_t config_out,
    // The reads of the display, in runs of up to 16 lines. The replies come in order.
    output wire display_request,
    input  wire display_ready,
    output virge_pkg::line_t display_line,
    output wire [4:0] display_count,
    input  wire display_reply,
    input  wire [127:0] display_data,
    output wire display_urgent,
    // The Voodoo's picture, see video_virge.sv
    output wire display_voodoo,            // display_line is an offset in the Voodoo's picture
    input  wire voodoo_on,
    input  wire [10:0] voodoo_width, voodoo_height,
    input  wire gamma_write,
    input  wire [5:0] gamma_address,
    input  wire [23:0] gamma_data,
    output wire voodoo_vblank,
    // The video mode only changes during display_restart. See display.sv.
    input  wire display_restart,
    input  hdmi_pkg::video_mode_t video_mode,
    input  display_pkg::filter_t filter,
    input  wire crt, crt_write,
    input  wire [4:0] crt_address,
    input  wire [15:0] crt_data,
    // At the HDMI pixel clock: raster position in, colour out.
    input  wire pixel_clk, pixel_reset,
    input  wire [12:0] cx,
    input  wire [11:0] cy,
    output wire [23:0] rgb,
    output wire underrun,
    // The vertical retrace follows HDMI's; with this set, modes faster than
    // HDMI keep their own rate (VGA's 70 Hz).
    input  wire emulate_refresh
);
    import virge_pkg::*;

    // ================================================================ decode
    typedef enum logic [3:0] {
        T_NONE, T_CONFIG, T_IO, T_LINEAR, T_VGA, T_IMAGE, T_S3D, T_VGA_ALIAS, T_MMIO_REG,
        T_STATUS, T_PCI_MIRROR, T_ROM, T_HOLE
    } target_t;

    ext_config_t cfg;
    vga_aperture_t aperture;
    wire linear_enable_850c;
    wire [5:0] size_mask = cfg.cr58[1:0] == 2'd0 ? 6'h00 : cfg.cr58[1:0] == 2'd1 ? 6'h0F :
                           cfg.cr58[1:0] == 2'd2 ? 6'h1F : 6'h3F;
    wire [15:0] linear_base = {cfg.cr59, cfg.cr5a} & ~{10'h0, size_mask};

    target_t target;
    // CPU address inside the memory window, its bank and window kind.
    logic [21:2] vram_addr;
    logic [5:0] vram_bank;
    wire [15:0] page = host_addr[31:16];
    wire [15:0] mmio_off = {host_addr[15:2], 2'b00};
    logic mmio;
    // The VGA aperture: GR6 bits 3-2 pick 128 KiB at A0000h, 64 KiB at
    // A0000h or 32 KiB at B0000h or B8000h; CR31 bit 3 (enhanced memory
    // mapping) fixes it at 64 KiB at A0000h.
    logic vga_hit;
    logic [16:2] vga_offset;
    always_comb begin
        vga_offset = {1'b0, host_addr[15:2]};
        if (cfg.cr31[3])
            vga_hit = page == 16'h000A;
        else case (aperture.window_select)
            2'd0: begin vga_hit = page == 16'h000A || page == 16'h000B; vga_offset = host_addr[16:2]; end
            2'd1: vga_hit = page == 16'h000A;
            2'd2: begin vga_hit = page == 16'h000B && !host_addr[15]; vga_offset[15] = 1'b0; end
            default: begin vga_hit = page == 16'h000B && host_addr[15]; vga_offset[15] = 1'b0; end
        endcase
    end

    always_comb begin
        mmio = 1'b0;
        target = T_NONE;
        vram_addr = host_addr[21:2];
        vram_bank = 6'h00;
        case (host_space)
            SPACE_CONFIG: target = T_CONFIG;
            SPACE_IO:
                if (cfg.pci_io && host_addr[31:16] == 16'h0 &&
                    (host_addr[15:4] == 12'h03C || host_addr[15:4] == 12'h03D ||
                     (host_addr[15:4] == 12'h03B && !cfg.misc[0])))
                    target = T_IO;
            default:
                if (cfg.pci_mem) begin
                    if (cfg.cr53[3] && page[15:10] == cfg.cr59[7:2] && page[9:0] == 10'h100)
                        mmio = 1'b1;
                    else if ((cfg.cr58[4] || linear_enable_850c) &&
                             (page & ~{10'h0, size_mask}) == linear_base) begin
                        target = T_LINEAR;
                        // The window size only sets the comparator; video
                        // memory sees address bits 21-0, except in a 64 KiB
                        // window, which takes the CPU bank (CR31 bit 0).
                        if (size_mask == 6'h00) begin
                            vram_addr = {6'h00, host_addr[15:2]};
                            vram_bank = cfg.cpu_bank;
                        end
                    end else if (cfg.cr53[4] && (cfg.cr53[5] ? page == 16'h000B && host_addr[15] :
                                                              page == 16'h000A))
                        mmio = 1'b1;
                    else if (aperture.ram_enable && vga_hit) begin
                        target = T_VGA;
                        vram_addr = {5'h00, vga_offset};
                        // The CPU bank moves the A0000h windows only; the
                        // 32 KiB windows at B0000h and B8000h stay put.
                        vram_bank = cfg.cr31[3] || !aperture.window_select[1] ? cfg.cpu_bank : 6'h00;
                    end else if (cfg.rom_enable && page == cfg.rom_base)
                        target = T_ROM;
                end
        endcase
        if (mmio) begin
            if (mmio_off < 16'h8000 || (mmio_off >= 16'hD000 && mmio_off < 16'hF000)) target = T_IMAGE;
            else if (mmio_off < 16'h8100) target = T_PCI_MIRROR;
            else if (mmio_off >= 16'h8180 && mmio_off < 16'h8300) target = T_MMIO_REG;
            else if (mmio_off >= 16'h83B0 && mmio_off < 16'h83E0) target = T_VGA_ALIAS;
            else if (mmio_off[15:8] == 8'h85) target = T_STATUS;
            else if (mmio_off >= 16'hA000 && mmio_off < 16'hC000) target = T_S3D;
            else if (mmio_off >= 16'hFF00 && mmio_off < 16'hFF60) target = T_MMIO_REG;
            else target = T_HOLE;
        end
    end
    assign host_hit = target != T_NONE;

    // ================================================================= FIFOs
    command_t cmd_in, cmd_head;
    logic cmd_push, cmd_pop;
    wire cmd_full, cmd_empty;
    wire [3:0] cmd_count;
    virge_fifo #(.WIDTH($bits(command_t)), .DEPTH(8)) command_fifo (
        .clk, .reset, .push(cmd_push), .push_data(cmd_in), .full(cmd_full),
        .pop(cmd_pop), .pop_data(cmd_head), .empty(cmd_empty), .count(cmd_count)
    );

    s3d_write_t s3d_in, s3d_head, dma_out;
    logic s3d_push, host_s3d_push;
    wire dma_out_valid, dma_out_ready, dma_busy, dma_done;
    wire s3d_pop, s3d_full, s3d_empty;
    localparam int S3D_CW = $clog2(S3D_FIFO+1);
    wire [S3D_CW-1:0] s3d_count;
    wire engine_reset;
    virge_queue #(.WIDTH($bits(s3d_write_t)), .DEPTH(S3D_FIFO)) s3d_fifo (
        .clk, .reset(reset || engine_reset), .push(s3d_push), .push_data(s3d_in), .full(s3d_full),
        .pop(s3d_pop), .pop_data(s3d_head), .empty(s3d_empty), .count(s3d_count)
    );

    // MM8504 can report 0-16 free slots. Drivers take 16 to mean that the FIFO
    // is empty, so a deeper one reports 15 at most while anything is in it.
    wire s3d_drained = s3d_count == 0;
    wire [S3D_CW-1:0] s3d_room = S3D_CW'(S3D_FIFO) - s3d_count;
    wire [4:0] s3d_free = s3d_drained ? 5'd16 : s3d_room > 15 ? 5'd15 : s3d_room[4:0];

    // Register writes queued in the command FIFO or being executed. Every
    // decode waits for them.
    logic [3:0] reg_pending;
    wire cmd_push_reg = cmd_push && cmd_in.kind != CMD_MEMORY;
    wire cmd_pop_reg = cmd_pop && cmd_head.kind != CMD_MEMORY;
    always_ff @(posedge clk) begin
        if (reset) reg_pending <= '0;
        else reg_pending <= reg_pending + 4'(cmd_push_reg) - 4'(cmd_pop_reg);
    end

    // ============================================ command FIFO consumer
    // Memory writes go to the CPU port; I/O writes are split into byte
    // writes in lane order; MMIO register writes take one clock.
    logic [3:0] lanes_done;
    wire [3:0] lanes_left = cmd_head.sel & ~lanes_done;
    logic [1:0] lane;
    always_comb begin
        lane = 2'd0;
        for (int i = 3; i >= 0; i--) if (lanes_left[i]) lane = 2'(i);
    end
    wire [3:0] lane_bit = 4'b0001 << lane;
    wire last_lane = (lanes_left & ~lane_bit) == 4'b0000;

    wire gc_wr_ready, gc_wr_idle;
    wire seq_io = !cmd_empty && cmd_head.kind == CMD_IO;
    wire seq_reg = !cmd_empty && cmd_head.kind == CMD_REGISTER;
    always_comb begin
        case (cmd_head.kind)
            CMD_MEMORY: cmd_pop = !cmd_empty && gc_wr_ready;
            CMD_IO: cmd_pop = !cmd_empty && (last_lane || lanes_left == 4'b0000);
            default: cmd_pop = !cmd_empty;
        endcase
    end
    always_ff @(posedge clk) begin
        if (reset || cmd_pop) lanes_done <= '0;
        else if (seq_io) lanes_done <= lanes_done | lane_bit;
    end

    // ===================================================== host requests
    typedef enum logic [2:0] {H_IDLE, H_WAIT, H_IO_READ, H_MEMORY_READ, H_ROM_READ, H_ROM_DATA, H_DONE} host_state_t;
    host_state_t state;
    target_t rd_target;
    logic [9:2] rd_host_addr;      // the port of a held I/O read
    logic [15:2] rd_offset;
    logic [21:2] rd_vram;
    logic [5:0] rd_bank;
    logic [3:0] rd_sel;
    logic [3:0] rd_lanes_done;
    logic [31:0] rd_data;

    // Accesses that need the command path drained, up to the CPU port.
    wire cmd_idle = cmd_empty && reg_pending == 0 && gc_wr_idle;
    wire decode_ready = reg_pending == 0;

    logic status_write, cfg_write_direct;
    always_comb begin
        host_ready = 1'b0;
        cmd_push = 1'b0;
        host_s3d_push = 1'b0;
        status_write = 1'b0;
        cfg_write_direct = 1'b0;
        cmd_in = '{kind: CMD_MEMORY, bank: vram_bank, addr: vram_addr,
                   sel: host_sel, data: host_wdata};
        s3d_in = host_valid ? '{image: target == T_IMAGE, reg_addr: host_addr[12:2], sel: host_sel, data: host_wdata} :
                              dma_out;
        if (state == H_IDLE && host_valid && decode_ready) begin
            if (!host_we)
                host_ready = 1'b1;
            else case (target)
                T_LINEAR, T_VGA: begin
                    host_ready = !cmd_full;
                    cmd_push = !cmd_full;
                end
                T_IO, T_VGA_ALIAS: begin
                    host_ready = !cmd_full;
                    cmd_push = !cmd_full;
                    cmd_in.kind = CMD_IO;
                    cmd_in.addr = {12'h0, host_addr[9:2]};
                end
                T_MMIO_REG: begin
                    host_ready = !cmd_full;
                    cmd_push = !cmd_full;
                    cmd_in.kind = CMD_REGISTER;
                    cmd_in.addr = {6'h0, host_addr[15:2]};
                end
                T_IMAGE, T_S3D: begin
                    host_ready = !s3d_full;
                    host_s3d_push = !s3d_full;
                end
                T_STATUS: begin
                    host_ready = 1'b1;
                    status_write = 1'b1;
                end
                T_CONFIG, T_PCI_MIRROR: begin
                    host_ready = cmd_idle;
                    cfg_write_direct = cmd_idle;
                end
                default: host_ready = 1'b1;   // ROM, holes, unclaimed: dropped
            endcase
        end
    end

    // The command DMA uses the clocks without a host access.
    assign dma_out_ready = !host_valid && !s3d_full;
    assign s3d_push = host_s3d_push || (dma_out_valid && dma_out_ready);

    // =============================================================== registers
    logic [9:0] io_port;
    logic [7:0] io_wdata;
    wire ext_io_hit, vga_io_hit;
    wire [7:0] ext_io_rdata, vga_io_rdata;
    wire io_write = seq_io && lanes_left != 4'b0000;
    wire io_read = state == H_IO_READ && !(&rd_lanes_done);
    // virge_regs answers the indices and the extended registers, the VGA
    // register file the rest; a byte neither answers reads FFh.
    wire io_hit = ext_io_hit || vga_io_hit;
    wire [7:0] io_rdata = ext_io_hit ? ext_io_rdata : vga_io_hit ? vga_io_rdata : 8'hFF;
    logic mmio_write;
    logic [15:2] mmio_addr;
    wire [31:0] mmio_rdata, cfg_rdata, status_rdata, s3d_rdata;
    logic [7:2] cfg_addr;
    wire [31:0] streams [32];

    // The lowest byte lane of a read not yet done.
    logic [1:0] read_lane;
    always_comb begin
        read_lane = 2'd0;
        for (int i = 3; i >= 0; i--) if (!rd_lanes_done[i]) read_lane = 2'(i);
    end

    always_comb begin
        io_port = {cmd_head.addr[9:2], lane};
        io_wdata = cmd_head.data[lane*8 +: 8];
        mmio_addr = cmd_head.addr[15:2];
        mmio_write = seq_reg;
        cfg_addr = host_addr[7:2];
        if (state == H_IO_READ)
            io_port = {rd_host_addr[9:2], read_lane};
        if (state == H_WAIT) begin
            mmio_addr = rd_offset;
            cfg_addr = rd_offset[7:2];
        end
    end

    virge_regs regs (
        .clk, .reset, .engine_reset,
        .io_write, .io_read,
        .io_port, .io_wdata,
        .io_hit(ext_io_hit), .io_rdata(ext_io_rdata),
        .mmio_write, .mmio_addr, .mmio_sel(cmd_head.sel), .mmio_wdata(cmd_head.data), .mmio_rdata,
        .cfg_write(cfg_write_direct), .cfg_addr, .cfg_sel(host_sel), .cfg_wdata(host_wdata), .cfg_rdata,
        .config_out(cfg), .streams
    );
    assign config_out = cfg;

    // ---------------------------------------------------- VGA registers
    wire [31:0] latches;
    wire [7:0] dac_index;
    wire [17:0] dac_color;
    vga_state_t vga_state;
    assign crtc_start_high = vga_state.crtc[12];
    wire vsync_event, vga_irq, double_clock, hdmi_vblank;
    virge_vga_regs #(.CLK_HZ(CLK_HZ)) vga_regs (
        .clk, .reset, .cfg, .io_write, .io_read, .io_port, .io_wdata,
        .io_hit(vga_io_hit), .io_rdata(vga_io_rdata), .latches, .aperture, .state(vga_state), .double_clock,
        .hdmi_vblank, .emulate_refresh,
        .vsync_event, .vga_irq, .pixel_clk, .pixel_index(dac_index), .pixel_color(dac_color)
    );

    // ------------------------------------------------------------- S3d side
    // The memory clients' ports, declared here for the S3d units.
    mem_request_t miu_req [CLIENTS];
    logic [CLIENTS-1:0] miu_req_valid;
    wire [CLIENTS-1:0] miu_req_ready, miu_rsp_valid, miu_write_done;
    wire [127:0] miu_rsp_data;
    wire busy_2d, busy_3d, regs_busy_3d, done_2d, done_3d;
    s3d_regs_t s3d_regs;
    wire [31:0] pattern [48];
    wire launch, data_valid;
    wire [31:0] engine_data;
    wire [3:0] engine_data_sel;
    wire engine_busy, engine_data_ready, engine_update, s3d_done_event;
    s3d_regs_t engine_regs;
    virge_s3d_regs s3d (
        .clk, .reset,
        .fifo_empty(s3d_empty), .fifo_head(s3d_head), .fifo_pop(s3d_pop),
        .rd_addr(host_addr[12:2]), .rd_data(s3d_rdata),
        .engine_busy, .regs_hold(busy_2d || regs_busy_3d), .engine_data_ready, .launch, .data_valid, .data(engine_data),
        .data_sel(engine_data_sel), .regs(s3d_regs), .pattern,
        .engine_update, .engine_regs
    );

    // The 2D and 3D units. CMD_SET bit 31 picks the one a launch starts.
    // The 3D unit takes the next command's registers while earlier ones
    // still draw; a 2D command launches only once both are idle, so they
    // share the S3d memory client: replies go to the 3D unit while it is
    // busy.
    wire s3d_ext_write;            // another client wrote memory (the 3D unit's caches)
    wire req_valid_2d, req_valid_3d;
    mem_request_t req_2d, req_3d;
    virge_s2d s2d (
        .clk, .reset, .engine_reset, .launch(launch && !s3d_regs.cmd[31]), .regs(s3d_regs), .pattern,
        .busy(busy_2d), .done_event(done_2d),
        .regs_update(engine_update), .regs_out(engine_regs),
        .data_valid, .data(engine_data), .data_sel(engine_data_sel), .data_ready(engine_data_ready),
        .req_valid(req_valid_2d), .req_ready(miu_req_ready[CLIENT_S3D] && !busy_3d),
        .req(req_2d), .rsp_valid(miu_rsp_valid[CLIENT_S3D] && !busy_3d), .rsp_data(miu_rsp_data),
        .write_done(miu_write_done[CLIENT_S3D] && !busy_3d)
    );
`ifdef NO_VIRGE_3D
    // Keep the shared FIFO and 2D registers. Retire a 3D launch without
    // requesting memory, so a following 2D command can still run.
    assign {busy_3d, regs_busy_3d, req_valid_3d, req_3d} = '0;
    assign done_3d = launch && s3d_regs.cmd[31];
`else
    virge_s3d s3d_unit (
        .clk, .reset, .engine_reset, .launch(launch && s3d_regs.cmd[31]), .regs(s3d_regs),
        .busy(busy_3d), .regs_busy(regs_busy_3d), .done_event(done_3d),
        .req_valid(req_valid_3d), .req_ready(miu_req_ready[CLIENT_S3D] && busy_3d), .req(req_3d),
        .rsp_valid(miu_rsp_valid[CLIENT_S3D] && busy_3d), .rsp_data(miu_rsp_data),
        .write_done(miu_write_done[CLIENT_S3D] && busy_3d), .ext_write(s3d_ext_write)
    );
`endif
    assign engine_busy = busy_2d || busy_3d;
    assign s3d_done_event = done_2d || done_3d;
    assign miu_req_valid[CLIENT_S3D] = busy_3d ? req_valid_3d : req_valid_2d;
    assign miu_req[CLIENT_S3D] = busy_3d ? req_3d : req_2d;

    // ---------------------------------------------------------------- status
    wire engine_hold;
    wire [7:2] status_addr = state == H_IDLE ? host_addr[7:2] : rd_offset[7:2];
    wire dma_register = status_addr[7:4] == 4'h9;          // MM8590-MM859C
    wire [31:0] biu_rdata, dma_rdata;
    assign status_rdata = dma_register ? dma_rdata : biu_rdata;
    wire s3d_empty_event = s3d_pop && s3d_count == 1 && !s3d_push;
    wire cmd_empty_event = cmd_pop && cmd_count == 4'd1 && !cmd_push;
    virge_status status_regs (
        .clk, .reset,
        .write(status_write), .addr(status_addr),
        .sel(host_sel), .wdata(host_wdata), .rdata(biu_rdata),
        .vsync_event, .s3d_done_event, .command_empty_event(cmd_empty_event),
        .s3d_empty_event, .command_dma_event(dma_done), .s3d_free, .command_free(4'd8 - cmd_count),
        .s3d_idle(s3d_drained && !engine_busy && !dma_busy), .int_enable(cfg.cr32[4]), .vga_irq, .irq,
        .engine_hold, .enhanced(), .linear_enable(linear_enable_850c)
    );
    assign engine_reset = engine_hold || cfg.cr66[1];

    // ========================================================== command DMA
    wire dma_req_valid, dma_req_ready, dma_rsp_valid;
    wire [31:4] dma_req_line;
    wire [4:0] dma_req_count;
    virge_cmd_dma command_dma (
        .clk, .reset,
        .write(status_write && dma_register), .addr(status_addr[3:2]), .sel(host_sel), .wdata(host_wdata),
        .rdata(dma_rdata), .master_enable(cfg.pci_master),
        .ring_base, .ring_large, .sync_req(ring_sync), .sync_ack(ring_synced), .sync_fault(ring_fault),
        .req_valid(dma_req_valid), .req_ready(dma_req_ready), .req_line(dma_req_line), .req_count(dma_req_count),
        .rsp_valid(dma_rsp_valid), .rsp_data(miu_rsp_data),
        .out_valid(dma_out_valid), .out(dma_out), .out_ready(dma_out_ready),
        .busy(dma_busy), .done_event(dma_done)
    );

    // ============================================================== memory
    wire snoop_valid;
    client_t snoop_client;
    line_t snoop_line;
    assign s3d_ext_write = snoop_valid && snoop_client != CLIENT_S3D;
    wire [7:0] timeouts [CLIENTS];
    assign timeouts[CLIENT_CPU] = cfg.misc_timeout[7:0];
    assign timeouts[CLIENT_S3D] = cfg.misc_timeout[15:8];

    // Graphics controller, then the CPU port.
    logic gc_rd_valid;
    wire gc_rd_done;
    wire [31:0] gc_rd_data;
    wire gc_out_valid, gc_out_ready, line_rd_valid, line_rd_done;
    line_t gc_out_line, line_rd_line;
    wire [15:0] gc_out_sel;
    wire [127:0] gc_out_data, line_rd_data;
    virge_vga_mem gc (
        .clk, .reset, .config_i(aperture),
        .wr_valid(!cmd_empty && cmd_head.kind == CMD_MEMORY), .wr_ready(gc_wr_ready),
        .wr_addr({cmd_head.addr, 2'b00}), .wr_bank(cmd_head.bank),
        .wr_sel(cmd_head.sel), .wr_data(cmd_head.data), .wr_idle(gc_wr_idle),
        .out_valid(gc_out_valid), .out_ready(gc_out_ready), .out_line(gc_out_line),
        .out_sel(gc_out_sel), .out_data(gc_out_data),
        .rd_valid(gc_rd_valid), .rd_addr({rd_vram, 2'b00}), .rd_bank,
        .rd_sel, .rd_done(gc_rd_done), .rd_data(gc_rd_data),
        .line_rd_valid, .line_rd_line, .line_rd_done, .line_rd_data, .latches
    );

    virge_cpu_port #(.IDLE_FLUSH(IDLE_FLUSH)) cpu_port (
        .clk, .reset,
        .wr_valid(gc_out_valid), .wr_ready(gc_out_ready),
        .wr_line(gc_out_line), .wr_line_sel(gc_out_sel), .wr_line_data(gc_out_data),
        .rd_valid(line_rd_valid), .rd_line(line_rd_line), .rd_done(line_rd_done), .rd_data(line_rd_data),
        .idle(),
        .req_valid(miu_req_valid[CLIENT_CPU]), .req_ready(miu_req_ready[CLIENT_CPU]), .req(miu_req[CLIENT_CPU]),
        .rsp_valid(miu_rsp_valid[CLIENT_CPU]), .rsp_data(miu_rsp_data), .write_done(miu_write_done[CLIENT_CPU]),
        .snoop_valid, .snoop_client, .snoop_line
    );

    // ================================================================ display
    // The streams timeout does not matter: the picture does not go through the MIU.
    virge_display #(.WITH_VOODOO(WITH_VOODOO)) scanout (
        .clk, .vga(vga_state), .cfg,
        .primary_control(streams[5'h00]), .primary_fb0(streams[5'h10]), .primary_fb1(streams[5'h11]),
        .primary_stride(streams[5'h12]), .buffer_control(streams[5'h13]), .primary_size(streams[5'h1D]),
        .retrace(vsync_event),
        // Every line write the MIU issues, whichever client made it.
        .font_write(mem_stb && mem_we && !mem_stall), .font_line(mem_addr), .font_sel(mem_sel),
        .font_data(mem_wdata),
        .request(display_request), .request_ready(display_ready), .request_address(display_line),
        .request_count(display_count), .reply(display_reply), .reply_data(display_data), .urgent(display_urgent),
        .mode(video_mode), .restart(display_restart), .filter, .crt, .crt_write, .crt_address, .crt_data,
        .vblank(hdmi_vblank), .pixel_clk, .pixel_reset, .cx, .cy, .pixel_index(dac_index), .pixel_color(dac_color), .rgb, .underrun,
        .double_clock, .read_voodoo(display_voodoo), .voodoo_on, .voodoo_width, .voodoo_height,
        .gamma_write, .gamma_address, .gamma_data, .voodoo_vblank
    );

    virge_miu #(.OUTSTANDING(OUTSTANDING), .VRAM_PAGE(VRAM_PAGE)) miu (
        .clk, .reset,
        .req_valid(miu_req_valid), .req_ready(miu_req_ready), .req(miu_req),
        .timeout(timeouts),
        .dma_valid(dma_req_valid), .dma_ready(dma_req_ready), .dma_line(dma_req_line[27:4]), .dma_count(dma_req_count),
        .dma_rsp_valid,
        .rsp_valid(miu_rsp_valid), .rsp_data(miu_rsp_data), .write_done(miu_write_done),
        .snoop_valid, .snoop_client, .snoop_line,
        .mem_cyc, .mem_stb, .mem_we, .mem_page, .mem_addr, .mem_sel, .mem_wdata, .mem_stall, .mem_ack, .mem_rdata
    );

    // ================================================================ reads
    always_ff @(posedge clk) begin
        host_rvalid <= 1'b0;
        rom_read <= 1'b0;
        gc_rd_valid <= 1'b0;
        if (reset) begin
            state <= H_IDLE;
        end else case (state)
            H_IDLE: if (host_valid && host_ready && !host_we) begin
                rd_target <= target;
                rd_host_addr <= host_addr[9:2];
                rd_offset <= host_addr[15:2];
                rd_vram <= vram_addr;
                rd_bank <= vram_bank;
                rd_sel <= host_sel;
                rd_lanes_done <= ~host_sel;
                rd_data <= 32'hFFFF_FFFF;
                case (target)
                    // Answered at once from the BIU or the S3d register file.
                    T_S3D: begin rd_data <= s3d_rdata; state <= H_DONE; end
                    T_STATUS: begin rd_data <= status_rdata; state <= H_DONE; end
                    T_ROM: begin
                        rom_read <= 1'b1;
                        rom_addr <= host_addr[14:2];
                        state <= H_ROM_READ;
                    end
                    T_CONFIG, T_PCI_MIRROR, T_IO, T_VGA_ALIAS, T_MMIO_REG, T_LINEAR, T_VGA: state <= H_WAIT;
                    default: state <= H_DONE;
                endcase
            end
            // Wait for the command FIFO to drain, then read.
            H_WAIT: if (cmd_idle) case (rd_target)
                T_CONFIG, T_PCI_MIRROR: begin rd_data <= cfg_rdata; state <= H_DONE; end
                T_MMIO_REG: begin rd_data <= mmio_rdata; state <= H_DONE; end
                T_LINEAR, T_VGA: begin gc_rd_valid <= 1'b1; state <= H_MEMORY_READ; end
                default: state <= H_IO_READ;
            endcase
            // One byte lane per clock, lowest first. Bytes no register
            // answers read as FFh.
            H_IO_READ: begin
                if (&rd_lanes_done)
                    state <= H_DONE;
                else begin
                    rd_lanes_done[read_lane] <= 1'b1;
                    rd_data[read_lane*8 +: 8] <= io_hit ? io_rdata : 8'hFF;
                    if ((rd_lanes_done | (4'b0001 << read_lane)) == 4'b1111) state <= H_DONE;
                end
            end
            H_MEMORY_READ: if (gc_rd_done) begin rd_data <= gc_rd_data; state <= H_DONE; end
            // The ROM sees the address one clock after rom_read and answers
            // the clock after that.
            H_ROM_READ: state <= H_ROM_DATA;
            H_ROM_DATA: begin rd_data <= rom_data; state <= H_DONE; end
            H_DONE: begin
                host_rvalid <= 1'b1;
                state <= H_IDLE;
            end
            default: state <= H_IDLE;
        endcase
    end
    assign host_rdata = rd_data;
endmodule
