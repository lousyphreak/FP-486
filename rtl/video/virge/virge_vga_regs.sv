// VGA register file, DAC and CRTC timing of the ViRGE, adapted from
// rtl/video/vga_registers.sv (the board's VGA core, left unchanged there).
//
// Port accesses arrive one byte at a time from the core's command path
// (writes, in order) or read path. Ports are normalised for mono emulation
// as in virge_regs: with misc bit 0 clear, 3Bxh is answered as 3Dxh and the
// colour addresses are not decoded. The extended registers (SR08 and up,
// CR19 and up) live in virge_regs; this file answers the rest:
//   3C0h/3C1h attribute controller, 3C2h misc output / input status 0,
//   3C3h video subsystem enable, 3C5h SR00-SR04, 3C6h-3C9h DAC,
//   3CAh/3CCh feature control and misc output reads, 3CEh/3CFh graphics
//   controller, 3D5h CR00-CR18, 3DAh input status 1 / feature control.
//
// Locks (databook 16, 18-4, 18-6): CR11 bit 7 protects CR00-CR07 except
// CR07 bit 4 (and bits 1 and 6 when CR33 bit 1 is set); CR35 bits 4 and 5
// lock the vertical and horizontal timing registers; CR33 bits 4 and 6 lock
// the DAC and the palette/border registers.
//
// The CRTC counts character clocks at the programmed dot clock (25.175 or
// 28.322 MHz, or the DCLK PLL, SR12/SR13) to give the status bits, the
// vertical retrace interrupt (CR11 bits 5-4, gated by CR32 bit 4 at INTA#)
// and the start-address latch at vertical retrace.
//
// The retrace is the HDMI output's. The picture leaves at HDMI's own rate,
// and a program that shows a new frame buffer at the retrace draws into the
// old one right after it, so HDMI must be done with the old one by then.
// At the start of HDMI's vertical blanking the CRTC therefore goes to its
// own retrace line: a mode faster than HDMI has waited for it on the line
// before, a slower one skips the rest of its lines. With emulate_refresh,
// modes faster than HDMI keep their own rate instead (VGA's 70 Hz), for
// programs that take their speed from it; their retraces then fall anywhere
// in the HDMI frame.
module virge_vga_regs #(
    parameter int CLK_HZ = 100_000_000
) (
    input  wire clk, reset,
    input  virge_pkg::ext_config_t cfg,
    input  wire io_write, io_read,
    input  wire [9:0] io_port,
    input  wire [7:0] io_wdata,
    output logic io_hit,
    output logic [7:0] io_rdata,
    input  wire [31:0] latches,
    output virge_pkg::vga_aperture_t aperture,
    output virge_pkg::vga_state_t state,
    input  wire double_clock,           // a 15/16 bpp display
    input  wire hdmi_vblank,            // HDMI's vertical blanking
    input  wire emulate_refresh,        // modes faster than HDMI keep their rate
    output logic vsync_event,
    output logic vga_irq,
    // DAC lookup for the display, in its clock domain.
    input  wire pixel_clk,
    input  wire [7:0] pixel_index,
    output logic [17:0] pixel_color
);
    import virge_pkg::*;
    logic [7:0] sequencer [5], graphics [16], crtc [25], attr [21];
    logic [7:0] seq_index, gfx_index, crtc_index;
    logic [4:0] attr_index;
    logic attr_data, palette_source, subsystem_enable;
    logic [7:0] misc, feature_control;

    // Mono emulation moves the CRTC from 3Dxh to 3Bxh.
    wire [9:0] port = (io_port[9:4] == 6'h3B || io_port[9:4] == 6'h3D) && !misc[0] ?
                      io_port ^ 10'h060 : io_port;

    // ------------------------------------------------------------------ DAC
    (* ram_style = "block" *) logic [17:0] dac [256];
    logic [7:0] dac_mask, dac_addr;
    logic [1:0] dac_status, dac_pos;
    logic [5:0] dac_red, dac_green;
    logic [17:0] dac_zero;              // entry 0, for the monitor sense
    always_ff @(posedge pixel_clk)
        pixel_color <= dac[pixel_index];
    wire dac_locked = cfg.cr33[4];
    wire dac_store = !reset && io_write && port == 10'h3C9 && dac_pos == 2 && !dac_locked;
    logic [17:0] dac_entry;
    // The read address runs one ahead of the entry being read (86Box,
    // IBM VGA): 3C7h = n sets it to n + 1.
    always_ff @(posedge clk) begin
        if (dac_store)
            dac[dac_addr] <= {dac_red, dac_green, io_wdata[5:0]};
        else
            dac_entry <= dac[dac_addr - 1'b1];
    end

    // ------------------------------------------------------------ CRTC timing
    wire [8:0] htotal = {cfg.cr5d[0], crtc[0]} + 9'd5;
    wire [8:0] hdisplay = {cfg.cr5d[1], crtc[1]};
    wire [10:0] vtotal = {cfg.cr5e[0], crtc[7][5], crtc[7][0], crtc[6]} + 11'd2;
    wire [10:0] vdisplay = {cfg.cr5e[1], crtc[7][6], crtc[7][1], crtc[5'h12]};
    wire [10:0] vretrace_start = {cfg.cr5e[4], crtc[7][7], crtc[7][2], crtc[5'h10]};

    // Character clock rate: dot clock / (dots per character) without a
    // divide. Each clock adds the dot frequency's numerator; a character
    // passes when the sum reaches CLK_HZ times the denominator.
    //   fixed:  f = 25.175 or 28.322 MHz
    //   PLL:    f = 14.31818 MHz * (M + 2) / ((N + 2) * 2^R)   (databook 9-1)
    // At 15 and 16 bpp a character is 8 bytes, 4 pixels of one dot clock each:
    // S3's BIOS and drivers program twice the horizontal counts at the same
    // dot clock, so the characters pass twice as fast.
    // The products change only with the registers, so they are computed in
    // three registered steps, one multiply each.
    localparam longint FREF = 14_318_180;
    logic [39:0] dot_numerator, char_numerator;
    logic [47:0] char_denominator;
    logic [7:0] pll_m;
    logic [5:0] dots_per_char;
    logic [8:0] pll_divider;            // (N + 2) * 2^R
    logic pll_clock, high_clock;
    logic [15:0] char_divider;          // dots per character, times the PLL divider
    always_ff @(posedge clk) begin
        pll_m <= {1'b0, cfg.sr13[6:0]} + 8'd2;
        pll_divider <= 9'({1'b0, cfg.sr12[4:0]} + 6'd2) << cfg.sr12[6:5];
        // Dots per character, halved dot clock (SR01 bit 3), doubled
        // horizontal counter (CR43 bit 7) and DCLK/2 (SR15 bit 4).
        dots_per_char <= (sequencer[1][0] ? 6'd8 : 6'd9) << (sequencer[1][3] + cfg.cr43[7] + cfg.sr15[4]);
        pll_clock <= misc[3:2] == 2'b11;
        high_clock <= misc[2];

        char_divider <= 16'(dots_per_char) * (pll_clock ? 16'(pll_divider) : 16'd1);
        dot_numerator <= pll_clock ? 40'(FREF) * 40'(pll_m) : high_clock ? 40'd28_322_000 : 40'd25_175_000;

        char_denominator <= 48'(CLK_HZ) * 48'(char_divider);
        char_numerator <= double_clock ? dot_numerator << 1 : dot_numerator;
    end

    logic [47:0] dot_phase;
    logic [8:0] hchar;
    logic [10:0] vline;
    logic v_retrace, irq_pending;
    logic [19:0] active_origin;
    wire video_enabled = subsystem_enable && palette_source && !sequencer[1][5] && &sequencer[0][1:0];
    wire display_disabled = hchar > hdisplay || vline > vdisplay;
    wire [19:0] start_address = {cfg.display_start_high, crtc[5'h0c], crtc[5'h0d]};
    wire char_tick = dot_phase + 48'(char_numerator) >= char_denominator;
    wire line_end = char_tick && hchar + 1'b1 >= htotal;
    // The next line, a clock behind vline: lines last many clocks.
    logic [10:0] new_vline;
    logic retrace_line, has_retrace;
    always_ff @(posedge clk) begin
        new_vline <= vline + 1'b1 >= vtotal ? 11'b0 : vline + 1'b1;
        retrace_line <= (vline + 1'b1 >= vtotal ? 11'b0 : vline + 1'b1) == vretrace_start;
        has_retrace <= vretrace_start < vtotal;
    end

    // Retrace with HDMI's vertical blanking, or at the mode's own rate.
    // faster: the mode got to its retrace line by itself within 1/66 s of
    // the last retrace, between VGA's 60 Hz and 70 Hz modes. While it waits
    // there for HDMI, only the first arrival counts.
    localparam int FASTER_CLOCKS = CLK_HZ / 66;
    logic [$clog2(FASTER_CLOCKS+1)-1:0] since_retrace;
    logic arrived, faster, vblank_q, vblank_waiting;
    wire retrace_late = 32'(since_retrace) == FASTER_CLOCKS;
    wire locked = !(emulate_refresh && faster);
    wire retrace_begins = line_end && has_retrace && (locked ? vblank_waiting : retrace_line);
    always_ff @(posedge clk) begin
        vblank_q <= hdmi_vblank;
        if (reset) begin
            since_retrace <= '0;
            arrived <= 1'b0;
            faster <= 1'b0;
            vblank_waiting <= 1'b0;
        end else begin
            if (retrace_begins || !locked || !has_retrace) vblank_waiting <= 1'b0;
            else if (hdmi_vblank && !vblank_q) vblank_waiting <= 1'b1;
            if (retrace_begins) since_retrace <= '0;
            else if (!retrace_late) since_retrace <= since_retrace + 1'b1;
            // A retrace HDMI brought on early says nothing.
            if (line_end && !arrived && (retrace_line || (retrace_begins && retrace_late)))
                faster <= !retrace_late;
            if (retrace_begins) arrived <= 1'b0;
            else if (line_end && retrace_line) arrived <= 1'b1;
        end
    end

    always_ff @(posedge clk) begin
        vsync_event <= 1'b0;
        if (reset) begin
            dot_phase <= '0;
            hchar <= '0;
            vline <= '0;
            v_retrace <= 1'b0;
            active_origin <= '0;
        end else if (char_tick) begin
            dot_phase <= dot_phase + 48'(char_numerator) - char_denominator;
            if (line_end) begin
                hchar <= '0;
                // Locked to HDMI, the line before the retrace lasts until
                // HDMI's vertical blanking.
                if (retrace_begins) vline <= vretrace_start;
                else if (!(locked && retrace_line)) vline <= new_vline;
                if (retrace_begins) begin
                    v_retrace <= 1'b1;
                    vsync_event <= 1'b1;
                    // The display start address takes effect at retrace.
                    active_origin <= start_address;
                end else if (new_vline[3:0] == crtc[5'h11][3:0])
                    v_retrace <= 1'b0;
            end else
                hchar <= hchar + 1'b1;
        end else
            dot_phase <= dot_phase + 48'(char_numerator);
    end

    // Vertical retrace interrupt: CR11 bit 4 clear holds it cleared, bit 5
    // set keeps it off INTA# (input status 0 bit 7 still shows it).
    always_ff @(posedge clk) begin
        if (reset || !crtc[5'h11][4])
            irq_pending <= 1'b0;
        else if (retrace_begins)
            irq_pending <= 1'b1;
        vga_irq <= !reset && irq_pending && !crtc[5'h11][5];
    end

    // ------------------------------------------------------------ outputs
    assign aperture.ram_enable = misc[1] && subsystem_enable;
    assign aperture.chain4 = sequencer[4][3];
    assign aperture.odd_even_write = !sequencer[4][2];
    assign aperture.odd_even_read = graphics[5][4];
    assign aperture.byte_addressing = crtc[5'h17][6] && !crtc[5'h14][6];
    assign aperture.chain_odd_even = graphics[6][1];
    assign aperture.window_select = graphics[6][3:2];
    assign aperture.read_plane = graphics[4][1:0];
    assign aperture.write_mode = graphics[5][1:0];
    assign aperture.alu_op = graphics[3][4:3];
    assign aperture.read_compare = graphics[5][3];
    assign aperture.rotate = graphics[3][2:0];
    assign aperture.plane_enable = sequencer[2][3:0];
    assign aperture.set_reset = graphics[0][3:0];
    assign aperture.enable_set_reset = graphics[1][3:0];
    assign aperture.color_compare = graphics[2][3:0];
    assign aperture.color_care = graphics[7][3:0];
    assign aperture.bit_mask = graphics[8];

    always_comb begin
        for (int i = 0; i < 5; i++) state.sequencer[i] = sequencer[i];
        for (int i = 0; i < 9; i++) state.graphics[i] = graphics[i];
        for (int i = 0; i < 25; i++) state.crtc[i] = crtc[i];
        for (int i = 0; i < 21; i++) state.attr[i] = attr[i];
        state.misc = misc;
        state.dac_mask = dac_mask;
        state.enabled = video_enabled;
        state.origin = active_origin;
    end

    // ------------------------------------------------------------- reads
    // Monitor sense (input status 0 bit 4): 1 unless DAC entry 0 is bright
    // enough, its three components summed (86Box's ViRGE).
    wire [7:0] dac_sum = 8'(dac_zero[17:12]) + 8'(dac_zero[11:6]) + 8'(dac_zero[5:0]);
    wire sense = dac_sum < 8'h4E;
    // Input status 1 bits 5-4 feed back two colour outputs of the attribute
    // controller, chosen by AR12 bits 5-4; this reads palette register 0.
    logic [1:0] diagnostic;
    always_comb begin
        case (attr[18][5:4])
            2'd0: diagnostic = {attr[0][2], attr[0][0]};
            2'd1: diagnostic = {attr[0][5], attr[0][4]};
            2'd2: diagnostic = {attr[0][3], attr[0][1]};
            default: diagnostic = {attr[0][7], attr[0][6]};
        endcase
    end

    always_comb begin
        io_hit = 1'b1;
        io_rdata = 8'hFF;
        case (port)
            10'h3C0: io_rdata = {2'b00, palette_source, attr_index};
            // AR15h-AR1Fh do not exist and read FFh (86Box's ViRGE).
            10'h3C1: io_rdata = attr_index <= 5'd20 ? attr[attr_index] : 8'hFF;
            10'h3C2: io_rdata = {irq_pending, 2'b00, sense, 4'b0000};
            10'h3C3: io_rdata = {7'b0, subsystem_enable};
            10'h3C5: if (seq_index < 8'd5) io_rdata = sequencer[seq_index[2:0]];
                     else io_hit = 1'b0;
            10'h3C6: io_rdata = dac_mask;
            10'h3C7: io_rdata = {6'b0, dac_status};
            10'h3C8: io_rdata = dac_addr;
            10'h3C9: begin
                case (dac_pos)
                    0: io_rdata = {2'b00, dac_entry[17:12]};
                    1: io_rdata = {2'b00, dac_entry[11:6]};
                    default: io_rdata = {2'b00, dac_entry[5:0]};
                endcase
            end
            10'h3CA: io_rdata = feature_control;
            10'h3CC: io_rdata = misc;
            10'h3CE: io_rdata = gfx_index;
            // GRF8h-GRFBh read the latches.
            10'h3CF: io_rdata = gfx_index[7:2] == 6'b111110 ? latches[gfx_index[1:0]*8 +: 8] :
                                graphics[gfx_index[3:0]];
            10'h3D5: if (crtc_index < 8'd25) io_rdata = crtc[crtc_index[4:0]];
                     else io_hit = 1'b0;
            10'h3DA: io_rdata = {2'b00, diagnostic, v_retrace, 1'b1, 1'b0, display_disabled};
            default: io_hit = 1'b0;
        endcase
    end

    // ------------------------------------------------------------ writes
    wire prot = crtc[5'h11][7];
    wire lock_v = cfg.cr35[4], lock_h = cfg.cr35[5];
    logic [7:0] crtc_mask;
    always_comb begin
        crtc_mask = 8'hFF;
        case (crtc_index)
            8'h00, 8'h01, 8'h02, 8'h03, 8'h04, 8'h05: if (prot || lock_h) crtc_mask = 8'h00;
            8'h06: if (prot || lock_v) crtc_mask = 8'h00;
            8'h07: begin
                if (prot) crtc_mask &= cfg.cr33[1] ? 8'h52 : 8'h10;
                if (lock_v) crtc_mask &= 8'h52;
            end
            8'h09: if (lock_v) crtc_mask = 8'hDF;
            8'h10, 8'h15, 8'h16: if (lock_v) crtc_mask = 8'h00;
            8'h11: if (lock_v) crtc_mask = 8'hF0;
            8'h17: if (lock_h) crtc_mask = 8'hFB;
            default: ;
        endcase
    end
    wire palette_locked = cfg.cr33[6] && (attr_index < 5'h10 || attr_index == 5'h11);

    always_ff @(posedge clk) begin
        if (reset) begin
            misc <= '0;
            seq_index <= '0;
            gfx_index <= '0;
            crtc_index <= '0;
            attr_index <= '0;
            feature_control <= '0;
            attr_data <= 1'b0;
            palette_source <= 1'b0;
            subsystem_enable <= 1'b0;
            dac_mask <= 8'hFF;
            dac_addr <= '0;
            dac_status <= '0;
            dac_pos <= '0;
            dac_zero <= '0;
            for (int i = 0; i < 5; i++) sequencer[i] <= '0;
            for (int i = 0; i < 16; i++) graphics[i] <= '0;
            for (int i = 0; i < 25; i++) crtc[i] <= '0;
            for (int i = 0; i < 21; i++) attr[i] <= '0;
        end else begin
            if (io_read) begin
                if (port == 10'h3DA)
                    attr_data <= 1'b0;
                if (port == 10'h3C9) begin
                    dac_pos <= dac_pos == 2 ? 2'd0 : dac_pos + 1'b1;
                    if (dac_pos == 2) dac_addr <= dac_addr + 1'b1;
                end
            end
            if (io_write)
                case (port)
                    10'h3C0, 10'h3C1: begin
                        attr_data <= !attr_data;
                        if (!attr_data) begin
                            attr_index <= io_wdata[4:0];
                            palette_source <= io_wdata[5];
                        end else if (attr_index <= 5'd20 && !palette_locked)
                            attr[attr_index] <= io_wdata;
                    end
                    10'h3C2: misc <= io_wdata;
                    10'h3C3: subsystem_enable <= io_wdata[0];
                    10'h3C4: seq_index <= io_wdata;
                    10'h3C5: if (seq_index < 8'd5) sequencer[seq_index[2:0]] <= io_wdata;
                    10'h3C6: if (!dac_locked) dac_mask <= io_wdata;
                    10'h3C7, 10'h3C8: if (!dac_locked) begin
                        dac_addr <= io_wdata + {7'b0, port[0]};
                        dac_status <= port[1:0];
                        dac_pos <= '0;
                    end
                    10'h3C9: if (!dac_locked) begin
                        case (dac_pos)
                            0: dac_red <= io_wdata[5:0];
                            1: dac_green <= io_wdata[5:0];
                            default: begin
                                dac_addr <= dac_addr + 1'b1;
                                if (dac_addr == 8'h00) dac_zero <= {dac_red, dac_green, io_wdata[5:0]};
                            end
                        endcase
                        dac_pos <= dac_pos == 2 ? 2'd0 : dac_pos + 1'b1;
                    end
                    10'h3CE: gfx_index <= io_wdata;
                    10'h3CF: graphics[gfx_index[3:0]] <= io_wdata;
                    10'h3D4: crtc_index <= io_wdata;
                    10'h3D5: if (crtc_index < 8'd25)
                        crtc[crtc_index[4:0]] <= (crtc[crtc_index[4:0]] & ~crtc_mask) | (io_wdata & crtc_mask);
                    10'h3DA: feature_control <= io_wdata;
                    default: ;
                endcase
        end
    end
endmodule
