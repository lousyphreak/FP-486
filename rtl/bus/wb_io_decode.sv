module wb_io_decode #(parameter bit VGA_ENABLED = 1'b1) (
    input  wire         clk, reset, cyc, stb,
    input  wire [15:2]  addr,
    input  wire [3:0]   sel,
    output wire         com_cyc, com_baud_port, pic_cyc, pit_cyc, pit_system_port, rtc_cyc, kbd_cyc, fast_a20_port, sd_cyc, perf_cyc, vga_cyc,
    output wire         dma_cyc, dma_page_port, mixer_cyc, opl_cyc, dsp_cyc, vga_timing_port, vesa_port,
    output wire         mpu_cyc, sc55_cyc, sbcfg_cyc,
    output wire         pico_cyc, ide_cyc, ide_ctrl_cyc, fdc_cyc,
    output wire [1:0]   led_cyc,
    input  wire         com_ack, pic_ack, pit_ack, rtc_ack, kbd_ack, sd_ack, perf_ack, vga_ack,
    input  wire         dma_ack, dma_busy, mixer_ack, opl_ack, dsp_ack, mpu_ack, sc55_ack, sbcfg_ack,
    input  wire         pico_ack, ide_ack, fdc_ack,
    input  wire [1:0]   led_ack,
    input  wire [31:0]  com_rdata, pic_rdata, pit_rdata, rtc_rdata, kbd_rdata, sd_rdata, perf_rdata, vga_rdata,
    input  wire [31:0]  dma_rdata, mixer_rdata, opl_rdata, dsp_rdata, mpu_rdata, sc55_rdata, sbcfg_rdata,
    input  wire [31:0]  pico_rdata, ide_rdata, fdc_rdata,
    input  wire         vga_underrun, vga_frame_visible, vga_stall,
    input  wire [7:0]   led_brightness [0:1],
    output wire         ack, stall,
    output wire [31:0]  rdata
);
    wire [15:0] port_addr = {addr, 2'b00};
    wire vga_selected = VGA_ENABLED && (port_addr[15:4] == 12'h03b ||
                        port_addr[15:4] == 12'h03c || port_addr[15:4] == 12'h03d || vga_timing_port || vesa_port);
    assign vga_timing_port = VGA_ENABLED && port_addr == 16'h0528;
    assign vesa_port = VGA_ENABLED && (port_addr[15:4] == 12'h054 || port_addr == 16'h0550);
    wire vga_status = VGA_ENABLED && port_addr == 16'h0524;
    assign vga_cyc = cyc && vga_selected;
    wire [1:0] led_selected = {port_addr == 16'h00e4, port_addr == 16'h00e0} & {2{sel[0]}};
    wire pic_selected = (port_addr == 16'h0020 || port_addr == 16'h00a0) && |sel[1:0];
    assign pit_system_port = port_addr == 16'h0060 && sel[1];
    wire pit_selected = port_addr == 16'h0040 || pit_system_port;
    wire rtc_selected = port_addr == 16'h0070 && |sel[1:0];
    // DMA page registers 81h-83h, 87h, 89h-8Bh and 8Fh, the first DMA
    // controller at 00h-0Fh and the second at the even ports C0h-DEh.
    assign dma_page_port = ((port_addr == 16'h0080 || port_addr == 16'h0088) && |sel[3:1]) ||
                           ((port_addr == 16'h0084 || port_addr == 16'h008c) && sel[3]);
    wire dma_selected = port_addr[15:4] == 0 || (port_addr[15:5] == 11'h006 && |(sel & 4'b0101)) ||
                        dma_page_port;
    wire mixer_selected = port_addr == 16'h0224 && |sel[1:0];
    wire opl_selected = VGA_ENABLED && (port_addr == 16'h0388 || port_addr == 16'h0220 ||
                                        (port_addr == 16'h0228 && |sel[1:0]));
    wire dsp_selected = VGA_ENABLED && (((port_addr == 16'h0224 || port_addr == 16'h0228) && sel[2]) ||
                                        (port_addr == 16'h022c && |(sel & 4'b1101)));
    wire sound_selected = mixer_selected || opl_selected || dsp_selected;
    // Wider I/O cycles can select both the FM and DSP ports. FM takes longer.
    wire sound_ack = opl_selected ? opl_ack : mixer_ack || dsp_ack;
    wire [31:0] sound_rdata = (mixer_selected ? mixer_rdata : 32'hffffffff) &
                              (opl_selected ? opl_rdata : 32'hffffffff) &
                              (dsp_selected ? dsp_rdata : 32'hffffffff);
    wire mpu_selected = port_addr == 16'h0330 && |sel[1:0];
    wire sc55_selected = port_addr[15:4] == 12'h053;
    // The Sound Blaster's card type, IRQ and DMA channels.
    wire sbcfg_selected = VGA_ENABLED && port_addr == 16'h052c;
    wire pico_selected = port_addr[15:3] == 13'(16'h0558 >> 3);
    assign fast_a20_port = port_addr == 16'h0090 && sel[2];
    wire kbd_selected = ((port_addr == 16'h0060 || port_addr == 16'h0064) && sel[0]) || fast_a20_port;
    // A wide write to 0x60 can also reach the PIT at 0x61. Wait for the
    // keyboard controller, since an A20 write takes longer than the PIT access.
    wire kbd_pit_ack = kbd_selected ? kbd_ack : pit_ack;
    assign com_baud_port = port_addr == 16'h0520 && sel[0];
    wire com_selected = port_addr[15:3] == 13'h07f || com_baud_port;
    wire sd_selected = port_addr[15:5] == 11'h028;
    wire perf_selected = port_addr[15:7] == 9'h00b;
    // The primary IDE channel: the task file at 1F0h-1F7h and the device
    // control / alternate status register at 3F6h. 3F7h is the floppy's.
    wire ide_cmd_selected = port_addr == 16'h01f0 || port_addr == 16'h01f4;
    wire ide_ctrl_selected = port_addr == 16'h03f4 && sel[2];
    wire ide_selected = ide_cmd_selected || ide_ctrl_selected;
    // The floppy controller at 3F0h-3F7h around 3F6h. In an access that also
    // reaches 3F6h the floppy answers last, so its acknowledge ends it; the
    // drive holds what it read.
    wire fdc_selected = (port_addr == 16'h03f0 && |sel) || (port_addr == 16'h03f4 && |(sel & 4'b1011));
    wire ide_fdc_ack = fdc_selected ? fdc_ack : ide_ack;
    wire [31:0] ide_fdc_rdata = !fdc_selected ? ide_rdata :
                                ide_ctrl_selected ? {fdc_rdata[31:24], ide_rdata[23:16], fdc_rdata[15:0]} : fdc_rdata;
    assign led_cyc = {2{cyc}} & led_selected;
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

    logic unmapped_ack = 1'b0;
    always_ff @(posedge clk)
        unmapped_ack <= !reset && cyc && stb && led_selected == 0 &&
                        !com_selected && !pic_selected && !pit_selected && !rtc_selected &&
                        !dma_selected && !sound_selected && !mpu_selected && !sc55_selected && !sbcfg_selected &&
                        !kbd_selected && !sd_selected && !perf_selected && !vga_selected && !pico_selected &&
                        !ide_selected && !fdc_selected;

    assign ack = |led_ack || com_ack || pic_ack || kbd_pit_ack || rtc_ack || dma_ack || sound_ack ||
                 mpu_ack || sc55_ack || sbcfg_ack || sd_ack || perf_ack || vga_ack || pico_ack || ide_fdc_ack ||
                 unmapped_ack;
    assign stall = (dma_selected && dma_busy) || (vga_selected && vga_stall);
    assign rdata = vga_status ? {30'b0, vga_frame_visible, vga_underrun} :
                   vga_selected ? vga_rdata :
                   com_selected ? com_rdata :
                   led_selected[0] ? {24'hffffff, led_brightness[0]} :
                   led_selected[1] ? {24'hffffff, led_brightness[1]} :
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
