module qmtech_486 #(
    parameter int WB_HZ = 100_000_000,
    parameter int CPU_DIV = 3,
    parameter int MMCM_INPUT_DIV = 1,
    parameter int MMCM_FEEDBACK_EIGHTHS = 32,
    parameter int MMCM_OUTPUT_DIV = 8,
    parameter bit REGISTER_CPU_INPUTS = 1'b0,
    parameter bit CPU_HALF_SHIFT = 1'b0,
    parameter int WRITE_PHASE = 0,
    parameter int REPLY_PHASE = 1,
    parameter bit FAST_KEN = 1'b1,
    parameter bit KEN_EXTRA_CYCLE = 1'b1,
    parameter int DDR3_PERIOD_PS = 2500,
    parameter int RAM_CACHE_LINES = 16384,
    parameter int RAM_CACHE_WAYS = 2,
    parameter bit RAM_COMBINE_WRITES = 1'b1,
    parameter bit HDMI_INVERT = 1'b0,
    // The display: the board's VGA with its VESA extension (0), or the S3
    // ViRGE/DX with its 2D and 3D engine (1, rtl/video/virge). The video BIOS
    // in the flash's firmware area must match: SeaVGABIOS or an S3 BIOS.
    parameter bit VIRGE = 1'b0
) (
    input  wire        clk50,
    output wire [2:0]  hdmi_p, hdmi_n,
    output wire        hdmi_clk_p, hdmi_clk_n,
    output wire        pico_sck, pico_cs_n,
    inout  wire [3:0]  pico_data,
    output wire        sd_clk,
    inout  wire        sd_cmd, sd_dat0,
    output wire        flash_cs_n, flash_mosi,
    input  wire        flash_miso,
    output wire [1:0]  led_n,
    output wire        cpu_clk,
    inout  wire [31:2] cpu_addr,
    input  wire [3:0]  cpu_be_n,
    inout  wire [31:0] cpu_data,
    input  wire        cpu_ads_n, cpu_mem, cpu_dc, cpu_write, cpu_blast_n, cpu_lock_n, cpu_cache_n, cpu_hlda,
    input  wire        cpu_hitm_n,
    output wire        cpu_rdy_n, cpu_brdy_n, cpu_reset, cpu_ken_n,
    output wire        cpu_intr, cpu_hold, cpu_ignne_n,
    output logic       cpu_a20m_n = 1'b1,
    output wire        cpu_eads_n, cpu_flush_n, cpu_inv,
    output wire        cpu_wb_wt,
    output wire        ddr3_ck_p, ddr3_ck_n,
    output wire        ddr3_reset_n, ddr3_cke, ddr3_odt,
    output wire        ddr3_ras_n, ddr3_cas_n, ddr3_we_n,
    output wire [13:0] ddr3_addr,
    output wire [2:0]  ddr3_ba,
    output wire [1:0]  ddr3_dm,
    inout  wire [1:0]  ddr3_dqs_p, ddr3_dqs_n,
    inout  wire [15:0] ddr3_dq
);
    import memory_map_pkg::*;
    localparam bit DDR3_ENABLED = DDR3_PERIOD_PS != 0;
    if (!DDR3_ENABLED) begin : ddr3_check
        $error("qmtech_486: the BIOS and VGA BIOS run from DDR3");
    end
    // Posting is useful when the normal Wishbone reply misses the two-clock slot.
    localparam bit POST_MEMORY_WRITES = RAM_COMBINE_WRITES && !CPU_HALF_SHIFT && !REGISTER_CPU_INPUTS &&
                                        (WRITE_PHASE == 0 || WRITE_PHASE >= REPLY_PHASE);

    wire wb_clk, ddr_clk, ref_clk, clock_ready, kbd_restart, shadow_busy, pico_boot_wait;
    wire latch_cpu_inputs, sample_address, sample_write, launch_reply, complete_reply;
    qmtech_clocks #(
        .WB_HZ(WB_HZ), .CPU_DIV(CPU_DIV), .MMCM_INPUT_DIV(MMCM_INPUT_DIV),
        .MMCM_FEEDBACK_EIGHTHS(MMCM_FEEDBACK_EIGHTHS), .MMCM_OUTPUT_DIV(MMCM_OUTPUT_DIV),
        .DDR3_ENABLED(DDR3_ENABLED), .REGISTER_CPU_INPUTS(REGISTER_CPU_INPUTS),
        .CPU_HALF_SHIFT(CPU_HALF_SHIFT),
        .WRITE_PHASE(WRITE_PHASE), .REPLY_PHASE(REPLY_PHASE)
    ) clocks (
        .clk50, .restart_cpu(kbd_restart), .hold_reset(shadow_busy || pico_boot_wait),
        .wb_clk, .ddr_clk, .ref_clk, .clock_ready, .cpu_clk, .cpu_reset,
        .latch_cpu_inputs, .sample_address, .sample_write, .launch_reply, .complete_reply
    );

    // CPU pin wiring and the two Wishbone master ports.
    assign {cpu_flush_n, cpu_ignne_n} = '1;
    wire cpu_data_oe, cpu_addr_oe;
    wire [31:0] cpu_data_out;
    wire [31:4] cpu_snoop_addr;
    assign cpu_data = cpu_data_oe ? cpu_data_out : 32'bz;
    assign cpu_addr[31:4] = cpu_addr_oe ? cpu_snoop_addr : 28'bz;

    wire [31:2] pin_addr;
    wire [3:0] pin_be_n;
    wire [31:0] pin_data;
    wire pin_ads_n, pin_mem, pin_dc, pin_write, pin_blast_n, pin_lock_n, pin_cache_n, pin_hlda, pin_hitm_n;
    wire pin_update = REGISTER_CPU_INPUTS ? launch_reply : complete_reply;
    wire beat_burst;
    // At 40 MHz the input flops capture the old bus value at the CPU edge.
    // The bridge then has a full fabric tick for request decode.
    if (REGISTER_CPU_INPUTS) begin : latch_bus
        (* IOB = "TRUE" *) logic [74:0] pins;
        always_ff @(posedge wb_clk)
            if (latch_cpu_inputs)
                pins <= {cpu_addr, cpu_be_n, cpu_data, cpu_ads_n, cpu_mem, cpu_dc,
                         cpu_write, cpu_blast_n, cpu_lock_n, cpu_cache_n, cpu_hlda, cpu_hitm_n};
        assign {pin_addr, pin_be_n, pin_data, pin_ads_n, pin_mem, pin_dc,
                pin_write, pin_blast_n, pin_lock_n, pin_cache_n, pin_hlda, pin_hitm_n} = pins;
    end else begin : direct_bus
        assign {pin_addr, pin_be_n, pin_data, pin_ads_n, pin_mem, pin_dc,
                pin_write, pin_blast_n, pin_lock_n, pin_cache_n, pin_hlda, pin_hitm_n} =
               {cpu_addr, cpu_be_n, cpu_data, cpu_ads_n, cpu_mem, cpu_dc,
                 cpu_write, cpu_blast_n, cpu_lock_n, cpu_cache_n, cpu_hlda, cpu_hitm_n};
    end

    wire mem_cyc, mem_stb, mem_lock, mem_we, mem_addr_stable, mem_ack, mem_stall;
    wire [31:2] mem_addr;
    wire [3:0] mem_sel;
    wire [31:0] mem_wdata, mem_rdata;
    wire bridge_io_stb, bridge_io_we;
    wire [15:2] bridge_io_addr;
    wire [3:0] bridge_io_sel;
    wire [31:0] bridge_io_wdata;
    logic io_stb = 1'b0, io_waiting = 1'b0, io_we;
    logic [15:2] io_addr;
    logic [3:0] io_sel;
    logic [31:0] io_wdata;
    wire io_cyc = io_stb || io_waiting;
    wire io_ack, io_stall;
    wire [31:0] io_rdata;
    wire cycle_start, beat_done, cycle_done;
    wire read_wait_slot, read_reply_held, post_wait_slot;
    wire inta_start, inta_first, inta_second, irq_pending;
    wire [7:0] irq_vector;
    wire a20_enabled;
    // The CPU applies the mask before looking up an address in L1.
    always_ff @(posedge wb_clk)
        if (pin_update)
            cpu_a20m_n <= a20_enabled;

    wire cpu_addr_in_memory = memory_address(pin_addr, DDR3_ENABLED);
    wire cpu_addr_in_video = DDR3_ENABLED && (VIRGE ? !cpu_addr_in_memory :
                                              vga_address(pin_addr) || vesa_linear_address(pin_addr));

    wire dma_snoop_req, dma_snoop_grant;
    wire dma_we;
    // The DMA controllers and the IDE bus master move whole 16-byte lines.
    wire [31:4] dma_mem_addr;
    cpu486_wishbone #(.REGISTER_CPU_INPUTS(REGISTER_CPU_INPUTS), .FAST_KEN(FAST_KEN), .KEN_EXTRA_CYCLE(KEN_EXTRA_CYCLE)) bridge (
        .clk(wb_clk), .reset(cpu_reset), .memory_reset(!clock_ready),
        .sample_address, .sample_write, .launch_reply, .complete_reply,
        .pin_update, .cpu_ads_n(pin_ads_n), .cpu_mem(pin_mem), .cpu_dc(pin_dc),
        .cpu_write(pin_write), .cpu_blast_n(pin_blast_n), .cpu_lock_n(pin_lock_n),
        .cpu_cache_n(pin_cache_n), .cpu_addr(pin_addr), .cpu_be_n(pin_be_n), .cpu_data_in(pin_data),
        .force_read_burst(boot_address(pin_addr)),
        // The 486 caches the BIOS at F0000 only, not through its reset alias.
        .memory_cacheable(cpu_addr_in_memory && !boot_alias(pin_addr)),
        .memory_writeback(cpu_addr_in_memory),
        .post_memory_write(POST_MEMORY_WRITES && pin_mem && (cpu_addr_in_memory || cpu_addr_in_video)),
        .cpu_rdy_n, .cpu_brdy_n, .cpu_ken_n, .cpu_wb_wt, .cpu_data_oe, .cpu_data_out,
        .cpu_hlda(pin_hlda), .cpu_hold, .cpu_eads_n, .cpu_inv, .cpu_addr_oe, .cpu_snoop_addr,
        .cpu_hitm_n(pin_hitm_n), .dma_snoop_req, .dma_snoop_write(dma_we),
        .dma_snoop_addr(dma_mem_addr), .dma_snoop_grant,
        .irq(irq_pending), .irq_vector, .cpu_intr, .inta_start, .inta_first, .inta_second,
        .mem_cyc, .mem_stb, .mem_lock, .mem_we, .mem_addr_stable, .mem_addr, .mem_sel, .mem_wdata, .mem_rdata,
        .mem_stall, .mem_ack,
        .io_cyc(), .io_stb(bridge_io_stb), .io_we(bridge_io_we), .io_addr(bridge_io_addr),
        .io_sel(bridge_io_sel), .io_wdata(bridge_io_wdata), .io_rdata, .io_stall(io_stb || io_waiting), .io_ack,
        .trace_hold(1'b0),
        .cycle_start, .cycle_pending(), .beat_done, .cycle_done, .lock_released(),
        .beat_burst, .read_wait_slot, .read_reply_held, .post_wait_slot
    );

    // I/O requests reach the devices one fabric clock after the bridge issues
    // them, from registers, so the 486 pins stay off the device decode. The
    // bridge waits for each I/O acknowledge, so one held request suffices.
    // The port decode registers alongside the request.
    wire io_load = bridge_io_stb && !io_stb && !io_waiting;
    always_ff @(posedge wb_clk) begin
        if (cpu_reset) begin
            io_stb <= 1'b0;
            io_waiting <= 1'b0;
        end else if (io_stb) begin
            if (!io_stall) begin
                io_stb <= 1'b0;
                io_waiting <= !io_ack;
            end
        end else if (io_waiting) begin
            if (io_ack) io_waiting <= 1'b0;
        end else if (io_load) begin
            io_stb <= 1'b1;
            {io_we, io_addr, io_sel, io_wdata} <= {bridge_io_we, bridge_io_addr, bridge_io_sel, bridge_io_wdata};
        end
    end

    // Memory slaves.
    wire ram_cyc, ram_ack, ram_stall;
    wire [31:0] ram_rdata;
    wire ram_slave_cyc, ram_slave_stb, ram_slave_we, ram_slave_lock, ram_slave_addr_stable, ram_slave_stall, ram_slave_ack;
    wire [27:2] ram_slave_addr;
    wire [3:0] ram_slave_sel;
    wire dma_req, dma_busy, dma_mem_ack;
    wire [31:0] ram_slave_wdata;
    wire [127:0] dma_mem_wdata, dma_mem_rdata;
    wire [15:0] dma_mem_sel;
    wire vga_mem_cyc, vga_mem_ack, vga_mem_stall;
    wire [31:0] vga_mem_rdata;
    wire video_cyc, video_stb, video_we, video_stall, video_ack;
    wire [27:4] video_addr;
    wire [15:0] video_sel;
    wire [127:0] video_wdata, video_rdata;
    wire sc55_cyc, sc55_stb, sc55_we, sc55_stall, sc55_ack;
    wire [27:4] sc55_addr;
    wire [15:0] sc55_sel;
    wire [127:0] sc55_wdata, sc55_rdata;
    wire ddr_stb, ddr_offer, ddr_we, ddr_stall, ddr_ack, ddr_full_write;
    wire [1:0] ddr_id, ddr_ack_id;
    wire perf_hit, perf_fill, perf_read_drain, perf_write_drain;
    wb_mem_decode #(.DDR3_ENABLED(DDR3_ENABLED), .VIRGE(VIRGE)) memory_bus (
        .clk(wb_clk), .reset(cpu_reset), .cyc(mem_cyc), .stb(mem_stb), .we(mem_we), .addr(mem_addr[31:16]),
        .ram_cyc, .ram_ack, .ram_stall, .ram_rdata,
        .vga_cyc(vga_mem_cyc), .vga_ack(vga_mem_ack), .vga_stall(vga_mem_stall), .vga_rdata(vga_mem_rdata),
        .ack(mem_ack), .stall(mem_stall), .rdata(mem_rdata)
    );

    // Every full CPU reset loads the BIOS, the VGA BIOS and any other piece
    // from the configuration flash into DDR3 and holds the CPU in reset until
    // the load completes. SRESET leaves memory alone. The flash's clock pin
    // belongs to configuration: the fabric reaches it through STARTUPE2 once
    // configuration has ended (EOS).
    wire shadow_stb, shadow_stall, shadow_ack, flash_sck, flash_eos;
    wire [27:2] shadow_addr;
    wire [31:0] shadow_wdata;
    logic [1:0] flash_ready_sync = '0;
    always_ff @(posedge wb_clk)
        flash_ready_sync <= {flash_ready_sync[0], flash_eos};
    STARTUPE2 #(.PROG_USR("FALSE")) startup (
        .CFGCLK(), .CFGMCLK(), .EOS(flash_eos), .PREQ(),
        .CLK(1'b0), .GSR(1'b0), .GTS(1'b0), .KEYCLEARB(1'b1), .PACK(1'b0),
        .USRCCLKO(flash_sck), .USRCCLKTS(1'b0), .USRDONEO(1'b1), .USRDONETS(1'b1)
    );
    flash_loader firmware (
        .clk(wb_clk), .reset(!clock_ready), .start(kbd_restart), .flash_ready(flash_ready_sync[1]),
        .busy(shadow_busy), .stb(shadow_stb), .addr(shadow_addr), .wdata(shadow_wdata),
        .stall(shadow_stall), .ack(shadow_ack),
        .flash_cs_n, .flash_sck, .flash_mosi, .flash_miso
    );

    wb_ram_arbiter #(.DDR3_ENABLED(DDR3_ENABLED)) ram_access (
        .clk(wb_clk), .reset(cpu_reset),
        .cpu_cyc(ram_cyc), .cpu_stb(mem_stb), .cpu_we(mem_we), .cpu_lock(mem_lock), .cpu_addr_stable(mem_addr_stable),
        .cpu_addr(memory_location(mem_addr)), .cpu_sel(mem_sel), .cpu_wdata(mem_wdata), .cpu_stall(ram_stall), .cpu_ack(ram_ack),
        .dma_req, .dma_we, .dma_addr(dma_mem_addr), .dma_wdata(dma_mem_wdata), .dma_sel(dma_mem_sel),
        .dma_snoop_req, .dma_snoop_grant, .dma_busy, .dma_ack(dma_mem_ack), .dma_rdata(dma_mem_rdata),
        .copy_active(shadow_busy), .copy_stb(shadow_stb), .copy_addr(shadow_addr), .copy_wdata(shadow_wdata),
        .copy_stall(shadow_stall), .copy_ack(shadow_ack),
        .ram_cyc(ram_slave_cyc), .ram_stb(ram_slave_stb), .ram_we(ram_slave_we), .ram_lock(ram_slave_lock),
        .ram_addr_stable(ram_slave_addr_stable),
        .ram_addr(ram_slave_addr), .ram_sel(ram_slave_sel), .ram_wdata(ram_slave_wdata), .ram_stall(ram_slave_stall),
        .ram_ack(ram_slave_ack), .ram_rdata
    );

    ddr3_ram #(
        .DDR3_PERIOD_PS(DDR3_PERIOD_PS), .RAM_CACHE_LINES(RAM_CACHE_LINES), .RAM_CACHE_WAYS(RAM_CACHE_WAYS),
        .RAM_COMBINE_WRITES(RAM_COMBINE_WRITES),
        .REGISTER_REPLY(REGISTER_CPU_INPUTS || (CPU_HALF_SHIFT && REPLY_PHASE == 1))
    ) ram (
        .wb_clk, .ddr_clk, .ref_clk, .clock_ready,
        .cyc(ram_slave_cyc), .stb(ram_slave_stb), .we(ram_slave_we), .lock(ram_slave_lock),
        .addr_stable(ram_slave_addr_stable),
        .addr(ram_slave_addr), .sel(ram_slave_sel), .wdata(ram_slave_wdata),
        .stall(ram_slave_stall), .ack(ram_slave_ack), .rdata(ram_rdata),
        .video_cyc, .video_stb, .video_we, .video_addr, .video_sel, .video_wdata,
        .video_stall, .video_ack, .video_rdata,
        .sc55_cyc, .sc55_stb, .sc55_we, .sc55_addr, .sc55_sel, .sc55_wdata,
        .sc55_stall, .sc55_ack, .sc55_rdata,
        .ddr_stb, .ddr_offer, .ddr_we, .ddr_stall, .ddr_ack, .ddr_full_write, .ddr_id, .ddr_ack_id,
        .perf_hit, .perf_fill, .perf_read_drain, .perf_write_drain,
        .ddr3_ck_p, .ddr3_ck_n, .ddr3_reset_n, .ddr3_cke, .ddr3_odt,
        .ddr3_ras_n, .ddr3_cas_n, .ddr3_we_n, .ddr3_addr, .ddr3_ba, .ddr3_dm,
        .ddr3_dqs_p, .ddr3_dqs_n, .ddr3_dq
    );

    // I/O slaves.
    wire com_cyc, com_baud_port, pic_cyc, pic_elcr_port, com_ack, pic_ack, com_irq;
    wire pit_cyc, pit_system_port, pit_ack, pit_irq, speaker;
    wire rtc_cyc, rtc_ack, rtc_irq;
    wire dma_cyc, dma_ack;
    wire [31:0] dma_rdata;
    logic [7:0] dma_dreq = '0;
    wire [7:0] dma_dack;
    wire [15:0] dma_read_data, dma_write_data;
    wire mixer_cyc, mixer_ack, sbcfg_cyc, sbcfg_ack, pcm_stereo;
    wire [31:0] mixer_rdata, sbcfg_rdata;
    wire opl_cyc, opl_ack;
    wire [31:0] opl_rdata;
    wire dsp_cyc, dsp_ack, dsp_irq, dsp_irq8, dsp_irq16;
    wire dsp_dreq8, dsp_dreq16;
    wire [7:0] dsp_dma8_wdata;
    wire [15:0] dsp_dma16_wdata;
    wire [31:0] dsp_rdata;
    wire [3:0] sb_card_type, sb_irq_select;
    wire [2:0] sb_dma8, sb_dma16;
    mixer_pkg::mixer_controls_t mixer_controls;
    // The keyboard's volume keys (media_keys).
    wire volume_up, volume_down, board_mute;
    wire mpu_cyc, mpu_ack, mpu_irq;
    wire [31:0] mpu_rdata;
    wire dsp_midi_valid, mpu_midi_valid, midi_ready, mpu_midi_ready, midi_byte_valid;
    wire [7:0] dsp_midi_data, mpu_midi_data, midi_byte;
    wire sc55_io_cyc, sc55_io_ack;
    wire [31:0] sc55_io_rdata;
    wire kbd_cyc, kbd_ack, kbd_irq, aux_irq, fast_a20_port;
    wire pico_cyc, pico_ack;
    wire [31:0] pico_rdata;
    wire sd_cyc, sd_ack;
    wire perf_cyc, perf_ack;
    wire [31:0] com_rdata, pic_rdata, pit_rdata, rtc_rdata, kbd_rdata, sd_rdata, perf_rdata;
    // The IDE drive's bus and its card transfers through the SD engine.
    wire ide_cyc, ide_ctrl_cyc, ide_ack, ide_irq, ide_req, ide_write, ide_accept, ide_done, ide_buf_we;
    wire ide_mount, ide_mount_slave, ide_slave, ide_busy, ide_invalidate;
    wire [31:0] ide_rdata, ide_lba, ide_buf_wdata, ide_buf_rdata, ide_sectors;
    wire [5:0] ide_count;
    wire [7:0] ide_error;
    wire [11:0] ide_buf_addr;
    // The PIIX3 IDE bus master between the drive and the DMA line port.
    wire ide_dmarq, ide_dma_to_drive, ide_dma_last_word, ide_dma_pending, ide_dma_stb, ide_dma_wide;
    wire ide_dma_abort, ide_dma_flushed, ide_dma_ack, ide_irq_event;
    wire [31:0] ide_dma_wdata;
    wire pci_cyc, pci_ack, bm_cyc, bm_ack, bm_io_enable, bm_master_enable;
    wire [31:0] pci_rdata, bm_rdata;
    wire cd_cyc, cd_ack, cd_irq, cd_req, cd_accept, cd_done, cd_buf_we, cd_mount;
    wire [1:0] cd_region;
    wire [31:0] cd_rdata, cd_lba, cd_buf_wdata, cd_sectors;
    wire [5:0] cd_count;
    wire [7:0] cd_error;
    wire [11:0] cd_buf_addr;
    // The CD-ROM drive's audio output: its registers, its card port and its
    // 44.1 kHz samples.
    wire cd_audio_we, audio_req, audio_accept, audio_done, audio_buf_we;
    wire [2:0] cd_audio_waddr, cd_audio_raddr;
    wire [31:0] cd_audio_wdata, cd_audio_rdata, audio_lba, audio_buf_wdata;
    wire [5:0] audio_count;
    wire [7:0] audio_error;
    wire [11:0] audio_buf_addr;
    wire cd_sample_valid;
    wire signed [15:0] cd_sample_left, cd_sample_right;
    wire [15:0] cd_sample_phase;
    wire cd_mem_req, cd_mem_we, cd_mem_ack, ide_mem_req, ide_mem_we, ide_mem_ack;
    wire [31:4] cd_mem_addr, ide_mem_addr;
    wire [127:0] cd_mem_wdata, ide_mem_wdata;
    wire [15:0] cd_mem_sel, ide_mem_sel;
    wire [15:4] bmiba;
    // The RTL8029 NIC (PCI 00:03.0) and its block, interrupt and link.
    wire nic_cyc, nic_ack, nic_irq, nic_io_enable;
    wire [31:0] nic_rdata;
    wire [15:5] nic_base;
    wire [7:0] nic_irq_route, video_irq_route;
    // PCI 00:02.0's configuration space, in the ViRGE.
    wire video_cfg_req, video_cfg_we, video_cfg_ack, video_irq;
    wire [7:2] video_cfg_reg;
    wire [3:0] video_cfg_sel;
    wire [31:0] video_cfg_wdata, video_cfg_rdata;
    wire isa_mem_req, isa_mem_we, isa_mem_ack, bm_mem_req, bm_mem_we, bm_mem_ack;
    wire [23:4] isa_mem_addr;
    wire [31:4] bm_mem_addr;
    wire [127:0] isa_mem_wdata, bm_mem_wdata;
    wire [15:0] isa_mem_sel, bm_mem_sel;
    wire fdc_cyc, fdc_ack, fdc_irq, fdc_dreq, fdc_req, fdc_write, fdc_accept, fdc_done, fdc_buf_we, fdc_mount;
    wire [31:0] fdc_rdata, fdc_lba, fdc_buf_wdata, fdc_buf_rdata, fdc_sectors;
    wire [7:0] fdc_error, fdc_dma_wdata, dma_terminal;
    wire [11:0] fdc_buf_addr;
    wire card_active, fdc_read_only;
    wire [7:0] fdc_dor;
    wire vga_io_cyc, vga_io_ack, vga_io_stall, vga_underrun, vga_frame_visible, vga_timing_port, vesa_port;
    wire [31:0] vga_io_rdata;
    wb_io_decode #(.VGA_ENABLED(DDR3_ENABLED), .VIRGE(VIRGE)) io_bus (
        .clk(wb_clk), .reset(cpu_reset), .cyc(io_cyc), .stb(io_stb),
        .load(io_load), .load_addr(bridge_io_addr), .load_sel(bridge_io_sel), .bmiba, .bm_io_enable,
        .nic_base, .nic_io_enable, .nic_cyc, .nic_ack, .nic_rdata,
        .com_cyc, .com_baud_port, .pic_cyc, .pic_elcr_port, .pit_cyc, .pit_system_port, .rtc_cyc,
        .kbd_cyc, .fast_a20_port, .sd_cyc, .perf_cyc,
        .com_ack, .pic_ack, .pit_ack, .rtc_ack, .kbd_ack, .sd_ack, .perf_ack,
        .com_rdata, .pic_rdata, .pit_rdata, .rtc_rdata, .kbd_rdata, .sd_rdata, .perf_rdata,
        .vga_cyc(vga_io_cyc), .vga_ack(vga_io_ack), .vga_rdata(vga_io_rdata),
        .vga_stall(vga_io_stall), .vga_underrun, .vga_frame_visible,
        .vga_timing_port, .vesa_port,
        // The DMA controllers accept every strobe and acknowledge later.
        .dma_cyc, .dma_page_port(), .dma_ack, .dma_busy(1'b0), .dma_rdata,
        .mixer_cyc, .mixer_ack, .mixer_rdata,
        .opl_cyc, .opl_ack, .opl_rdata,
        .dsp_cyc, .dsp_ack, .dsp_rdata,
        .mpu_cyc, .mpu_ack, .mpu_rdata,
        .sc55_cyc(sc55_io_cyc), .sc55_ack(sc55_io_ack), .sc55_rdata(sc55_io_rdata),
        .sbcfg_cyc, .sbcfg_ack, .sbcfg_rdata,
        .pico_cyc, .pico_ack, .pico_rdata,
        .ide_cyc, .ide_ctrl_cyc, .ide_ack, .ide_rdata, .fdc_cyc, .fdc_ack, .fdc_rdata,
        .pci_cyc, .pci_ack, .pci_rdata, .bm_cyc, .bm_ack, .bm_rdata,
        .cd_cyc, .cd_region, .cd_ack, .cd_rdata,
        .ack(io_ack), .stall(io_stall), .rdata(io_rdata)
    );

    // Sound Blaster 16 mixer (CT1745) and the card configuration at 52Ch:
    // card type (SB 2.0, SB Pro 2 or SB16), IRQ and DMA channels. The
    // configuration survives CPU resets.
    sb_mixer mixer (
        .clk(wb_clk), .reset(cpu_reset), .config_reset(!clock_ready),
        .cyc(mixer_cyc), .config_cyc(sbcfg_cyc), .stb(io_stb), .we(io_we), .sel(io_sel[1:0]),
        .wdata(io_wdata[15:0]),
        .ack(mixer_ack), .config_ack(sbcfg_ack), .rdata(mixer_rdata), .config_rdata(sbcfg_rdata),
        .irq8_pending(dsp_irq8), .irq16_pending(dsp_irq16), .mpu_irq, .volume_up, .volume_down,
        .card_type(sb_card_type), .irq_select(sb_irq_select), .dma8_channel(sb_dma8), .dma16_channel(sb_dma16),
        .controls(mixer_controls), .pcm_stereo
    );
    // The DSP's 8-bit and 16-bit requests go to the configured channels.
    // With both set to the same channel the DSP moves 16-bit samples as
    // byte pairs over the 8-bit channel and never raises dreq16.
    // The card's interrupt goes to the configured IRQ; 2 means IRQ 9 on the AT.
    wire [10:0] sb_irq = {dsp_irq && sb_irq_select == 4'd10, dsp_irq && sb_irq_select == 4'd2, 1'b0,
                          dsp_irq && sb_irq_select == 4'd7, 1'b0, dsp_irq && sb_irq_select == 4'd5, 5'b0};
    wire sb_dma16_separate = sb_dma16 != sb_dma8;
    // The requests are registered; the controllers ignore DREQ for a few
    // clocks after each DACK, which covers the clock this adds to its fall.
    always_ff @(posedge wb_clk)
        for (int channel = 0; channel < 8; channel++)
            dma_dreq[channel] <= (dsp_dreq8 && sb_dma8 == 3'(channel)) ||
                                 (dsp_dreq16 && sb_dma16_separate && sb_dma16 == 3'(channel)) ||
                                 (fdc_dreq && channel == 2);
    // The floppy controller has channel 2, unless the Sound Blaster is set to it.
    wire fdc_dack = dma_dack[2] && sb_dma8 != 3'd2 && !(sb_dma16_separate && sb_dma16 == 3'd2);
    wire dsp_dack8 = dma_dack[sb_dma8];
    wire dsp_dack16 = sb_dma16_separate && dma_dack[sb_dma16];
    // At most one DACK is high per clock, and the controller samples the
    // write data with it.
    assign dma_write_data = |dma_dack[7:5] ? dsp_dma16_wdata : fdc_dack ? {8'h00, fdc_dma_wdata} :
                            {8'h00, dsp_dma8_wdata};

    // General MIDI. The DSP's MIDI commands and the MPU-401 share one
    // 31,250-baud port, which paces the bytes to the SC-55. The board has no
    // MIDI connector.
    mpu401 #(.CLOCK_HZ(WB_HZ)) mpu (
        .clk(wb_clk), .reset(cpu_reset), .cyc(mpu_cyc), .stb(io_stb), .we(io_we),
        .sel(io_sel[1:0]), .wdata(io_wdata[15:0]), .ack(mpu_ack), .rdata(mpu_rdata), .irq(mpu_irq),
        .midi_valid(mpu_midi_valid), .midi_data(mpu_midi_data), .midi_ready(mpu_midi_ready)
    );
    midi_port #(.WB_HZ(WB_HZ)) midi (
        .clk(wb_clk), .reset(cpu_reset), .dsp_valid(dsp_midi_valid), .mpu_valid(mpu_midi_valid),
        .dsp_data(dsp_midi_data), .mpu_data(mpu_midi_data), .ready(midi_ready), .mpu_ready(mpu_midi_ready),
        .tx(), .byte_valid(midi_byte_valid), .byte_data(midi_byte)
    );

    if (DDR3_ENABLED) begin : video
        wire pixel_clk, pixel_reset, opl_clk, fm_valid;
        wire signed [15:0] fm_pcm [1:0];
        // The SC-55 or MT-32 family synth survives CPU resets. Its output
        // reaches the mixer's line input through the resampler.
        wire line_request, line_valid;
        wire signed [15:0] line_pcm [1:0];
`ifdef NO_SYNTH
        logic absent_ack;
        always_ff @(posedge wb_clk) absent_ack <= sc55_io_cyc && io_stb;
        assign sc55_io_ack = absent_ack;
        assign sc55_io_rdata = '1;
        assign {sc55_cyc, sc55_stb, sc55_we, sc55_addr, sc55_sel, sc55_wdata} = '0;
        assign {line_valid, line_pcm[0], line_pcm[1]} = '0;
`else
        wire synth_pcm_valid, synth_running, synth_la32;
        wire signed [15:0] synth_left, synth_right;
        wire [2:0] synth_model;
        wire [4:0] synth_slots;
        synth_host #(.CLOCK_HZ(WB_HZ)) synth (
            .clk(wb_clk), .reset(!clock_ready),
            .io_cyc(sc55_io_cyc), .io_stb, .io_we, .io_addr(io_addr[3:2]), .io_sel, .io_wdata,
            .io_ack(sc55_io_ack), .io_rdata(sc55_io_rdata),
            .midi_valid(midi_byte_valid), .midi_data(midi_byte),
            .ddr_cyc(sc55_cyc), .ddr_stb(sc55_stb), .ddr_we(sc55_we), .ddr_addr(sc55_addr),
            .ddr_sel(sc55_sel), .ddr_wdata(sc55_wdata), .ddr_stall(sc55_stall), .ddr_ack(sc55_ack),
            .ddr_rdata(sc55_rdata),
            .pcm_valid(synth_pcm_valid), .pcm_left(synth_left), .pcm_right(synth_right),
            .model(synth_model), .voice_slots(synth_slots), .la32(synth_la32), .running(synth_running)
        );
        synth_resampler resampler (
            .clk(wb_clk), .reset(!clock_ready), .active(synth_running), .gp4(synth_model != 0), .la32(synth_la32),
            .voice_slots(synth_slots), .in_valid(synth_pcm_valid), .in_left(synth_left), .in_right(synth_right),
            .request(line_request), .out_valid(line_valid), .out_left(line_pcm[0]), .out_right(line_pcm[1]),
            .slips()
        );
`endif
        // Sound Blaster DSP at 220h. Recording delivers silence: the board
        // has no analog input. Its frames reach the HDMI mix through the
        // resampler.
        wire dac_valid, dac_streaming, dac_muted, voice_request, voice_valid;
        wire signed [15:0] dac_left, dac_right;
        wire [15:0] dac_phase;
        wire signed [15:0] voice_pcm [1:0];
        sb_dsp #(.WB_HZ(WB_HZ)) dsp (
            .clk(wb_clk), .reset(cpu_reset), .cyc(dsp_cyc), .stb(io_stb), .we(io_we),
            .addr(io_addr[3:2]), .sel0(io_sel[0]), .sel2(io_sel[2]), .sel3(io_sel[3]),
            .wdata(io_wdata[7:0]), .reset_wdata(io_wdata[16]), .ack(dsp_ack), .rdata(dsp_rdata),
            .card_type(sb_card_type), .sbpro_stereo(pcm_stereo), .dma16_on_dma8(!sb_dma16_separate),
            .irq(dsp_irq), .irq8_pending(dsp_irq8), .irq16_pending(dsp_irq16),
            .dreq8(dsp_dreq8), .dack8(dsp_dack8), .dma8_rdata(dma_read_data[7:0]), .dma8_wdata(dsp_dma8_wdata),
            .dreq16(dsp_dreq16), .dack16(dsp_dack16), .dma16_rdata(dma_read_data), .dma16_wdata(dsp_dma16_wdata),
            .dac_valid, .dac_left, .dac_right, .dac_phase, .dac_streaming, .dac_muted,
            .midi_valid(dsp_midi_valid), .midi_data(dsp_midi_data), .midi_ready
        );
        sb_resampler voice_resampler (
            .clk(wb_clk), .reset(cpu_reset), .dac_valid, .dac_left, .dac_right, .dac_phase,
            .dac_streaming, .dac_muted, .request(voice_request), .out_valid(voice_valid),
            .out_left(voice_pcm[0]), .out_right(voice_pcm[1])
        );
        wire opl_legacy_alias = {io_addr, 2'b00} == 16'h0228;
        sbpro_fm #(.WB_HZ(WB_HZ)) fm (
            .clk(wb_clk), .reset(cpu_reset), .opl_clk, .pixel_clk,
            .cyc(opl_cyc), .stb(io_stb), .we(io_we),
            .sel(opl_legacy_alias ? {2'b00, io_sel[1:0]} : io_sel), .wdata(io_wdata),
            .ack(opl_ack), .rdata(opl_rdata), .sample_valid(fm_valid), .sample_pcm(fm_pcm)
        );

        // The CD-ROM drive's audio reaches the mixer's CD input through a
        // resampler of its own.
        wire cd_request, cd_valid;
        wire signed [15:0] cd_pcm [1:0];
        sb_resampler cd_resampler (
            .clk(wb_clk), .reset(cpu_reset), .dac_valid(cd_sample_valid), .dac_left(cd_sample_left),
            .dac_right(cd_sample_right), .dac_phase(cd_sample_phase), .dac_streaming(1'b1), .dac_muted(1'b0),
            .request(cd_request), .out_valid(cd_valid), .out_left(cd_pcm[0]), .out_right(cd_pcm[1])
        );

        // The HDMI audio path: the PC speaker, FM, voice, line and CD, mixed
        // at 48 kHz with the CT1745 controls.
        wire audio_clk;
        wire [15:0] audio_samples [1:0];
        hdmi_audio audio (
            .wb_clk, .speaker, .pixel_clk, .pixel_reset, .controls(mixer_controls), .board_mute,
            .fm_valid, .fm_pcm, .voice_request, .voice_valid, .voice_pcm, .line_request, .line_valid, .line_pcm,
            .cd_request, .cd_valid, .cd_pcm, .audio_clk, .samples(audio_samples)
        );

        if (VIRGE) begin : virge
            video_virge #(.WB_HZ(WB_HZ), .HDMI_INVERT(HDMI_INVERT), .VRAM_BASE(VESA_VRAM_BASE[27:22])) device (
                .clk(wb_clk), .clock_ready, .ref_clk, .cpu_reset, .pixel_clk, .pixel_reset, .opl_clk,
                .audio_clk, .audio_samples,
                .io_cyc(vga_io_cyc), .io_stb, .io_we, .io_addr, .io_sel, .io_wdata,
                .io_ack(vga_io_ack), .io_stall(vga_io_stall), .io_rdata(vga_io_rdata),
                .mem_cyc(vga_mem_cyc), .mem_stb, .mem_we, .mem_addr, .mem_sel, .mem_wdata,
                .mem_stall(vga_mem_stall), .mem_ack(vga_mem_ack), .mem_rdata(vga_mem_rdata),
                .cfg_req(video_cfg_req), .cfg_we(video_cfg_we), .cfg_reg(video_cfg_reg), .cfg_sel(video_cfg_sel),
                .cfg_wdata(video_cfg_wdata), .cfg_ack(video_cfg_ack), .cfg_rdata(video_cfg_rdata), .irq(video_irq),
                .ddr_cyc(video_cyc), .ddr_stb(video_stb), .ddr_we(video_we), .ddr_addr(video_addr),
                .ddr_sel(video_sel), .ddr_wdata(video_wdata), .ddr_stall(video_stall),
                .ddr_ack(video_ack), .ddr_rdata(video_rdata), .underrun(vga_underrun),
                .hdmi_p, .hdmi_n, .hdmi_clk_p, .hdmi_clk_n
            );
            assign vga_frame_visible = 1'b1;
        end else begin : vga
            vga_display #(.WB_HZ(WB_HZ), .COMBINE_WRITES(RAM_COMBINE_WRITES),
                          .HDMI_INVERT(HDMI_INVERT)) device (
                .clk(wb_clk), .clock_ready, .ref_clk, .cpu_reset, .pixel_clk, .pixel_reset, .opl_clk,
                .audio_clk, .audio_samples,
                .io_cyc(vga_io_cyc), .io_stb, .io_we, .io_addr(io_addr[5:2]), .io_sel, .io_wdata,
                .io_timing_port(vga_timing_port), .io_vesa_port(vesa_port),
                .io_ack(vga_io_ack), .io_stall(vga_io_stall), .io_rdata(vga_io_rdata),
                .mem_cyc(vga_mem_cyc), .mem_stb, .mem_we, .mem_lock, .mem_linear(vesa_linear_address(mem_addr)),
                .mem_addr(mem_addr[22:2]), .mem_sel, .mem_wdata,
                .mem_stall(vga_mem_stall), .mem_ack(vga_mem_ack), .mem_rdata(vga_mem_rdata),
                .ddr_cyc(video_cyc), .ddr_stb(video_stb), .ddr_we(video_we), .ddr_addr(video_addr),
                .ddr_sel(video_sel), .ddr_wdata(video_wdata), .ddr_stall(video_stall),
                .ddr_ack(video_ack), .ddr_rdata(video_rdata), .underrun(vga_underrun), .frame_visible(vga_frame_visible),
                .hdmi_p, .hdmi_n, .hdmi_clk_p, .hdmi_clk_n
            );
            assign {video_cfg_ack, video_cfg_rdata, video_irq} = '0;
        end
    end else begin : no_video
        assign {dsp_ack, dsp_rdata, dsp_irq, dsp_irq8, dsp_irq16, dsp_dreq8, dsp_dreq16, dsp_dma8_wdata,
                dsp_dma16_wdata, dsp_midi_valid, dsp_midi_data} = '0;
        assign {sc55_io_ack, sc55_io_rdata, sc55_cyc, sc55_stb, sc55_we, sc55_addr, sc55_sel, sc55_wdata} = '0;
        assign {opl_ack, opl_rdata, vga_io_ack, vga_io_stall, vga_io_rdata, vga_mem_ack, vga_mem_stall, vga_mem_rdata, vga_underrun, vga_frame_visible,
                video_cyc, video_stb, video_we, video_addr, video_sel, video_wdata,
                video_cfg_ack, video_cfg_rdata, video_irq} = '0;
        for (genvar lane = 0; lane < 3; lane++) begin : tmds_idle
            OBUFDS #(.IOSTANDARD("TMDS_33")) idle (.I(1'b0), .O(hdmi_p[lane]), .OB(hdmi_n[lane]));
        end
        OBUFDS #(.IOSTANDARD("TMDS_33")) idle_clock (.I(1'b0), .O(hdmi_clk_p), .OB(hdmi_clk_n));
    end

    ram_counters #(.WB_HZ(WB_HZ), .CPU_DIV(CPU_DIV)) memory_counters (
        .clk(wb_clk), .reset(cpu_reset), .cyc(perf_cyc), .stb(io_stb), .we(io_we),
        .addr(io_addr[6:2]), .start(io_wdata[0]), .ack(perf_ack), .rdata(perf_rdata),
        .cpu_tick(sample_address), .cycle_start, .beat_done, .cycle_done, .brdy(REGISTER_CPU_INPUTS ? beat_burst : !cpu_brdy_n),
        .ram_data(pin_mem && pin_dc && cpu_addr_in_memory), .cpu_write(pin_write),
        .read_wait_slot, .read_reply_held, .post_wait_slot,
        .ram_stalled(ram_cyc && mem_stb && ram_stall), .ram_we(mem_we),
        .perf_hit, .perf_fill, .perf_read_drain, .perf_write_drain,
        .ddr_stb, .ddr_offer, .ddr_we, .ddr_stall, .ddr_ack, .ddr_full_write, .ddr_id, .ddr_ack_id
    );
    sd_disk #(.WB_HZ(WB_HZ)) storage (
        .clk(wb_clk), .reset(cpu_reset), .power_reset(!clock_ready), .cyc(sd_cyc), .stb(io_stb), .we(io_we),
        .addr(io_addr[4:2]), .sel(io_sel), .wdata(io_wdata), .ack(sd_ack), .rdata(sd_rdata),
        .sd_clk, .sd_cmd, .sd_dat0,
        .ide_req, .ide_write, .ide_slave, .ide_busy, .ide_mount_slave, .ide_lba, .ide_count, .ide_accept, .ide_done, .ide_error,
        .ide_buf_addr, .ide_buf_we, .ide_buf_wdata, .ide_buf_rdata,
        .ide_mount, .ide_invalidate, .ide_sectors,
        .fdc_req, .fdc_write, .fdc_lba, .fdc_accept, .fdc_done, .fdc_error,
        .fdc_buf_addr, .fdc_buf_we, .fdc_buf_wdata, .fdc_buf_rdata, .fdc_mount, .fdc_sectors, .fdc_read_only,
        .cd_req, .cd_lba, .cd_count, .cd_accept, .cd_done, .cd_error,
        .cd_buf_addr, .cd_buf_we, .cd_buf_wdata, .cd_mount, .cd_sectors,
        .audio_req, .audio_lba, .audio_count, .audio_accept, .audio_done, .audio_error,
        .audio_buf_addr, .audio_buf_we, .audio_buf_wdata, .card_active
    );
    // The primary IDE channel shares its engine between SD slots 0 and 3.
    ide_disk #(.CLOCK_HZ(WB_HZ)) hard_disk (
        .clk(wb_clk), .reset(cpu_reset), .cmd_cyc(ide_cyc), .ctrl_cyc(ide_ctrl_cyc), .stb(io_stb), .we(io_we),
        .addr(io_addr[2]), .sel(io_sel), .wdata(io_wdata), .ack(ide_ack), .rdata(ide_rdata), .irq(ide_irq),
        .mount(ide_mount), .mount_slave(ide_mount_slave), .invalidate(ide_invalidate), .image_sectors(ide_sectors),
        .sd_req(ide_req), .sd_slave(ide_slave), .sd_write(ide_write), .sd_lba(ide_lba), .sd_count(ide_count),
        .sd_accept(ide_accept), .sd_done(ide_done), .sd_error(ide_error),
        .sd_buf_addr(ide_buf_addr), .sd_buf_we(ide_buf_we), .sd_buf_wdata(ide_buf_wdata),
        .sd_buf_rdata(ide_buf_rdata),
        .dmarq(ide_dmarq), .dma_to_drive(ide_dma_to_drive), .dma_last_word(ide_dma_last_word),
        .dma_pending(ide_dma_pending), .dma_stb(ide_dma_stb), .dma_wide(ide_dma_wide), .dma_abort(ide_dma_abort),
        .dma_flushed(ide_dma_flushed), .dma_wdata(ide_dma_wdata), .dma_ack(ide_dma_ack), .irq_event(ide_irq_event),
        .busy(ide_busy), .resetting()
    );
    // The PCI configuration space (i440FX + PIIX3) and the PIIX3 IDE
    // function's bus master at BMIBA.
    pci_config #(.VIDEO(VIRGE)) chipset (
        .clk(wb_clk), .reset(cpu_reset), .cyc(pci_cyc), .stb(io_stb), .we(io_we), .addr(io_addr[2]),
        .sel(io_sel), .wdata(io_wdata), .ack(pci_ack), .rdata(pci_rdata),
        .bmiba, .bm_io_enable, .bm_master_enable, .nic_base, .nic_io_enable, .nic_irq_route,
        .video_cfg_req, .video_cfg_we, .video_cfg_reg, .video_cfg_sel, .video_cfg_wdata,
        .video_cfg_ack, .video_cfg_rdata, .video_irq_route
    );
    ide_busmaster ide_dma (
        .clk(wb_clk), .reset(cpu_reset), .cyc(bm_cyc), .stb(io_stb), .we(io_we), .addr(io_addr[3:2]),
        .sel(io_sel), .wdata(io_wdata), .ack(bm_ack), .rdata(bm_rdata), .master_enable(bm_master_enable),
        .irq(ide_irq), .irq_event(ide_irq_event), .dmarq(ide_dmarq), .dma_to_drive(ide_dma_to_drive),
        .dma_last_word(ide_dma_last_word), .dma_pending(ide_dma_pending), .dma_ack(ide_dma_ack),
        .dma_rdata(ide_rdata), .dma_stb(ide_dma_stb), .dma_wide(ide_dma_wide), .dma_abort(ide_dma_abort),
        .dma_flushed(ide_dma_flushed), .dma_wdata(ide_dma_wdata),
        .mem_req(ide_mem_req), .mem_we(ide_mem_we), .mem_addr(ide_mem_addr), .mem_wdata(ide_mem_wdata),
        .mem_sel(ide_mem_sel), .mem_ack(ide_mem_ack), .mem_rdata(dma_mem_rdata), .busy()
    );
    // The secondary IDE channel's ATAPI CD-ROM drive on IRQ 15, with the bus
    // master's secondary half, playing the disc the BIOS mounts in slot 2.
    cdrom_drive #(.CLOCK_HZ(WB_HZ)) cd_drive (
        .clk(wb_clk), .reset(cpu_reset), .cyc(cd_cyc), .stb(io_stb), .we(io_we), .region(cd_region),
        .addr(io_addr[2]), .sel(io_sel), .wdata(io_wdata), .ack(cd_ack), .rdata(cd_rdata), .irq(cd_irq),
        .sd_req(cd_req), .sd_lba(cd_lba), .sd_count(cd_count), .sd_accept(cd_accept),
        .sd_done(cd_done), .sd_error(cd_error), .sd_buf_addr(cd_buf_addr), .sd_buf_we(cd_buf_we),
        .sd_buf_wdata(cd_buf_wdata), .mount(cd_mount), .image_sectors(cd_sectors),
        .master_enable(bm_master_enable),
        .mem_req(cd_mem_req), .mem_we(cd_mem_we), .mem_addr(cd_mem_addr), .mem_wdata(cd_mem_wdata),
        .mem_sel(cd_mem_sel), .mem_ack(cd_mem_ack), .mem_rdata(dma_mem_rdata),
        .freeze_usec(1'b0), .timer_fire(2'b00), .timers_armed(), .firmware_busy(),
        .audio_we(cd_audio_we), .audio_waddr(cd_audio_waddr), .audio_raddr(cd_audio_raddr),
        .audio_wdata(cd_audio_wdata), .audio_rdata(cd_audio_rdata), .trap(), .watchdog()
    );
    // The drive's audio output, which its firmware programs, streaming from
    // slot 2 through the card's audio port.
    cd_audio #(.CLOCK_HZ(WB_HZ)) cd_player (
        .clk(wb_clk), .reset(cpu_reset), .reg_we(cd_audio_we), .reg_waddr(cd_audio_waddr),
        .reg_raddr(cd_audio_raddr), .reg_wdata(cd_audio_wdata), .reg_rdata(cd_audio_rdata),
        .sd_req(audio_req), .sd_lba(audio_lba), .sd_count(audio_count), .sd_accept(audio_accept),
        .sd_done(audio_done), .sd_error(audio_error), .sd_buf_addr(audio_buf_addr), .sd_buf_we(audio_buf_we),
        .sd_buf_wdata(audio_buf_wdata), .sample_valid(cd_sample_valid), .sample_left(cd_sample_left),
        .sample_right(cd_sample_right), .sample_phase(cd_sample_phase), .sim_tick_en(1'b0), .sim_tick(1'b0),
        .raw_left(), .raw_right(), .ready(), .events(), .playing(), .dry()
    );
    // The two IDE channels' bus masters share the ISA DMA's line port.
    dma_line_mux ide_lines (
        .clk(wb_clk), .reset(cpu_reset),
        .a_req(ide_mem_req), .a_we(ide_mem_we), .a_addr(ide_mem_addr), .a_wdata(ide_mem_wdata),
        .a_sel(ide_mem_sel), .a_ack(ide_mem_ack),
        .b_req(cd_mem_req), .b_we(cd_mem_we), .b_addr(cd_mem_addr), .b_wdata(cd_mem_wdata),
        .b_sel(cd_mem_sel), .b_ack(cd_mem_ack),
        .req(bm_mem_req), .we(bm_mem_we), .addr(bm_mem_addr), .wdata(bm_mem_wdata), .sel(bm_mem_sel), .ack(bm_mem_ack)
    );
    dma_line_mux dma_lines (
        .clk(wb_clk), .reset(cpu_reset),
        .a_req(isa_mem_req), .a_we(isa_mem_we), .a_addr({8'b0, isa_mem_addr}), .a_wdata(isa_mem_wdata),
        .a_sel(isa_mem_sel), .a_ack(isa_mem_ack),
        .b_req(bm_mem_req), .b_we(bm_mem_we), .b_addr(bm_mem_addr), .b_wdata(bm_mem_wdata),
        .b_sel(bm_mem_sel), .b_ack(bm_mem_ack),
        .req(dma_req), .we(dma_we), .addr(dma_mem_addr), .wdata(dma_mem_wdata), .sel(dma_mem_sel), .ack(dma_mem_ack)
    );
    // The floppy controller, drive A: backed by FDD.IMG in slot 1, on IRQ 6
    // and DMA channel 2.
    fdc #(.CLOCK_HZ(WB_HZ)) floppy (
        .clk(wb_clk), .reset(cpu_reset), .cyc(fdc_cyc), .stb(io_stb), .we(io_we), .addr(io_addr[2]),
        .sel(io_sel), .wdata(io_wdata), .ack(fdc_ack), .rdata(fdc_rdata), .irq(fdc_irq),
        .dreq(fdc_dreq), .dack(fdc_dack), .terminal(dma_terminal[2]), .dma_rdata(dma_read_data[7:0]),
        .dma_wdata(fdc_dma_wdata), .mount(fdc_mount), .read_only(fdc_read_only), .image_sectors(fdc_sectors),
        .sd_req(fdc_req), .sd_write(fdc_write), .sd_lba(fdc_lba), .sd_accept(fdc_accept), .sd_done(fdc_done),
        .sd_error(fdc_error), .sd_buf_addr(fdc_buf_addr[6:0]), .sd_buf_we(fdc_buf_we), .sd_buf_wdata(fdc_buf_wdata),
        .sd_buf_rdata(fdc_buf_rdata), .busy(), .dbg_msr(), .dbg_dor(fdc_dor), .dbg_phase(), .dbg_dir(), .dbg_pos(),
        .dbg_len(), .dbg_timer(), .dbg_drives()
    );
    wire uart_tx_valid, uart_tx_ready, uart_rx_valid, uart_rx_ready;
    wire [7:0] uart_tx_data, uart_rx_data;
    wire [1:0] ps2_enabled, ps2_tx_valid, ps2_tx_done, ps2_tx_failed, ps2_rx_valid, ps2_rx_ready;
    wire [7:0] ps2_tx_data, ps2_rx_data [0:1];
    // The Pico's side of the receive channels. The keyboard passes through
    // media_keys, the mouse goes straight to the i8042.
    wire [1:0] link_rx_valid, link_rx_ready;
    wire [7:0] link_rx_data [0:1];
    wire rtc_seed, rtc_write, rtc_set;
    wire [63:0] rtc_current;
    wire [55:0] rtc_calendar;
    // The NIC's frames travel over the Pico link to its WLAN station.
    wire [47:0] wlan_mac, nic_rx_destination;
    wire nic_tx_request, nic_tx_done, nic_tx_carrier, nic_rx_enabled, nic_rx_room, nic_rx_busy, nic_rx_frame;
    wire [6:0] nic_tx_page;
    wire [7:0] nic_rx_page, nic_rx_start, nic_rx_stop, nic_rx_frame_page;
    wire [10:0] nic_tx_length, nic_rx_length;
    wire [14:0] nic_ram_addr;
    wire nic_ram_we;
    wire [7:0] nic_ram_wdata, nic_ram_rdata;
    rtl8029 nic (
        .clk(wb_clk), .reset(cpu_reset), .cyc(nic_cyc), .stb(io_stb), .we(io_we), .addr(io_addr[4:2]),
        .sel(io_sel), .wdata(io_wdata), .ack(nic_ack), .rdata(nic_rdata), .irq(nic_irq), .station(wlan_mac),
        .tx_request(nic_tx_request), .tx_page(nic_tx_page), .tx_length(nic_tx_length),
        .tx_done(nic_tx_done), .tx_carrier(nic_tx_carrier),
        .rx_enabled(nic_rx_enabled), .rx_room(nic_rx_room), .rx_page(nic_rx_page), .rx_start(nic_rx_start),
        .rx_stop(nic_rx_stop), .rx_frame(nic_rx_frame), .rx_frame_page(nic_rx_frame_page),
        .rx_length(nic_rx_length), .rx_destination(nic_rx_destination), .rx_busy(nic_rx_busy),
        .link_clk(ref_clk), .link_addr(nic_ram_addr), .link_we(nic_ram_we), .link_wdata(nic_ram_wdata),
        .link_rdata(nic_ram_rdata)
    );
    pico_peripherals #(.WB_HZ(WB_HZ)) pico (
        .clk(wb_clk), .reset(!clock_ready), .ref_clk, .pico_sck, .pico_cs_n, .pico_data,
        .boot_wait(pico_boot_wait), .uart_tx_valid, .uart_tx_ready, .uart_tx_data,
        .uart_rx_valid, .uart_rx_ready, .uart_rx_data,
        .ps2_enabled, .ps2_tx_valid, .ps2_tx_done, .ps2_tx_failed, .ps2_tx_data,
        .ps2_rx_valid(link_rx_valid), .ps2_rx_ready(link_rx_ready), .ps2_rx_data(link_rx_data),
        .rtc_write, .rtc_set, .rtc_current, .rtc_seed, .rtc_calendar,
        .io_cyc(pico_cyc), .io_stb, .io_we, .io_data_port(io_addr[2]),
        .io_sel, .io_wdata(io_wdata[23:0]), .io_ack(pico_ack), .io_rdata(pico_rdata),
        .wlan_mac, .nic_tx_request, .nic_tx_page, .nic_tx_length, .nic_tx_done, .nic_tx_carrier,
        .nic_rx_enabled, .nic_rx_room, .nic_rx_busy, .nic_rx_page, .nic_rx_start, .nic_rx_stop,
        .nic_rx_frame, .nic_rx_frame_page, .nic_rx_length, .nic_rx_destination,
        .nic_ram_addr, .nic_ram_we, .nic_ram_wdata, .nic_ram_rdata
    );
    uart16550 #(.WB_HZ(WB_HZ)) com1 (
        .clk(wb_clk), .reset(cpu_reset), .cyc(com_cyc), .stb(io_stb), .we(io_we),
        .addr_high(io_addr[2]), .baud_port(com_baud_port), .sel(io_sel),
        .wdata(io_wdata), .ack(com_ack), .rdata(com_rdata),
        .link_rx_valid(uart_rx_valid), .link_rx_ready(uart_rx_ready), .link_rx_data(uart_rx_data),
        .link_tx_valid(uart_tx_valid), .link_tx_ready(uart_tx_ready), .link_tx_data(uart_tx_data), .irq(com_irq)
    );
    // The IRQ lines reach the PIC a fabric clock late, from registers, so
    // that no device's status decode joins the PIC's priority logic.
    // The NIC's INTA takes the IRQ its PIIX3 PIRQ route names (bit 7 off).
    logic [15:0] irq_lines = '0;
    wire [15:0] nic_irq_line = nic_irq && !nic_irq_route[7] ? 16'(1) << nic_irq_route[3:0] : 16'h0;
    // The ViRGE's INTA, through PIRQB.
    wire [15:0] video_irq_line = video_irq && !video_irq_route[7] ? 16'(1) << video_irq_route[3:0] : 16'h0;
    always_ff @(posedge wb_clk)
        irq_lines <= {cd_irq, ide_irq, 1'b0, aux_irq, 1'b0, sb_irq[10], sb_irq[9] || mpu_irq, rtc_irq, sb_irq[7], fdc_irq,
                      sb_irq[5], com_irq, 2'b0, kbd_irq, pit_irq} | ((nic_irq_line | video_irq_line) & 16'hdef8);
    dual_pic interrupt_controller (
        .clk(wb_clk), .reset(cpu_reset), .cyc(pic_cyc), .stb(io_stb), .we(io_we),
        .slave_port(io_addr[7]), .elcr_port(pic_elcr_port),
        .sel(io_sel[1:0]), .wdata(io_wdata[15:0]), .ack(pic_ack), .rdata(pic_rdata),
        .irq_inputs(irq_lines),
        .inta_start, .inta_second, .irq(irq_pending), .irq_vector
    );

    media_keys volume_keys (
        .clk(wb_clk), .reset(!clock_ready), .kbd_reset(cpu_reset),
        .in_valid(link_rx_valid[0]), .in_data(link_rx_data[0]), .in_ready(link_rx_ready[0]),
        .out_valid(ps2_rx_valid[0]), .out_data(ps2_rx_data[0]), .out_ready(ps2_rx_ready[0]),
        .tx_done(ps2_tx_done[0]), .tx_failed(ps2_tx_failed[0]), .tx_data(ps2_tx_data),
        .volume_up, .volume_down, .mute(board_mute)
    );
    assign ps2_rx_valid[1] = link_rx_valid[1];
    assign ps2_rx_data[1] = link_rx_data[1];
    assign link_rx_ready[1] = ps2_rx_ready[1];

    i8042 #(.WB_HZ(WB_HZ)) keyboard (
        .clk(wb_clk), .reset(cpu_reset), .cyc(kbd_cyc), .stb(io_stb), .we(io_we),
        .command_port(io_addr[2]), .fast_a20_port,
        .wdata(fast_a20_port ? io_wdata[23:16] : io_wdata[7:0]), .ack(kbd_ack), .rdata(kbd_rdata),
        .ps2_enabled, .ps2_tx_valid, .ps2_tx_done, .ps2_tx_failed, .ps2_tx_data,
        .ps2_rx_valid, .ps2_rx_ready, .ps2_rx_data,
        .irq(kbd_irq), .aux_irq, .pin_update, .a20_enabled, .restart(kbd_restart)
    );
    pit8254 #(.WB_HZ(WB_HZ)) timer (
        .clk(wb_clk), .reset(cpu_reset), .cyc(pit_cyc), .stb(io_stb), .we(io_we),
        .system_port(pit_system_port),
        .sel(io_sel), .wdata(io_wdata), .ack(pit_ack), .rdata(pit_rdata), .irq(pit_irq), .speaker
    );
    pc_rtc #(.WB_HZ(WB_HZ)) real_time_clock (
        .clk(wb_clk), .reset(cpu_reset), .cyc(rtc_cyc), .stb(io_stb), .we(io_we),
        .sel(io_sel[1:0]), .wdata(io_wdata[15:0]), .ack(rtc_ack), .rdata(rtc_rdata), .irq(rtc_irq),
        .seed_valid(rtc_seed), .seed_calendar(rtc_calendar), .calendar_write(rtc_write),
        .calendar_set(rtc_set), .current_calendar(rtc_current)
    );
    isa_dma #(.WB_HZ(WB_HZ)) dma_controller (
        .clk(wb_clk), .reset(cpu_reset), .cyc(dma_cyc), .stb(io_stb), .we(io_we),
        .addr(io_addr[7:2]), .sel(io_sel), .wdata(io_wdata), .ack(dma_ack), .rdata(dma_rdata),
        .dreq(dma_dreq), .dack(dma_dack), .terminal(dma_terminal), .read_data(dma_read_data), .write_data(dma_write_data),
        .mem_req(isa_mem_req), .mem_we(isa_mem_we), .mem_addr(isa_mem_addr), .mem_wdata(isa_mem_wdata),
        .mem_sel(isa_mem_sel), .mem_ack(isa_mem_ack), .mem_rdata(dma_mem_rdata)
    );

    // The core board's LEDs, driven by the board alone: LED 0 is the disk
    // light, lit while the SD card moves data for anyone and for 40 ms after;
    // LED 1 is drive A's light, lit while its motor runs (DOR bit 4).
    localparam int ACTIVITY_CLOCKS = WB_HZ / 25;
    logic [$clog2(ACTIVITY_CLOCKS + 1)-1:0] activity_hold = '0;
    always_ff @(posedge wb_clk)
        if (card_active)
            activity_hold <= ACTIVITY_CLOCKS;
        else if (activity_hold != 0)
            activity_hold <= activity_hold - 1'b1;
    assign led_n[0] = activity_hold == 0;
    assign led_n[1] = !fdc_dor[4];
endmodule
