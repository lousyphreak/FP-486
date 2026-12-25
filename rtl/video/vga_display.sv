// The board's own VGA with its VESA extension: the registers and the aperture,
// in front of the display core (display/display.sv).
module vga_display #(
    parameter int WB_HZ = 100_000_000,
    parameter bit COMBINE_WRITES = 1'b0
) (
    input  wire clk, clock_ready, cpu_reset,
    output wire [7:0] crtc_start_high,
    input  wire io_cyc, io_stb, io_we, io_timing_port, io_vesa_port,
    input  wire [5:2] io_addr,
    input  wire [3:0] io_sel,
    input  wire [31:0] io_wdata,
    output wire io_ack, io_stall,
    output wire [31:0] io_rdata,
    input  wire mem_cyc, mem_stb, mem_we, mem_linear, mem_lock,
    input  wire [22:2] mem_addr,
    input  wire [3:0] mem_sel,
    input  wire [31:0] mem_wdata,
    output wire mem_stall, mem_ack,
    output wire [31:0] mem_rdata,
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
    output logic [23:0] rgb,
    output wire underrun, frame_visible
);
    import memory_map_pkg::*;
    import vga_types::*;
    wire vblank;

    // Register accesses follow posted stores, including page flips and font setup.
    wire vram_writes_pending;
    wire register_stb = io_stb && !io_stall;
    assign io_stall = vram_writes_pending;
    logic legacy_refresh, timing_ack;
    wire timing_access = io_cyc && register_stb && io_timing_port;
    always_ff @(posedge clk) begin
        timing_ack <= !cpu_reset && timing_access;
        if (cpu_reset)
            legacy_refresh <= 1'b0;
        else if (timing_access && io_we && io_sel[0])
            legacy_refresh <= io_wdata[0];
    end

    wire registers_ack, vesa_ack;
    wire [31:0] registers_rdata, vesa_rdata;
    assign io_ack = timing_ack || registers_ack || vesa_ack;
    assign io_rdata = timing_ack ? {31'b0, legacy_refresh} : vesa_ack ? vesa_rdata : registers_rdata;

    vesa_config_t vesa;
    wire [6:0] vesa_bank;
    vesa_registers svga (
        .clk, .reset(cpu_reset), .cyc(io_cyc && io_vesa_port), .stb(register_stb), .we(io_we),
        .addr(io_addr[4:2]), .wdata(io_wdata[25:0]), .ack(vesa_ack), .rdata(vesa_rdata),
        .config_o(vesa), .bank(vesa_bank)
    );

    aperture_config_t aperture;
    display_config_t display;
    wire [7:0] pixel_index;
    wire [17:0] pixel_color;
    vga_registers #(.WB_HZ(WB_HZ)) registers (
        .clk, .reset(cpu_reset), .pixel_clk, .legacy_refresh(legacy_refresh && vesa.format == VESA_OFF), .hdmi_vblank(vblank),
        .cyc(io_cyc && !io_timing_port && !io_vesa_port), .stb(register_stb), .we(io_we), .addr(io_addr), .sel(io_sel),
        .wdata(io_wdata), .ack(registers_ack), .rdata(registers_rdata),
        .crtc_start_high, .aperture, .display, .pixel_index, .pixel_color
    );

    wire vram_we, vram_ack;
    wire [27:4] vram_addr;
    assign {ddr_we, ddr_addr, vram_ack} = {vram_we, vram_addr, ddr_ack};
    vga_memory #(.COMBINE_WRITES(COMBINE_WRITES)) aperture_bus (
        .clk, .reset(!clock_ready), .config_i(aperture),
        .vesa_active(vesa.format != VESA_OFF), .vesa_bank, .linear(mem_linear),
        .cyc(mem_cyc), .stb(mem_stb), .we(mem_we), .lock(mem_lock),
        .flush_writes(io_cyc), .addr(mem_addr), .sel(mem_sel),
        .wdata(mem_wdata), .ack(mem_ack), .stall(mem_stall), .rdata(mem_rdata), .writes_pending(vram_writes_pending),
        .vram_cyc(ddr_cyc), .vram_stb(ddr_stb), .vram_we, .vram_addr, .vram_sel(ddr_sel), .vram_wdata(ddr_wdata),
        .vram_stall(ddr_stall), .vram_ack, .vram_rdata(ddr_rdata)
    );

    // The registers as settings of the display. The legacy modes and VESA have
    // separate memory.
    display_pkg::settings_t next, settings;
    wire vesa_active = vesa.format != VESA_OFF;
    always_comb begin
        next = '0;
        next.enabled = display.enable_display;
        next.filter = filter;
        next.crt = crt;
        case (display.format)
            TEXT: next.format = display_pkg::TEXT;
            PLANAR: next.format = display_pkg::PLANAR;
            CGA: next.format = display_pkg::CGA;
            default: next.format = display_pkg::INDEXED;
        endcase
        // CR1 = 255 gives 0 here
        next.columns = {display.columns == 0, display.columns};
        case (display.format)
            TEXT: next.width = {next.columns[8:0], 3'b0} + (display.eight_dots ? 12'd0 : 12'(next.columns));
            INDEXED: next.width = {next.columns, 2'b0};
            default: next.width = {next.columns[8:0], 3'b0};
        endcase
        next.height = {display.height == 0, display.height};
        next.origin = {5'b0, display.origin, 2'b0} + 23'({display.byte_pan, 2'b0});
        next.pitch = {display.stride[13:0], 2'b0};
        next.wrap = 1'b1;
        next.double_scan = display.double_scan;
        next.last_scan = display.max_scan;
        next.first_scan = display.preset_scan;
        next.split_line = {1'b0, display.line_compare};
        next.split_unpanned = display.reset_split_pan;
        next.pan = display.pan;
        next.interleaved = display.cga_interlace;
        next.one_bit = display.cga_1bpp;
        next.eight_dots = display.eight_dots;
        next.line_graphics = display.line_graphics;
        next.blink = display.blink;
        next.font_a = display.font_a;
        next.font_b = display.font_b;
        next.cursor_on = !display.cursor_disable;
        next.cursor = display.cursor + 16'(display.cursor_skew);
        next.cursor_start = display.cursor_start;
        next.cursor_end = display.cursor_end;
        next.plane_enable = display.plane_enable;
        next.attribute_palette = display.attribute_palette;
        next.select_palette_high = display.select_palette_high;
        next.color_select = display.color_select;
        next.dac_mask = display.dac_mask;
        if (vesa_active) begin
            next.enabled = !vesa.blank && vesa.width != 0 && vesa.height != 0;
            next.format = vesa.format == VESA_INDEXED ? display_pkg::INDEXED :
                          vesa.format == VESA_RGB565 ? display_pkg::RGB565 : display_pkg::XRGB8888;
            next.square_pixels = vesa.width >= 1280;
            next.width = {1'b0, vesa.width};
            next.height = {1'b0, vesa.height};
            next.origin = vesa.origin;
            next.pitch = vesa.pitch;
            next.wrap = 1'b0;
            next.double_scan = 1'b0;
            next.last_scan = '0;
            next.first_scan = '0;
            next.split_line = '1;
            next.pan = '0;
        end
    end
    // The display takes its settings in the vertical blanking.
    logic read_vesa;
    always_ff @(posedge clk) begin
        settings <= next;
        if (vblank) read_vesa <= vesa_active;
    end

    wire display_request, display_ready;
    wire [22:4] display_block;
    wire [4:0] display_count;
    display_port display_reads (
        .clk, .reset(!clock_ready), .request(display_request), .request_ready(display_ready),
        .request_address(read_vesa ? {VESA_VRAM_BASE[27:23], display_block} : {VGA_VRAM_BASE[27:18], display_block[17:4]}),
        .request_count(display_count),
        .cyc(display_cyc), .stb(display_stb), .addr(display_addr), .stall(display_stall), .ack(display_ack)
    );
    wire [23:0] core_rgb;
    always_ff @(posedge pixel_clk) rgb <= core_rgb;
    display core (
        .clk, .restart(display_restart), .mode(video_mode), .settings, .view(), .vblank, .underrun,
        .request(display_request), .request_ready(display_ready), .request_address(display_block),
        .request_count(display_count), .reply(display_ack), .reply_data(display_rdata), .urgent(display_urgent),
        .font_write(vram_ack && vram_we && vram_addr[27:18] == VGA_VRAM_BASE[27:18]), .font_address(vram_addr[17:4]),
        .font_select({ddr_sel[14], ddr_sel[10], ddr_sel[6], ddr_sel[2]}),
        .font_data({ddr_wdata[112 +: 8], ddr_wdata[80 +: 8], ddr_wdata[48 +: 8], ddr_wdata[16 +: 8]}),
        .crt_write, .crt_address, .crt_data,
        .taken(), .read_voodoo(), .gamma_write(1'b0), .gamma_address('0), .gamma_data('0),
        .pixel_clk, .pixel_reset, .cx, .cy, .rgb(core_rgb), .frame(),
        .palette_index(pixel_index), .palette_color(pixel_color)
    );

    // For software: whether anything but black was on the last frame
    logic any_color, visible_frame;
    always_ff @(posedge pixel_clk) begin
        if (pixel_reset) begin
            any_color <= 1'b0;
            visible_frame <= 1'b0;
        end else if (cx == 0 && cy == 0) begin
            visible_frame <= any_color;
            any_color <= 1'b0;
        end else if (|rgb)
            any_color <= 1'b1;
    end
    display_sync visible_sync (.clk, .in(visible_frame), .out(frame_visible));
endmodule
