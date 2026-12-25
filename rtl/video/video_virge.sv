// The S3 ViRGE/DX (rtl/video/virge) as the board's display, in place of
// vga_display when the build selects it (qmtech_486 VIRGE).
//
// The board's buses reach the core's host port, one access at a time, as
// the 486 issues them:
//   - I/O: ports 3B0h-3DFh and 528h (wb_io_decode);
//   - memory: addresses outside the DDR3 map (wb_mem_decode). The core claims
//     the VGA aperture, the linear window and the MMIO windows as its
//     registers place them, wherever software moves BAR0; anything it does
//     not claim reads all ones and drops writes, as an unmapped address;
//   - configuration: PCI 00:02.0, forwarded by pci_config.
// Unlocked memory writes are posted on capture. Other writes wait for the
// core to take them, and reads wait for its response.
//
// The core's 4 MiB of video memory sit in DDR3 at VRAM_BASE, the board's
// device memory. Its command DMA reads the ring in system memory through the
// same port instead of the CPU bus; ring_guard keeps the ring up to date. Its video BIOS ROM is not connected: the BIOS is loaded
// from flash to C0000 like the board's other firmware, so the expansion ROM
// BAR finds no image.
//
// Port 528h is the board's, as in vga_display: bit 0 clear, the vertical
// retrace is HDMI's 60 Hz in every mode; set, modes faster than that keep
// their own rate (70 Hz in VGA's text and 320x200 modes). A reset clears it.
//
// With WITH_VOODOO, the HDMI output shows the Voodoo's picture while voodoo_on
// is set, as if its cable went through that card. The ViRGE goes on as usual,
// but nobody sees its picture. The switch and the size count from the next
// frame. A new voodoo_base (a multiple of 2 KiB) counts at once, from the next
// row on: outside voodoo_vblank, the picture tears there as on the card.
module video_virge #(
    parameter int WB_HZ = 100_000_000,
    parameter logic [27:22] VRAM_BASE = 6'h3e,
    parameter int S3D_FIFO = 4096,
    parameter bit WITH_VOODOO = 0
) (
    input  wire clk, clock_ready, cpu_reset,
    output wire [7:0] crtc_start_high,
    input  wire io_cyc, io_stb, io_we,
    input  wire [15:2] io_addr,
    input  wire [3:0] io_sel,
    input  wire [31:0] io_wdata,
    output logic io_ack,
    output wire io_stall,
    output wire [31:0] io_rdata,
    input  wire mem_cyc, mem_stb, mem_we, mem_lock,
    input  wire [31:2] mem_addr,
    input  wire [3:0] mem_sel,
    input  wire [31:0] mem_wdata,
    output wire mem_stall,
    output logic mem_ack,
    output wire [31:0] mem_rdata,
    // A configuration access, held until cfg_ack.
    input  wire cfg_req, cfg_we,
    input  wire [7:2] cfg_reg,
    input  wire [3:0] cfg_sel,
    input  wire [31:0] cfg_wdata,
    output logic cfg_ack,
    output wire [31:0] cfg_rdata,
    output wire irq,
    // The command DMA's ring in system memory, for ring_guard.
    output wire [31:12] ring_base,
    output wire ring_64k, ring_sync,
    input  wire ring_synced, ring_fault,
    output wire ddr_cyc, ddr_stb, ddr_we,
    output wire [27:4] ddr_addr,
    output wire [15:0] ddr_sel,
    output wire [127:0] ddr_wdata,
    input  wire ddr_stall, ddr_ack,
    input  wire [127:0] ddr_rdata,
    // The reads of the display
    output wire display_cyc, display_stb, display_urgent,
    output wire [27:4] display_addr,
    input  wire display_stall, display_ack,
    input  wire [127:0] display_rdata,
    // The raster of video_output
    input  wire pixel_clk, pixel_reset, display_restart,
    input  wire hdmi_pkg::video_mode_t video_mode,
    input  wire display_pkg::filter_t filter,
    input  wire crt, crt_write,
    input  wire [4:0] crt_address,
    input  wire [15:0] crt_data,
    input  wire [12:0] cx,
    input  wire [11:0] cy,
    output wire [23:0] rgb,
    output wire underrun,
    input  wire voodoo_on,
    input  wire [27:4] voodoo_base,
    input  wire [10:0] voodoo_width, voodoo_height,
    input  wire gamma_write,
    input  wire [5:0] gamma_address,
    input  wire [23:0] gamma_data,
    output wire voodoo_vblank           // No row is read until it ends
);
    import virge_pkg::*;

    // ============================================================ host port
    typedef enum logic [1:0] {IDLE, ISSUE, READ, ACK} state_t;
    typedef enum logic [1:0] {FROM_IO, FROM_MEMORY, FROM_CONFIG, POSTED_WRITE} source_t;
    state_t state;
    source_t source;
    space_t space;
    logic we;
    logic [31:2] addr;
    logic [3:0] sel;
    logic [31:0] wdata, rdata;
    wire host_ready, host_rvalid;
    wire [31:0] host_rdata;
    logic emulate_refresh;
    wire timing_port = {io_addr, 2'b00} == 16'h0528;

    wire take_config = cfg_req;
    wire take_io = !take_config && io_cyc && io_stb;
    wire take_memory = !take_config && !take_io && mem_cyc && mem_stb;
    wire post_write = take_memory && mem_we && !mem_lock;
    assign io_stall = state != IDLE || take_config;
    assign mem_stall = state != IDLE || take_config || take_io;
    assign io_rdata = rdata;
    assign mem_rdata = rdata;
    assign cfg_rdata = rdata;

    always_ff @(posedge clk) begin
        io_ack <= 1'b0;
        mem_ack <= 1'b0;
        cfg_ack <= 1'b0;
        if (cpu_reset) begin
            state <= IDLE;
            emulate_refresh <= 1'b0;
        end else case (state)
            IDLE: begin
                if (take_config) begin
                    source <= FROM_CONFIG;
                    space <= SPACE_CONFIG;
                    {we, addr, sel, wdata} <= {cfg_we, 24'h0, cfg_reg, cfg_sel, cfg_wdata};
                end else if (take_io) begin
                    source <= FROM_IO;
                    space <= SPACE_IO;
                    {we, addr, sel, wdata} <= {io_we, 16'h0, io_addr, io_sel, io_wdata};
                end else begin
                    // ISSUE holds the captured request and stalls later video
                    // accesses while the bridge is free to start a RAM read.
                    source <= post_write ? POSTED_WRITE : FROM_MEMORY;
                    mem_ack <= post_write;
                    space <= SPACE_MEMORY;
                    {we, addr, sel, wdata} <= {mem_we, mem_addr, mem_sel, mem_wdata};
                end
                if (take_io && timing_port) begin
                    if (io_we && io_sel[0]) emulate_refresh <= io_wdata[0];
                    rdata <= {31'b0, emulate_refresh};
                    state <= ACK;
                end else if (take_config || take_io || take_memory)
                    state <= ISSUE;
            end
            ISSUE: if (host_ready) state <= source == POSTED_WRITE ? IDLE : we ? ACK : READ;
            READ: if (host_rvalid) begin
                rdata <= host_rdata;
                state <= ACK;
            end
            default: begin
                io_ack <= source == FROM_IO;
                mem_ack <= source == FROM_MEMORY;
                cfg_ack <= source == FROM_CONFIG;
                state <= IDLE;
            end
        endcase
    end

    // ================================================================= core
    virge_pkg::line_t display_line;
    wire display_request, display_ready, display_voodoo;
    // Both bases are multiples of 2 KiB, 128 lines of 16 bytes.
    wire [27:11] display_base = WITH_VOODOO && display_voodoo ? voodoo_base[27:11] : {VRAM_BASE, 11'b0};
    wire [27:11] display_row = display_base + 17'(display_line[17:7]);
    wire [4:0] display_count;
    display_port display_reads (
        .clk, .reset(!clock_ready), .request(display_request), .request_ready(display_ready),
        .request_address({display_row, display_line[6:0]}), .request_count(display_count),
        .cyc(display_cyc), .stb(display_stb), .addr(display_addr), .stall(display_stall), .ack(display_ack)
    );
    virge #(.CLK_HZ(WB_HZ), .S3D_FIFO(S3D_FIFO), .VRAM_PAGE(VRAM_BASE), .WITH_VOODOO(WITH_VOODOO)) core (
        .clk, .reset(cpu_reset),
        .host_valid(state == ISSUE), .host_ready, .host_space(space), .host_we(we), .host_addr(addr),
        .host_sel(sel), .host_wdata(wdata), .host_rvalid, .host_rdata, .host_hit(),
        .rom_read(), .rom_addr(), .rom_data(32'hffff_ffff),
        .mem_cyc(ddr_cyc), .mem_stb(ddr_stb), .mem_we(ddr_we), .mem_page(ddr_addr[27:22]), .mem_addr(ddr_addr[21:4]), .mem_sel(ddr_sel),
        .mem_wdata(ddr_wdata), .mem_stall(ddr_stall), .mem_ack(ddr_ack), .mem_rdata(ddr_rdata),
        .ring_base, .ring_large(ring_64k), .ring_sync, .ring_synced, .ring_fault, .crtc_start_high, .irq, .config_out(),
        .display_request, .display_ready, .display_line, .display_count, .display_reply(display_ack),
        .display_data(display_rdata), .display_urgent, .display_voodoo, .voodoo_on, .voodoo_width, .voodoo_height,
        .gamma_write, .gamma_address, .gamma_data, .voodoo_vblank, .display_restart, .video_mode,
        .filter, .crt, .crt_write, .crt_address, .crt_data,
        .pixel_clk, .pixel_reset, .cx, .cy, .rgb, .underrun, .emulate_refresh
    );
endmodule
