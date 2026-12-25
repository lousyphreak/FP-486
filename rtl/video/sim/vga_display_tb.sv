// The board's VGA with the HDMI output it draws for (vga_display, video_output).
//
// Three checks: random VGA registers must give the same display settings as they do in the
// ViRGE (virge_display), which is tested against 86Box. Small pictures in a small video mode,
// which is set through port 554h, must come out exactly. And a CPU reset goes back to 720p.
`timescale 1ns / 1ps
module vga_display_tb;
    import vga_types::*;
    localparam int WIDTH = 160, HEIGHT = 120;       // Picture and video mode

    logic clk = 0, ref_clk = 0, reset = 1, cpu_reset = 1;
    always #5 clk = !clk;

    int errors = 0;
    task automatic check(input bit good, input string what);
        if (!good) begin
            errors++;
            if (errors < 30) $display("FAIL at %0t: %s", $time, what);
        end
    endtask

    // Bus

    logic io_cyc = 0, io_vesa = 0, port_write = 0, mem_cyc = 0;
    logic [5:2] io_addr = '0;
    logic [31:0] io_wdata = '0, mem_wdata = '0;
    logic [22:2] mem_addr = '0;
    wire io_ack, io_stall, mem_stall, mem_ack, frame_visible, underrun;
    wire [31:0] io_rdata, port_rdata;

    // Memory: replies in order, some clocks later

    logic [127:0] memory [1 << 20];                 // 16 MiB
    wire ddr_cyc, ddr_stb, ddr_we, display_cyc, display_stb, display_urgent;
    wire [27:4] ddr_addr, display_addr;
    wire [15:0] ddr_sel;
    wire [127:0] ddr_wdata;
    logic [11:0] ddr_wait = '0, display_wait = '0;
    logic [127:0] ddr_data [12], display_data [12];
    logic stall = 0;
    always_ff @(posedge clk) begin
        stall <= $urandom_range(3) == 0;
        ddr_wait <= {ddr_wait[10:0], ddr_cyc && ddr_stb && !stall};
        display_wait <= {display_wait[10:0], display_cyc && display_stb && !stall};
        for (int i = 1; i < 12; i++) begin
            ddr_data[i] <= ddr_data[i - 1];
            display_data[i] <= display_data[i - 1];
        end
        ddr_data[0] <= memory[ddr_addr[23:4]];
        display_data[0] <= memory[display_addr[23:4]];
        if (ddr_cyc && ddr_stb && !stall && ddr_we)
            for (int i = 0; i < 16; i++)
                if (ddr_sel[i]) memory[ddr_addr[23:4]][8 * i +: 8] <= ddr_wdata[8 * i +: 8];
        if (display_stb && !reset)
            check(display_addr[27:23] == 5'h1f || display_addr[27:18] == 10'h3df, "read outside the video memory");
    end

    // The video output and the VGA in front of it

    wire pixel_clk, pixel_reset, display_restart, crt, crt_write;
    hdmi_pkg::video_mode_t video_mode;
    display_pkg::filter_t filter;
    wire [4:0] crt_address;
    wire [15:0] crt_data;
    wire [12:0] cx;
    wire [11:0] cy;
    wire [23:0] rgb;
    logic [15:0] silence [1:0] = '{default: '0};
    video_output hdmi_output (
        .clk, .reset, .ref_clk, .cpu_reset, .io_write(port_write), .io_wdata, .io_rdata(port_rdata),
        .pixel_clk, .pixel_reset, .restart(display_restart), .mode(video_mode),
        .filter, .crt, .crt_write, .crt_address, .crt_data, .underrun,
        .audio_clk(1'b0), .audio_samples(silence), .rgb, .cx, .cy, .hdmi_p(), .hdmi_n(), .hdmi_clk_p(), .hdmi_clk_n()
    );
    vga_display #(.COMBINE_WRITES(1'b1)) dut (
        .clk, .clock_ready(!reset), .cpu_reset, .crtc_start_high(),
        .io_cyc, .io_stb(io_cyc), .io_we(1'b1), .io_timing_port(1'b0), .io_vesa_port(io_vesa), .io_addr, .io_sel(4'hf),
        .io_wdata, .io_ack, .io_stall, .io_rdata,
        .mem_cyc, .mem_stb(mem_cyc), .mem_we(1'b1), .mem_linear(1'b0), .mem_lock(1'b0), .mem_addr, .mem_sel(4'hf),
        .mem_wdata, .mem_stall, .mem_ack, .mem_rdata(),
        .ddr_cyc, .ddr_stb, .ddr_we, .ddr_addr, .ddr_sel, .ddr_wdata, .ddr_stall(stall), .ddr_ack(ddr_wait[11]),
        .ddr_rdata(ddr_data[11]),
        .display_cyc, .display_stb, .display_urgent, .display_addr, .display_stall(stall), .display_ack(display_wait[11]),
        .display_rdata(display_data[11]),
        .pixel_clk, .pixel_reset, .display_restart, .video_mode, .filter, .crt, .crt_write, .crt_address, .crt_data,
        .cx, .cy, .rgb, .underrun, .frame_visible
    );

    task automatic port(input int register, input int value);
        @(posedge clk);
        io_wdata <= {4'(register), 28'(value)};
        port_write <= 1;
        @(posedge clk) port_write <= 0;
        repeat (3) @(posedge clk);
    endtask
    task automatic check_port(input int register, input int value);
        port(0, register);
        check(port_rdata == value, $sformatf("register %0d is %h, not %h", register, port_rdata, value));
    endtask
    task automatic vesa(input int address, input int value);
        @(posedge clk);
        {io_cyc, io_vesa, io_addr, io_wdata} <= {1'b1, 1'b1, 4'(address), 32'(value)};
        do @(posedge clk); while (io_stall);
        {io_cyc, io_vesa} <= '0;
    endtask
    task automatic store(input int address, input int value);
        @(posedge clk);
        {mem_cyc, mem_addr, mem_wdata} <= {1'b1, 21'(address >> 2), 32'(value)};
        do @(posedge clk); while (mem_stall);
        mem_cyc <= 0;
        while (!mem_ack) @(posedge clk);
    endtask

    // The ViRGE's display with the same registers

    virge_pkg::vga_state_t state;
    virge_pkg::ext_config_t config_i;
    always_comb begin
        config_i = '0;
        config_i.cr32 = 8'h40;                      // Rows wrap as on a VGA
        for (int i = 0; i < 5; i++) state.sequencer[i] = dut.registers.sequencer[i];
        for (int i = 0; i < 9; i++) state.graphics[i] = dut.registers.graphics[i];
        for (int i = 0; i < 25; i++) state.crtc[i] = dut.registers.crtc[i];
        for (int i = 0; i < 21; i++) state.attr[i] = dut.registers.attr[i];
        state.misc = dut.registers.misc;
        state.dac_mask = dut.registers.dac_mask;
        state.enabled = dut.registers.video_enabled;
        state.origin = {4'b0, dut.registers.crtc[12], dut.registers.crtc[13]};
    end
    virge_display virge (
        .clk, .vga(state), .cfg(config_i), .primary_control('0), .primary_fb0('0), .primary_fb1('0), .primary_stride('0),
        .buffer_control('0), .primary_size('0), .font_write(1'b0), .font_line('0), .font_sel('0), .font_data('0),
        .request(), .request_ready(1'b0), .request_address(), .request_count(), .reply(1'b0), .reply_data('0), .urgent(),
        .pixel_clk(1'b0), .pixel_reset(1'b1), .cx('0), .cy('0), .pixel_index(), .pixel_color('0), .rgb(), .underrun(),
        .double_clock(), .mode(video_mode), .restart(1'b1), .filter, .crt, .crt_write(1'b0), .crt_address('0),
        .crt_data('0), .vblank(), .read_voodoo(), .voodoo_on(1'b0), .voodoo_width('0), .voodoo_height('0),
        .gamma_write(1'b0), .gamma_address('0), .gamma_data('0), .voodoo_vblank()
    );
    task automatic random_registers;
        dut.registers.subsystem_enable = 1'b1;
        dut.registers.palette_source = $urandom_range(7) != 0;
        for (int i = 0; i < 5; i++) dut.registers.sequencer[i] = 8'($urandom);
        for (int i = 0; i < 9; i++) dut.registers.graphics[i] = 8'($urandom);
        for (int i = 0; i < 25; i++) dut.registers.crtc[i] = 8'($urandom);
        for (int i = 0; i < 21; i++) dut.registers.attr[i] = 8'($urandom);
        dut.registers.dac_mask = 8'($urandom);
        dut.registers.attr[16][0] = dut.registers.graphics[6][0];   // The ViRGE also takes this bit for graphics
        dut.registers.crtc[8][7] = 1'b0;
    endtask

    // Pictures

    typedef enum {CHARACTERS, PLANES, BYTES, WORDS, DWORDS} picture_t;
    picture_t picture;
    int origin, pitch;                              // In bytes of memory
    bit comparing = 0;
    int compared = 0;
    localparam int LEGACY = 24'h7c0000, VESA = 24'h800000;
    function automatic logic [7:0] memory_byte(input int address);
        return memory[address >> 4][8 * (address & 15) +: 8];
    endfunction
    function automatic logic [7:0] expand(input int level, highest);
        return 8'(level * 255 / highest);           // As 86Box does
    endfunction
    function automatic logic [23:0] palette(input logic [7:0] index);
        logic [17:0] color;
        color = dut.registers.dac[index];
        return {expand(int'(color[17:12]), 63), expand(int'(color[11:6]), 63), expand(int'(color[5:0]), 63)};
    endfunction
    function automatic logic [23:0] expected(input int x, y);
        int group;
        logic [7:0] character, attribute, glyph;
        logic [15:0] word;
        logic [3:0] color;
        case (picture)
            CHARACTERS: begin
                group = LEGACY + origin + y / 16 * pitch + x / 8 * 4;
                character = memory_byte(group);
                attribute = memory_byte(group + 1);
                glyph = memory_byte(LEGACY + (int'(character) * 32 + y % 16) * 4 + 2);
                return palette(8'(glyph[7 - x % 8] ? attribute[3:0] : attribute[7:4]));
            end
            PLANES: begin
                group = LEGACY + origin + y * pitch + x / 8 * 4;
                for (int i = 0; i < 4; i++) begin
                    glyph = memory_byte(group + i);
                    color[i] = glyph[7 - x % 8];
                end
                return palette(8'(color));
            end
            BYTES: return palette(memory_byte(VESA + origin + y * pitch + x));
            WORDS: begin
                group = VESA + origin + y * pitch + 2 * x;
                word = {memory_byte(group + 1), memory_byte(group)};
                return {expand(int'(word[15:11]), 31), expand(int'(word[10:5]), 63), expand(int'(word[4:0]), 31)};
            end
            default: begin
                group = VESA + origin + y * pitch + 4 * x;
                return {memory_byte(group + 2), memory_byte(group + 1), memory_byte(group)};
            end
        endcase
    endfunction
    logic [12:0] last_cx;
    logic [11:0] last_cy;
    always @(posedge pixel_clk) begin               // The colour comes a clock after its position
        last_cx <= cx;
        last_cy <= cy;
        if (comparing && last_cx < WIDTH && last_cy < HEIGHT) begin
            compared++;
            check(rgb == expected(int'(last_cx), int'(last_cy)),
                  $sformatf("%s pixel %0d,%0d is %h, not %h", picture.name(), last_cx, last_cy, rgb,
                            expected(int'(last_cx), int'(last_cy))));
        end
    end
    task automatic next_frame;
        @(posedge pixel_clk iff cx == 0 && cy == HEIGHT + 4);
    endtask
    task automatic show(input picture_t shown);
        next_frame();                               // The old settings are still on
        picture = shown;
        next_frame();
        comparing = 1;
        next_frame();
        comparing = 0;
        check(!underrun, "a row came too late");
    endtask

    initial begin
        repeat (10) @(posedge clk);
        reset <= 0;
        repeat (10) @(posedge clk);
        cpu_reset <= 0;
        @(posedge clk iff !display_restart);
        check_port(0, 32'h5600_0001);
        check_port(1, 110 << 13 | 1280);
        check_port(6, 10 << 17 | 297 << 7 | 2);

        for (int i = 0; i < 20_000; i++) begin
            @(posedge clk);
            random_registers();
            repeat (2) @(posedge clk);
            #1;
            if (dut.settings != virge.settings)
                check(0, $sformatf("settings differ: format %0d %0d, difference %h", dut.settings.format,
                                   virge.settings.format, dut.settings ^ virge.settings));
        end

        // Mode set: 160x120 of 260x140
        port(1, 20 << 13 | WIDTH);
        port(2, 260 << 13 | 30);
        port(3, 4 << 12 | HEIGHT);
        port(4, 140 << 12 | 4);
        port(5, 'hc00);
        check_port(1, 110 << 13 | 1280);            // Not yet
        port(6, 10 << 17 | 200 << 7 | 5);
        @(posedge clk iff display_restart);
        @(posedge clk iff !display_restart);
        check_port(0, 32'h5600_0011);
        check_port(1, 20 << 13 | WIDTH);
        check_port(2, 260 << 13 | 30);
        check_port(3, 4 << 12 | HEIGHT);
        check_port(4, 140 << 12 | 4);
        check_port(5, 'hc00);
        check_port(6, 10 << 17 | 200 << 7 | 5);
        port(7, 6);
        check_port(7, 6);
        port(7, 0);

        for (int i = 0; i < 256; i++) dut.registers.dac[i] = 18'($urandom);
        for (int i = 0; i < 1 << 14; i++) memory[(LEGACY >> 4) + i] = {$urandom, $urandom, $urandom, $urandom};
        for (int i = 0; i < 1 << 14; i++) memory[(VESA >> 4) + i] = {$urandom, $urandom, $urandom, $urandom};
        dut.registers.sequencer = '{8'h03, 8'h01, 8'h04, 8'h00, 8'h06};
        dut.registers.graphics = '{0, 0, 0, 0, 0, 0, 8'h04, 8'h0f, 8'hff};
        for (int i = 0; i < 25; i++) dut.registers.crtc[i] = '0;
        dut.registers.crtc[1] = WIDTH / 8 - 1;
        dut.registers.crtc[7] = 8'h10;
        dut.registers.crtc[9] = 8'h4f;
        dut.registers.crtc[10] = 8'h20;
        dut.registers.crtc[12] = 8'h12;             // Start address
        dut.registers.crtc[13] = 8'h35;
        dut.registers.crtc[18] = HEIGHT - 1;
        dut.registers.crtc[19] = 24;                // 48 groups
        dut.registers.crtc[23] = 8'he3;
        dut.registers.crtc[24] = 8'hff;
        for (int i = 0; i < 21; i++) dut.registers.attr[i] = i < 16 ? 8'(i) : i == 18 ? 8'h0f : 8'h00;
        dut.registers.dac_mask = 8'hff;
        dut.registers.palette_source = 1'b1;
        dut.registers.misc = 8'h03;
        origin = 'h1235 * 4;
        pitch = 48 * 4;
        // Only writes through the VGA window reach the display's copy of the fonts
        for (int i = 0; i < 256 * 32; i += 4) store(i, $urandom);
        show(CHARACTERS);
        check(frame_visible, "the frame is not visible");
        dut.registers.graphics[6] = 8'h05;
        dut.registers.crtc[9] = 8'h40;
        dut.registers.attr[16] = 8'h01;
        show(PLANES);

        origin = 'h1236;
        pitch = 'h2c0;
        vesa(1, HEIGHT << 16 | WIDTH);
        vesa(2, pitch);
        vesa(3, origin);
        vesa(0, 1);
        show(BYTES);
        origin = 'h2340;
        vesa(3, origin);
        vesa(0, 2);
        show(WORDS);
        vesa(0, 3);
        show(DWORDS);
        vesa(0, 7);                                 // Blank
        repeat (3) next_frame();
        check(!frame_visible, "the blank frame is visible");
        check(compared == 5 * WIDTH * HEIGHT, "wrong number of pixels");

        // A CPU reset only changes the mode if it has to
        cpu_reset <= 1;
        @(posedge clk iff display_restart);
        @(posedge clk iff !display_restart);
        check_port(0, 32'h5600_0021 | {30'b0, underrun, 1'b0});
        cpu_reset <= 0;
        repeat (2) @(posedge clk);
        check_port(1, 110 << 13 | 1280);
        cpu_reset <= 1;
        repeat (10) @(posedge clk);
        cpu_reset <= 0;
        repeat (100) begin
            @(posedge clk);
            check(!display_restart, "a reset without need");
        end
        $display("%0d pixels compared, %0d errors", compared, errors);
        if (errors != 0) $fatal(1, "FAILED");
        $finish;
    end
    initial #50ms $fatal(1, "Timeout");
endmodule

// Xilinx's parts, as far as the test needs them. The pixel clock is always 50 MHz.
module MMCME2_ADV #(
    parameter real CLKIN1_PERIOD = 0, CLKFBOUT_MULT_F = 0, CLKOUT0_DIVIDE_F = 0,
    parameter int DIVCLK_DIVIDE = 0, CLKOUT1_DIVIDE = 0
) (
    input  wire CLKIN1, CLKIN2, CLKINSEL, CLKFBIN, PWRDWN, RST, DCLK, DEN, DWE, PSCLK, PSEN, PSINCDEC,
    input  wire [6:0] DADDR,
    input  wire [15:0] DI,
    output logic [15:0] DO,
    output logic DRDY = 0, LOCKED = 0,
    output wire CLKFBOUT, CLKFBOUTB, CLKOUT0, CLKOUT0B, CLKOUT1B, CLKOUT2, CLKOUT2B, CLKOUT3, CLKOUT3B, CLKOUT4,
    output wire CLKOUT5, CLKOUT6, CLKINSTOPPED, CLKFBSTOPPED, PSDONE,
    output logic CLKOUT1 = 0
);
    logic [15:0] registers [128];
    always_ff @(posedge DCLK) begin
        CLKOUT1 <= !CLKOUT1 && !RST;
        LOCKED <= !RST;
        DRDY <= DEN;
        DO <= registers[DADDR];
        if (DEN && DWE) registers[DADDR] <= DI;
    end
endmodule
module BUFR #(parameter BUFR_DIVIDE = "", SIM_DEVICE = "") (input wire I, CE, CLR, output wire O);
    assign O = I;
endmodule
module BUFIO (input wire I, output wire O);
    assign O = I;
endmodule
module OBUFDS #(parameter IOSTANDARD = "") (input wire I, output wire O, OB);
    assign {O, OB} = {I, !I};
endmodule
