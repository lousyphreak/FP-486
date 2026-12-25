// The Voodoo's picture on the HDMI output, in place of the ViRGE's (video_virge WITH_VOODOO,
// video_output). Every pixel of every frame is compared:
//
//   - The ViRGE's picture with its hardware cursor before, between and after the Voodoo's. A frame
//     shows one of the two and never a mix, whenever the switch comes.
//   - The Voodoo's picture in the sizes that games use, scaled to the video mode.
//   - Its gamma table, which the ViRGE's picture does not go through.
//   - New buffers in the vertical blanking (vsync on) show whole frames. In the middle of a frame,
//     each row comes from the old or the new buffer, and all rows from some point on from the new.
//
// Memory has no contents of its own: what a read returns depends on its address.
`timescale 1ns / 1ps
module voodoo_display_tb;
    int WIDTH = 1280, HEIGHT = 720;                 // Of the video mode
    localparam logic [27:0] BUFFER = 28'he400000, VRAM = 28'hf800000;
    localparam int CURSOR_X = 37, CURSOR_Y = 21, PATTERN = 'h3e0;       // in KiB

    logic clk = 0, reset = 1, cpu_reset = 1;
    always #5 clk = !clk;

    int errors = 0;
    task automatic check(input bit good, input string what);
        if (!good) begin
            errors++;
            if (errors < 30) $display("FAIL at %0t: %s", $time, what);
        end
    endtask

    // Memory: replies in order, some clocks later

    function automatic logic [31:0] contents(input logic [27:2] address);
        if (address[27:22] == VRAM[27:22] && address[21:10] == PATTERN) return '0;      // The cursor is all background
        return 32'(((64'(address) ^ 64'h5bd1e995) * 64'h9e3779b97f4a7c15) >> 24);
    endfunction
    function automatic logic [127:0] line(input logic [27:4] address);
        for (int i = 0; i < 4; i++) line[32 * i +: 32] = contents({address, 2'(i)});
    endfunction
    wire display_cyc, display_stb, display_urgent;
    wire [27:4] display_addr;
    logic [11:0] display_wait = '0;
    logic [127:0] display_data [12];
    logic stall = 0;
    always_ff @(posedge clk) begin
        stall <= $urandom_range(3) == 0;
        display_wait <= {display_wait[10:0], display_cyc && display_stb && !stall};
        for (int i = 1; i < 12; i++) display_data[i] <= display_data[i - 1];
        display_data[0] <= line(display_addr);
    end

    // The video output with the ViRGE in front of it

    wire pixel_clk, pixel_reset, display_restart, crt, crt_write, underrun;
    hdmi_pkg::video_mode_t video_mode;
    display_pkg::filter_t filter;
    wire [4:0] crt_address;
    wire [15:0] crt_data;
    wire [12:0] cx;
    wire [11:0] cy;
    wire [23:0] rgb;
    logic [15:0] silence [1:0] = '{default: '0};
    logic port_write = 0;
    logic [31:0] port_wdata = '0;
    video_output hdmi_output (
        .clk, .reset, .ref_clk(1'b0), .cpu_reset, .io_write(port_write), .io_wdata(port_wdata), .io_rdata(),
        .pixel_clk, .pixel_reset, .restart(display_restart), .mode(video_mode),
        .filter, .crt, .crt_write, .crt_address, .crt_data, .underrun,
        .audio_clk(1'b0), .audio_samples(silence), .rgb, .cx, .cy, .hdmi_p(), .hdmi_n(), .hdmi_clk_p(), .hdmi_clk_n()
    );
    logic io_cyc = 0, cfg_req = 0;
    wire cfg_ack;
    logic [15:2] io_addr = '0;
    logic [3:0] io_sel = '0;
    logic [31:0] io_wdata = '0;
    wire io_ack, io_stall;
    typedef struct {
        logic voodoo;
        logic [27:4] base;
        logic [10:0] width, height;
    } picture_t;
    picture_t now = '{0, '0, 0, 0};
    logic gamma_write = 0;
    logic [5:0] gamma_address = '0;
    logic [23:0] gamma_data = '0;
    wire voodoo_vblank;
    video_virge #(.WITH_VOODOO(1), .S3D_FIFO(16)) dut (
        .clk, .clock_ready(!reset), .cpu_reset, .crtc_start_high(),
        .io_cyc, .io_stb(io_cyc), .io_we(1'b1), .io_addr, .io_sel, .io_wdata, .io_ack, .io_stall, .io_rdata(),
        .mem_cyc(1'b0), .mem_stb(1'b0), .mem_we(1'b0), .mem_lock(1'b0), .mem_addr('0), .mem_sel('0), .mem_wdata('0),
        .mem_stall(), .mem_ack(), .mem_rdata(),
        .cfg_req, .cfg_we(1'b1), .cfg_reg(6'd1), .cfg_sel(4'h1), .cfg_wdata(32'h3), .cfg_ack, .cfg_rdata(), .irq(),
        .ring_base(), .ring_64k(), .ring_sync(), .ring_synced(1'b0), .ring_fault(1'b0),
        .ddr_cyc(), .ddr_stb(), .ddr_we(), .ddr_addr(), .ddr_sel(), .ddr_wdata(), .ddr_stall(1'b0), .ddr_ack(1'b0), .ddr_rdata('0),
        .display_cyc, .display_stb, .display_urgent, .display_addr, .display_stall(stall), .display_ack(display_wait[11]),
        .display_rdata(display_data[11]),
        .pixel_clk, .pixel_reset, .display_restart, .video_mode, .filter, .crt, .crt_write, .crt_address, .crt_data,
        .cx, .cy, .rgb, .underrun,
        .voodoo_on(now.voodoo), .voodoo_base(now.base), .voodoo_width(now.width), .voodoo_height(now.height),
        .gamma_write, .gamma_address, .gamma_data, .voodoo_vblank
    );

    task automatic outb(input int port, value);
        @(posedge clk);
        {io_cyc, io_addr, io_sel, io_wdata} <= {1'b1, 14'(port >> 2), 4'(1 << (port & 3)), {4{8'(value)}}};
        do @(posedge clk); while (io_stall);
        io_cyc <= 0;
        while (!io_ack) @(posedge clk);
    endtask
    task automatic crtc(input int register, value);
        outb('h3d4, register);
        outb('h3d5, value);
    endtask
    task automatic port(input int register, input int value);
        @(posedge clk);
        port_wdata <= {4'(register), 28'(value)};
        port_write <= 1;
        @(posedge clk) port_write <= 0;
    endtask

    // What the screen has to show

    logic [17:0] palette [256];
    logic [23:0] gamma [33];
    function automatic logic [7:0] expand(input int level, highest);
        return 8'(level * 255 / highest);
    endfunction
    function automatic logic [7:0] corrected(input logic [7:0] value, input int c);
        int lower, upper;
        lower = int'(gamma[value[7:3]][8 * c +: 8]);
        upper = int'(gamma[6'(value[7:3]) + 6'd1][8 * c +: 8]);
        return 8'((lower * (8 - int'(value[2:0])) + upper * int'(value[2:0])) >> 3);
    endfunction
    int left = 160, view_width = 960;                           // 4:3, as high as the screen
    function automatic logic [23:0] expected(input picture_t p, input int x, y);
        int sx, sy;
        logic [31:0] word;
        logic [15:0] color;
        logic [7:0] index;
        if (x < left || x >= left + view_width) return '0;
        if (p.voodoo) begin
            sx = (x - left) * int'(p.width) / view_width;
            sy = y * int'(p.height) / HEIGHT;
            word = contents(26'(({p.base, 4'b0} + 28'(2048 * sy + 2 * sx)) >> 2));
            color = sx[0] ? word[31:16] : word[15:0];
            return {corrected(expand(int'(color[15:11]), 31), 2), corrected(expand(int'(color[10:5]), 63), 1),
                    corrected(expand(int'(color[4:0]), 31), 0)};
        end
        sx = (x - left) * 320 / view_width;
        sy = y * 200 / HEIGHT;
        word = contents(26'((VRAM + 28'(320 * sy + sx)) >> 2));
        index = word[8 * (sx & 3) +: 8];
        // Its rows count scan lines, of which there are two for each row
        if (sx >= CURSOR_X && sx < CURSOR_X + 64 && 2 * sy >= CURSOR_Y && 2 * sy < CURSOR_Y + 64) index = 0;
        return {expand(int'(palette[index][17:12]), 63), expand(int'(palette[index][11:6]), 63), expand(int'(palette[index][5:0]), 63)};
    endfunction

    // The picture that a frame has to show is the one at the end of voodoo_vblank. With torn, now
    // may have another base than that.
    picture_t shown = '{0, '0, 0, 0};
    bit comparing = 0, torn = 0, changed_row;
    int compared = 0, frames = 0, frames_voodoo = 0, old_rows, new_rows, last_row;
    logic last_vblank = 0;
    always @(posedge clk) begin
        last_vblank <= voodoo_vblank;
        if (last_vblank && !voodoo_vblank && !display_restart) shown <= now;
    end
    logic [12:0] last_cx;
    logic [11:0] last_cy;
    wire [23:0] want = expected(shown, int'(last_cx), int'(last_cy));
    picture_t other;
    always_comb begin
        other = shown;
        other.base = now.base;
    end
    always @(posedge pixel_clk) begin
        last_cx <= cx;                              // The colour comes a clock after its position
        last_cy <= cy;
        if (comparing && int'(last_cx) < WIDTH && int'(last_cy) < HEIGHT) begin
            compared++;
            if (!torn)
                check(rgb == want, $sformatf("voodoo %0d %0dx%0d pixel %0d,%0d is %h, not %h", shown.voodoo,
                                             shown.width, shown.height, last_cx, last_cy, rgb, want));
            else begin
                check(rgb == want && !changed_row || rgb == expected(other, int'(last_cx), int'(last_cy)),
                      $sformatf("pixel %0d,%0d is %h: neither the old buffer nor the new one", last_cx, last_cy, rgb));
                if (last_cx == WIDTH / 2) begin
                    if (rgb == want) old_rows++;
                    else begin
                        new_rows++;
                        changed_row <= 1;           // From here on, only the new one
                    end
                end
            end
        end
        if (comparing && cx == 0 && int'(cy) == HEIGHT) begin
            frames++;
            frames_voodoo += int'(shown.voodoo);
            check(!underrun, "a row came too late");
        end
    end

    task automatic frame_end;
        @(posedge pixel_clk iff cx == 0 && int'(cy) == HEIGHT + 1);
        @(posedge clk);
    endtask
    task automatic middle(input int row);
        @(posedge pixel_clk iff cx == 5 && cy == row);
        @(posedge clk);
    endtask
    // The same picture through a mode of the ViRGE, or a size and a buffer of the Voodoo
    task automatic virge_picture;
        now.voodoo <= 0;
    endtask
    task automatic voodoo_picture(input int width, height, buffer);
        now <= '{1, 24'((BUFFER + 28'(buffer * 'h180000)) >> 4), 11'(width), 11'(height)};
    endtask
    task automatic load_gamma(input bit random);
        for (int i = 0; i < 33; i++) begin
            gamma[i] = random ? 24'($urandom) : {3{i == 32 ? 8'hff : 8'(8 * i)}};
            if (random) begin
                @(posedge clk);
                {gamma_write, gamma_address, gamma_data} <= {1'b1, 6'(i), gamma[i]};
            end
        end
        @(posedge clk);                             // Not an entry
        {gamma_write, gamma_address, gamma_data} <= {random, 6'(33 + $urandom_range(30)), 24'($urandom)};
        @(posedge clk) gamma_write <= 0;
    endtask

    int sizes [7][2] = '{'{640, 480}, '{512, 384}, '{800, 600}, '{320, 200}, '{320, 240}, '{640, 400}, '{1024, 768}};
    // 800x450 of 880x465, 3 times as fast as 720p
    task automatic small_mode;
        port(1, 10 << 13 | 800);
        port(2, 880 << 13 | 40);
        port(3, 4 << 12 | 450);
        port(4, 465 << 12 | 4);
        port(5, 'hc00);
        port(6, 10 << 17 | 200 << 7 | 5);
        @(posedge clk iff display_restart);
        @(posedge clk iff !display_restart);
        {WIDTH, HEIGHT, left, view_width} = {32'd800, 32'd450, 32'd100, 32'd600};
    endtask

    // The parts of the test, each in a run of its own

    task automatic switches;
        // To the Voodoo and back in the middle of a frame
        middle(200);
        voodoo_picture(640, 480, 0);
        frame_end();
        check(frames_voodoo == 0, "the switch came too early");
        frame_end();
        check(frames_voodoo == 1, "the switch came too late");
        middle(300);
        virge_picture();
        frame_end();
        frame_end();
        check(frames_voodoo == 2, "the switch back did not come with the frame");
        // Also with a gamma table loaded while the ViRGE is on, and in the blanking
        load_gamma(1);
        voodoo_picture(640, 480, 1);
        frame_end();
        virge_picture();
        frame_end();
        check(frames_voodoo == 3, "a switch in the blanking did not come with the frame");
    endtask
    // Each size in another buffer
    task automatic some_sizes(input int first, last);
        for (int i = first; i <= last; i++) begin
            voodoo_picture(sizes[i][0], sizes[i][1], i % 3);
            frame_end();
            load_gamma(1);
        end
    endtask
    // Buffers change as soon as voodoo_vblank comes, and late in it
    task automatic vsync;
        for (int i = 0; i < 3; i++) begin
            @(posedge clk iff voodoo_vblank);
            if (i == 1) repeat (2000) @(posedge clk);
            check(voodoo_vblank, "voodoo_vblank is too short");
            voodoo_picture(640, 480, i);
            frame_end();
        end
    endtask
    // Buffers change while they are shown
    task automatic no_vsync;
        voodoo_picture(640, 480, 0);
        frame_end();
        for (int i = 0; i < 3; i++) begin
            {old_rows, new_rows, changed_row} = '0;
            torn = 1;
            middle(50 + 150 * i);
            now.base <= 24'((BUFFER + 28'((i + 1) % 3 * 'h180000)) >> 4);
            frame_end();
            $display("new buffer in line %0d: %0d lines from the old one, %0d from the new one", 50 + 150 * i, old_rows, new_rows);
            check(old_rows >= 50 + 150 * i && old_rows < 54 + 150 * i, "the new buffer does not count from the next row on");
            torn = 0;
            frame_end();
        end
    endtask
    // Black as long as there is no size. And a reset of the PC in the meantime.
    task automatic no_size;
        comparing = 0;
        voodoo_picture(0, 0, 0);
        repeat (2) frame_end();
        middle(200);
        repeat (1000) begin
            @(posedge pixel_clk);
            check(rgb == 0, "a picture without a size is not black");
        end
        cpu_reset <= 1;
        now.voodoo <= 0;
        repeat (10) @(posedge clk);
        cpu_reset <= 0;                             // Back to 720p
        @(posedge clk iff display_restart);
        @(posedge clk iff !display_restart);
        {WIDTH, HEIGHT, left, view_width} = {32'd1280, 32'd720, 32'd160, 32'd960};
        voodoo_picture(320, 240, 2);
        frame_end();
        comparing = 1;
        frame_end();
    endtask

    int part = 1;
    logic [7:0] registers [25] = '{8'h5f, 8'h27, 8'h50, 8'h82, 8'h54, 8'h80, 8'hbf, 8'h1f, 8'h00, 8'h41, 8'h20, 8'h00, 8'h00,
                                   8'h00, 8'h00, 8'h00, 8'h9c, 8'h8e, 8'h8f, 8'h28, 8'h40, 8'h96, 8'hb9, 8'he3, 8'hff};
    initial begin
        void'($value$plusargs("part=%d", part));
        load_gamma(0);                              // As it is at power-up
        repeat (10) @(posedge clk);
        reset <= 0;
        repeat (10) @(posedge clk);
        cpu_reset <= 0;
        @(posedge clk iff !display_restart);

        // The ViRGE: 320x200 with 256 colours in linear memory, with the hardware cursor
        if (part != 2) small_mode();
        cfg_req <= 1;                               // I/O and memory on
        @(posedge clk iff cfg_ack);
        cfg_req <= 0;
        outb('h3c3, 1);
        outb('h3c2, 'h63);
        outb('h3c4, 0); outb('h3c5, 3);
        outb('h3c4, 1); outb('h3c5, 1);
        outb('h3c4, 4); outb('h3c5, 'he);
        outb('h3ce, 5); outb('h3cf, 'h40);
        outb('h3ce, 6); outb('h3cf, 5);
        crtc('h11, 0);
        for (int i = 0; i < 25; i++) crtc(i, int'(registers[i]));
        crtc('h38, 'h48);
        crtc('h39, 'ha5);
        crtc('h31, 8);
        crtc('h3a, 'h10);
        crtc('h46, 0); crtc('h47, CURSOR_X);
        crtc('h49, CURSOR_Y);
        crtc('h4c, PATTERN >> 8); crtc('h4d, PATTERN & 'hff);
        crtc('h4e, 0); crtc('h4f, 0);
        crtc('h48, 0);
        crtc('h45, 1);
        dut.core.vga_regs.attr[16] = 8'h41;
        dut.core.vga_regs.palette_source = 1'b1;
        outb('h3c6, 'hff);
        outb('h3c8, 0);
        for (int i = 0; i < 256; i++) begin
            palette[i] = 18'($urandom);
            outb('h3c9, int'(palette[i][17:12]));
            outb('h3c9, int'(palette[i][11:6]));
            outb('h3c9, int'(palette[i][5:0]));
        end
        repeat (2) frame_end();
        comparing = 1;
        frame_end();
        check(!shown.voodoo, "the Voodoo's picture is on after a reset");

        case (part)
            1: switches();
            2: some_sizes(0, 0);                    // In 720p, the others in the small mode
            3: some_sizes(1, 6);
            4: vsync();
            5: no_vsync();
            default: no_size();
        endcase
        $display("part %0d: %0d frames, %0d of the Voodoo, %0d pixels compared, %0d errors", part, frames, frames_voodoo, compared, errors);
        if (errors != 0) $fatal(1, "FAILED");
        $finish;
    end
    initial #2s $fatal(1, "Timeout");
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
