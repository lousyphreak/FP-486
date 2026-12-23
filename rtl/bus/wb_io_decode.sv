// With VIRGE the display is the S3 ViRGE: it takes the VGA ports and the
// board's frame timing port (528h), and the VESA ports (540h-54Fh, 550h) go
// away.
module wb_io_decode #(parameter bit VGA_ENABLED = 1'b1, parameter bit VIRGE = 1'b0) (
    // The port decode is registered. load, in a clock before the cycle's
    // strobe, presents its address and lanes; the decode holds until the
    // next load.
    input  wire         clk, reset, cyc, stb, load,
    input  wire [15:2]  load_addr,
    input  wire [3:0]   load_sel,
    // The bus master's I/O block (PCI 00:01.1 BAR4 and its command bit 0).
    input  wire [15:4]  bmiba,
    input  wire         bm_io_enable,
    // The NIC's I/O block (PCI 00:03.0 BAR0 and its command bit 0).
    input  wire [15:5]  nic_base,
    input  wire         nic_io_enable,
    output wire         pace_cyc,
    input  wire [31:0]  pace_rdata,
    // Video mode of the HDMI output (video_output)
    output wire         video_port_cyc,
    input  wire [31:0]  video_port_rdata,
    output wire         nic_cyc,
    input  wire         nic_ack,
    input  wire [31:0]  nic_rdata,
    output wire         com_cyc, com_baud_port, pic_cyc, pic_elcr_port, pit_cyc, pit_system_port, rtc_cyc, kbd_cyc, fast_a20_port, sd_cyc, perf_cyc, vga_cyc,
    output wire         dma_cyc, dma_page_port, mixer_cyc, opl_cyc, dsp_cyc, vga_timing_port, vesa_port,
    output wire         mpu_cyc, sc55_cyc, sbcfg_cyc,
    output wire         pico_cyc, ide_cyc, ide_ctrl_cyc, fdc_cyc, pci_cyc, bm_cyc,
    // The CD-ROM drive (cdrom_drive): its region as that module numbers them.
    output wire         cd_cyc,
    output wire [1:0]   cd_region,
    input  wire         com_ack, pic_ack, pit_ack, rtc_ack, kbd_ack, sd_ack, perf_ack, vga_ack,
    input  wire         dma_ack, dma_busy, mixer_ack, opl_ack, dsp_ack, mpu_ack, sc55_ack, sbcfg_ack,
    input  wire         pico_ack, ide_ack, fdc_ack, pci_ack, bm_ack, cd_ack,
    input  wire [31:0]  com_rdata, pic_rdata, pit_rdata, rtc_rdata, kbd_rdata, sd_rdata, perf_rdata, vga_rdata,
    input  wire [31:0]  dma_rdata, mixer_rdata, opl_rdata, dsp_rdata, mpu_rdata, sc55_rdata, sbcfg_rdata,
    input  wire [31:0]  pico_rdata, ide_rdata, fdc_rdata, pci_rdata, bm_rdata, cd_rdata,
    input  wire         vga_underrun, vga_frame_visible, vga_stall,
    output wire         ack, stall,
    output wire [31:0]  rdata
);
    typedef struct packed {
        logic vga, vga_timing, vesa, vga_status, pace, video_port;
        logic pic, pic_elcr, pit_system, pit, rtc, dma_page, dma, mixer, opl, dsp, mpu, sc55, sbcfg, pico;
        logic fast_a20, kbd, com_baud, com, sd, perf, ide_cmd, ide_ctrl, fdc, pci, bm, cd, nic;
        logic [1:0] cd_region;
    } decode_t;

    function automatic decode_t decode(input logic [15:2] addr, input logic [3:0] sel, input logic [15:4] bm_base,
                                       input logic bm_enabled, input logic [15:5] net_base, input logic net_enabled);
        logic [15:0] port_addr;
        decode_t d;
        port_addr = {addr, 2'b00};
        d.vga_timing = VGA_ENABLED && port_addr == 16'h0528;
        d.vesa = VGA_ENABLED && !VIRGE && (port_addr[15:4] == 12'h054 || port_addr == 16'h0550);
        d.vga = VGA_ENABLED && (port_addr[15:4] == 12'h03b || port_addr[15:4] == 12'h03c ||
                                port_addr[15:4] == 12'h03d || d.vga_timing || d.vesa);
        // Local dword ports use the same one-cycle reply as VGA status.
        d.pace = VGA_ENABLED && port_addr[15:4] == 12'h057 && port_addr[3:2] != 3 && &sel;
        d.video_port = VGA_ENABLED && port_addr == 16'h0554 && &sel;
        d.vga_status = VGA_ENABLED && port_addr == 16'h0524;
        d.pic_elcr = port_addr == 16'h04d0 && |sel[1:0];
        d.pic = ((port_addr == 16'h0020 || port_addr == 16'h00a0) && |sel[1:0]) || d.pic_elcr;
        d.pit_system = port_addr == 16'h0060 && sel[1];
        d.pit = port_addr == 16'h0040 || d.pit_system;
        d.rtc = port_addr == 16'h0070 && |sel[1:0];
        d.dma_page = ((port_addr == 16'h0080 || port_addr == 16'h0088) && |sel[3:1]) ||
                     ((port_addr == 16'h0084 || port_addr == 16'h008c) && sel[3]);
        d.dma = port_addr[15:4] == 0 || (port_addr[15:5] == 11'h006 && |(sel & 4'b0101)) || d.dma_page;
        d.mixer = port_addr == 16'h0224 && |sel[1:0];
        d.opl = VGA_ENABLED && (port_addr == 16'h0388 || port_addr == 16'h0220 ||
                                (port_addr == 16'h0228 && |sel[1:0]));
        d.dsp = VGA_ENABLED && (((port_addr == 16'h0224 || port_addr == 16'h0228) && sel[2]) ||
                                (port_addr == 16'h022c && |(sel & 4'b1101)));
        d.mpu = port_addr == 16'h0330 && |sel[1:0];
        d.sc55 = port_addr[15:4] == 12'h053;
        d.sbcfg = VGA_ENABLED && port_addr == 16'h052c;
        d.pico = port_addr[15:3] == 13'(16'h0558 >> 3);
        d.fast_a20 = port_addr == 16'h0090 && sel[2];
        d.kbd = ((port_addr == 16'h0060 || port_addr == 16'h0064) && sel[0]) || d.fast_a20;
        d.com_baud = port_addr == 16'h0520 && sel[0];
        d.com = port_addr[15:3] == 13'h07f || d.com_baud;
        d.sd = port_addr[15:5] == 11'h028;
        d.perf = port_addr[15:7] == 9'h00b;
        d.ide_cmd = port_addr == 16'h01f0 || port_addr == 16'h01f4;
        d.ide_ctrl = port_addr == 16'h03f4 && sel[2];
        d.fdc = (port_addr == 16'h03f0 && |sel) || (port_addr == 16'h03f4 && |(sel & 4'b1011));
        // Configuration mechanism #1: the address register takes dword
        // accesses only, so CF9h and the bytes around it stay unclaimed.
        d.pci = (port_addr == 16'h0cf8 && sel == 4'hf) || port_addr == 16'h0cfc;
        // The secondary channel's CD-ROM drive: the task file, device
        // control at 376h and the configuration ports.
        d.cd_region = port_addr == 16'h0374 ? 2'd1 : port_addr[15:4] == 12'h056 ? 2'd3 : 2'd0;
        d.cd = port_addr == 16'h0170 || port_addr == 16'h0174 || (port_addr == 16'h0374 && sel[2]) ||
               port_addr == 16'h0560 || port_addr == 16'h0564;
        // A PCI function decodes positively: its block wins over the ports
        // of the board's ISA-style devices. The secondary channel's half
        // belongs to the CD-ROM drive.
        if (net_enabled && net_base != 0 && port_addr[15:5] == net_base) begin
            d = '0;
            d.nic = 1'b1;
        end
        if (bm_enabled && bm_base != 0 && port_addr[15:4] == bm_base) begin
            d = '0;
            d.bm = !port_addr[3];
            d.cd = port_addr[3];
            d.cd_region = 2'd2;
        end
        return d;
    endfunction

    decode_t d = '0;
    always_ff @(posedge clk)
        if (load) d <= decode(load_addr, load_sel, bmiba, bm_io_enable, nic_base, nic_io_enable);

    wire vga_selected = d.vga;
    assign vga_timing_port = d.vga_timing;
    assign vesa_port = d.vesa;
    assign pace_cyc = cyc && d.pace;
    assign video_port_cyc = cyc && d.video_port;
    wire vga_status = d.vga_status;
    assign vga_cyc = cyc && vga_selected;
    wire pic_selected = d.pic;
    assign pic_elcr_port = d.pic_elcr;
    assign pit_system_port = d.pit_system;
    wire pit_selected = d.pit;
    wire rtc_selected = d.rtc;
    assign dma_page_port = d.dma_page;
    wire dma_selected = d.dma;
    wire mixer_selected = d.mixer;
    wire opl_selected = d.opl;
    wire dsp_selected = d.dsp;
    wire sound_selected = mixer_selected || opl_selected || dsp_selected;
    wire sound_ack = opl_selected ? opl_ack : mixer_ack || dsp_ack;
    wire [31:0] sound_rdata = (mixer_selected ? mixer_rdata : 32'hffffffff) &
                              (opl_selected ? opl_rdata : 32'hffffffff) &
                              (dsp_selected ? dsp_rdata : 32'hffffffff);
    wire mpu_selected = d.mpu;
    wire sc55_selected = d.sc55;
    wire sbcfg_selected = d.sbcfg;
    wire pico_selected = d.pico;
    assign fast_a20_port = d.fast_a20;
    wire kbd_selected = d.kbd;
    wire kbd_pit_ack = kbd_selected ? kbd_ack : pit_ack;
    assign com_baud_port = d.com_baud;
    wire com_selected = d.com;
    wire sd_selected = d.sd;
    wire perf_selected = d.perf;
    wire ide_cmd_selected = d.ide_cmd;
    wire ide_ctrl_selected = d.ide_ctrl;
    wire ide_selected = ide_cmd_selected || ide_ctrl_selected;
    wire fdc_selected = d.fdc;
    wire ide_fdc_ack = fdc_selected ? fdc_ack : ide_ack;
    wire pci_selected = d.pci;
    wire bm_selected = d.bm;
    wire cd_selected = d.cd;
    wire nic_selected = d.nic;
    assign nic_cyc = cyc && nic_selected;
    assign cd_region = d.cd_region;
    wire [31:0] ide_fdc_rdata = !fdc_selected ? ide_rdata :
                                ide_ctrl_selected ? {fdc_rdata[31:24], ide_rdata[23:16], fdc_rdata[15:0]} : fdc_rdata;
    assign pic_cyc = cyc && pic_selected;
    assign pit_cyc = cyc && pit_selected;
    assign rtc_cyc = cyc && rtc_selected;
    assign dma_cyc = cyc && dma_selected;
    assign mixer_cyc = cyc && mixer_selected;
    assign opl_cyc = cyc && opl_selected;
    assign dsp_cyc = cyc && dsp_selected;
    assign mpu_cyc = cyc && mpu_selected;
    assign sc55_cyc = cyc && sc55_selected;
    assign sbcfg_cyc = cyc && sbcfg_selected;
    assign pico_cyc = cyc && pico_selected;
    assign com_cyc = cyc && com_selected;
    assign kbd_cyc = cyc && kbd_selected;
    assign sd_cyc = cyc && sd_selected;
    assign perf_cyc = cyc && perf_selected;
    assign ide_cyc = cyc && ide_cmd_selected;
    assign ide_ctrl_cyc = cyc && ide_ctrl_selected;
    assign fdc_cyc = cyc && fdc_selected;
    assign pci_cyc = cyc && pci_selected;
    assign bm_cyc = cyc && bm_selected;
    assign cd_cyc = cyc && cd_selected;

    logic unmapped_ack = 1'b0;
    always_ff @(posedge clk)
        unmapped_ack <= !reset && cyc && stb &&
                        !com_selected && !pic_selected && !pit_selected && !rtc_selected &&
                        !dma_selected && !sound_selected && !mpu_selected && !sc55_selected && !sbcfg_selected &&
                        !kbd_selected && !sd_selected && !perf_selected && !vga_selected && !pico_selected &&
                        !ide_selected && !fdc_selected && !pci_selected && !bm_selected && !cd_selected &&
                        !nic_selected;

    assign ack = com_ack || pic_ack || kbd_pit_ack || rtc_ack || dma_ack || sound_ack ||
                 mpu_ack || sc55_ack || sbcfg_ack || sd_ack || perf_ack || vga_ack || pico_ack || ide_fdc_ack ||
                 pci_ack || bm_ack || cd_ack || nic_ack || unmapped_ack;
    assign stall = (dma_selected && dma_busy) || (vga_selected && vga_stall);
    assign rdata = bm_selected ? bm_rdata :
                   nic_selected ? nic_rdata :
                   cd_selected ? cd_rdata :
                   pci_selected ? pci_rdata :
                   d.pace ? pace_rdata :
                   d.video_port ? video_port_rdata :
                   vga_status ? {30'b0, vga_frame_visible, vga_underrun} :
                   vga_selected ? vga_rdata :
                   com_selected ? com_rdata :
                   perf_selected ? perf_rdata :
                   sd_selected ? sd_rdata :
                   pic_selected ? pic_rdata :
                   rtc_selected ? rtc_rdata :
                   dma_selected ? dma_rdata :
                   sound_selected ? sound_rdata :
                   mpu_selected ? mpu_rdata :
                   sc55_selected ? sc55_rdata :
                   sbcfg_selected ? sbcfg_rdata :
                   pico_selected ? pico_rdata :
                   ide_selected || fdc_selected ? ide_fdc_rdata :
                   (pit_selected ? pit_rdata : 32'hffffffff) & (kbd_selected ? kbd_rdata : 32'hffffffff);
endmodule
