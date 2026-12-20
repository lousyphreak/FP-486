module vga_registers #(parameter int WB_HZ = 100_000_000) (
    input  wire clk, reset, pixel_clk,
    input  wire legacy_refresh, hdmi_vblank,
    input  wire cyc, stb, we,
    input  wire [5:2] addr,
    input  wire [3:0] sel,
    input  wire [31:0] wdata,
    output logic ack,
    output wire [7:0] crtc_start_high,
    output logic [31:0] rdata,
    output vga_types::aperture_config_t aperture,
    output vga_types::display_config_t display,
    input  wire [7:0] pixel_index,
    output logic [17:0] pixel_color
);
    import vga_types::*;
    logic [7:0] sequencer [5], graphics [9], crtc [25], attr [21];
    assign crtc_start_high = crtc[12];
    logic [2:0] seq_index;
    logic [3:0] gfx_index;
    logic [4:0] crtc_index, attr_index;
    logic attr_data, palette_source, subsystem_enable;
    logic [7:0] misc;
    logic [1:0] feature_control;

    (* ram_style = "block" *) logic [17:0] dac [256];
    logic [7:0] dac_mask, dac_read, dac_write;
    logic [1:0] dac_read_component, dac_write_component;
    logic [5:0] dac_red, dac_green;
    logic dac_reading;
    always_ff @(posedge pixel_clk)
        pixel_color <= dac[pixel_index];

    // Keep VGA horizontal timing and the original vertical timing for compatibility.
    localparam int DOT_PHASE_BITS = $clog2(WB_HZ);
    logic [DOT_PHASE_BITS-1:0] dot_phase;
    wire [DOT_PHASE_BITS:0] dot_sum = {1'b0, dot_phase} +
        (misc[2] ? (DOT_PHASE_BITS+1)'(28_322_000) : (DOT_PHASE_BITS+1)'(25_175_000));
    logic [3:0] dot;
    logic [8:0] hchar;
    logic [10:0] vline;
    logic v_retrace, half_dot;
    logic [15:0] active_origin;
    wire [8:0] htotal = {1'b0, crtc[0]} + 9'd5;
    wire [10:0] vtotal = {1'b0, crtc[7][5], crtc[7][0], crtc[6]} + 11'd2;
    wire [9:0] vdisplay = {crtc[7][6], crtc[7][1], crtc[5'h12]};
    wire [9:0] vretrace_start = {crtc[7][7], crtc[7][2], crtc[5'h10]};
    wire [10:0] new_vline = vline + 1'b1 >= vtotal ? 11'b0 : vline + 1'b1;
    wire video_enabled = subsystem_enable && palette_source && !sequencer[1][5] && &sequencer[0][1:0];
    wire vertical_blank = legacy_refresh ? vline > {1'b0, vdisplay} : hdmi_vblank;
    wire vertical_retrace = legacy_refresh ? v_retrace : hdmi_vblank;
    wire display_disabled = !video_enabled || hchar > {1'b0, crtc[1]} || vertical_blank;

    always_ff @(posedge clk) begin
        if (reset) begin
            dot_phase <= '0;
            dot <= '0;
            hchar <= '0;
            vline <= '0;
            v_retrace <= 1'b0;
            active_origin <= '0;
            half_dot <= 1'b0;
        end else if (dot_sum >= (DOT_PHASE_BITS+1)'(WB_HZ)) begin
            dot_phase <= DOT_PHASE_BITS'(dot_sum - (DOT_PHASE_BITS+1)'(WB_HZ));
            half_dot <= !half_dot;
            if (!sequencer[1][3] || half_dot) begin
                if (dot == (sequencer[1][0] ? 4'd7 : 4'd8)) begin
                    dot <= '0;
                    if (hchar + 1'b1 >= htotal) begin
                        hchar <= '0;
                        vline <= new_vline;
                        if (new_vline == {1'b0, vretrace_start}) begin
                            v_retrace <= 1'b1;
                            active_origin <= {crtc[5'h0c], crtc[5'h0d]};
                        end else if (new_vline[3:0] == crtc[5'h11][3:0])
                            v_retrace <= 1'b0;
                    end else
                        hchar <= hchar + 1'b1;
                end else
                    dot <= dot + 1'b1;
            end
        end else
            dot_phase <= DOT_PHASE_BITS'(dot_sum);
    end

    assign aperture.ram_enable = misc[1] && subsystem_enable;
    assign aperture.extended_memory = sequencer[4][1];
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

    assign display.vesa = '0;
    assign display.format = !graphics[6][0] ? TEXT : graphics[5][6] ? INDEXED :
                            (graphics[5][5] || !crtc[5'h17][0]) ? CGA : PLANAR;
    assign display.enable_display = video_enabled;
    assign display.eight_dots = sequencer[1][0];
    assign display.double_scan = crtc[9][7];
    assign display.blink = attr[16][3];
    assign display.line_graphics = attr[16][2];
    assign display.cga_1bpp = !graphics[5][5];
    assign display.cga_interlace = !crtc[5'h17][0];
    assign display.reset_split_pan = attr[16][5];
    assign display.select_palette_high = attr[16][7];
    assign display.columns = crtc[1] + 1'b1;
    assign display.height = vdisplay + 1'b1;
    assign display.line_compare = {crtc[9][6], crtc[7][4], crtc[5'h18]};
    assign display.max_scan = crtc[9][4:0];
    assign display.preset_scan = crtc[8][4:0];
    assign display.pan = attr[19][3:0];
    assign display.byte_pan = crtc[8][6:5];
    assign display.origin = legacy_refresh ? active_origin : {crtc[5'h0c], crtc[5'h0d]};
    assign display.stride = {7'b0, crtc[5'h13], 1'b0};
    assign display.cursor = {crtc[5'h0e], crtc[5'h0f]};
    assign display.cursor_disable = crtc[5'h0a][5];
    assign display.cursor_start = crtc[5'h0a][4:0];
    assign display.cursor_end = crtc[5'h0b][4:0];
    assign display.cursor_skew = crtc[5'h0b][6:5];
    assign display.font_a = {sequencer[3][3:2], sequencer[3][5]};
    assign display.font_b = {sequencer[3][1:0], sequencer[3][4]};
    assign display.color_select = attr[20][3:0];
    assign display.plane_enable = attr[18][3:0];
    assign display.dac_mask = dac_mask;
    for (genvar entry = 0; entry < 16; entry++)
        assign display.attribute_palette[entry*6 +: 6] = attr[entry][5:0];

    logic pending, request_write;
    logic [3:0] request_sel;
    logic [31:0] request_data;
    logic [5:0] port_index;
    wire [1:0] lane = port_index[1:0];
    wire [7:0] write_byte = request_data[7:0];
    // Colour and monochrome CRTC aliases occupy the same offsets in their groups.
    wire active_crtc = port_index[5:4] == (misc[0] ? 2'b01 : 2'b11);
    wire crtc_select = active_crtc && port_index[3:0] == 4;
    wire crtc_data_port = active_crtc && port_index[3:0] == 5;
    wire status_port = active_crtc && port_index[3:0] == 10;
    logic [17:0] dac_entry;
    wire dac_store = !reset && pending && request_sel[0] && request_write &&
                     port_index == 6'h09 && dac_write_component == 2;
    always_ff @(posedge clk) begin
        if (dac_store)
            dac[dac_write] <= {dac_red, dac_green, write_byte[5:0]};
        else
            dac_entry <= dac[dac_read];
    end
    logic [7:0] read_byte;
    always_comb begin
        read_byte = 8'hff;
        case (port_index)
            6'h00: read_byte = {2'b00, palette_source, attr_index};
            6'h01: if (attr_index <= 20) read_byte = attr[attr_index];
            6'h02: read_byte = 8'h10;
            6'h03: read_byte = {7'b0, subsystem_enable};
            6'h04: read_byte = {5'b0, seq_index};
            6'h05: if (seq_index < 5) read_byte = sequencer[seq_index];
            6'h06: read_byte = dac_mask;
            6'h07: read_byte = {6'b0, {2{dac_reading}}};
            6'h08: read_byte = dac_write;
            6'h09: begin
                case (dac_read_component)
                    0: read_byte = {2'b00, dac_entry[17:12]};
                    1: read_byte = {2'b00, dac_entry[11:6]};
                    default: read_byte = {2'b00, dac_entry[5:0]};
                endcase
            end
            6'h0a: read_byte = {6'b0, feature_control};
            6'h0c: read_byte = misc;
            6'h0e: read_byte = {4'b0, gfx_index};
            6'h0f: if (gfx_index < 9) read_byte = graphics[gfx_index];
            default: begin
                if (crtc_select)
                    read_byte = {3'b0, crtc_index};
                if (crtc_data_port && crtc_index < 25)
                    read_byte = crtc[crtc_index];
                if (status_port)
                    read_byte = {4'b0, vertical_retrace, 2'b00, display_disabled};
            end
        endcase
    end

    always_ff @(posedge clk) begin
        ack <= 1'b0;
        if (reset) begin
            pending <= 1'b0;
            misc <= '0;
            seq_index <= '0;
            gfx_index <= '0;
            crtc_index <= '0;
            attr_index <= '0;
            feature_control <= '0;
            attr_data <= 1'b0;
            palette_source <= 1'b0;
            subsystem_enable <= 1'b1;
            dac_mask <= 8'hff;
            dac_write <= '0;
            dac_read <= '0;
            dac_reading <= 1'b0;
            dac_write_component <= '0;
            dac_read_component <= '0;
            for (int i = 0; i < 5; i++) sequencer[i] <= '0;
            for (int i = 0; i < 9; i++) graphics[i] <= '0;
            for (int i = 0; i < 25; i++) crtc[i] <= '0;
            for (int i = 0; i < 21; i++) attr[i] <= '0;
        end else if (!pending) begin
            if (cyc && stb) begin
                pending <= 1'b1;
                request_write <= we;
                request_sel <= sel;
                request_data <= wdata;
                port_index <= {addr, 2'b00};
                rdata <= '1;
            end
        end else begin
            if (request_sel[0]) begin
                if (!request_write) begin
                    rdata[lane*8 +: 8] <= read_byte;
                    if (status_port)
                        attr_data <= 1'b0;
                    if (port_index == 6'h09) begin
                        dac_read_component <= dac_read_component == 2 ? 2'd0 : dac_read_component + 1'b1;
                        if (dac_read_component == 2) dac_read <= dac_read + 1'b1;
                    end
                end else begin
                    case (port_index)
                        6'h00: begin
                            attr_data <= !attr_data;
                            if (!attr_data) begin
                                attr_index <= write_byte[4:0];
                                palette_source <= write_byte[5];
                            end else if (attr_index <= 20)
                                attr[attr_index] <= write_byte;
                        end
                        6'h02: misc <= write_byte;
                        6'h03: subsystem_enable <= write_byte[0];
                        6'h04: seq_index <= write_byte[2:0];
                        6'h05: if (seq_index < 5) sequencer[seq_index] <= write_byte;
                        6'h06: dac_mask <= write_byte;
                        6'h07: begin
                            dac_read <= write_byte;
                            dac_read_component <= '0;
                            dac_reading <= 1'b1;
                        end
                        6'h08: begin
                            dac_write <= write_byte;
                            dac_write_component <= '0;
                            dac_reading <= 1'b0;
                        end
                        6'h09: begin
                            case (dac_write_component)
                                0: dac_red <= write_byte[5:0];
                                1: dac_green <= write_byte[5:0];
                                default: begin
                                    dac_write <= dac_write + 1'b1;
                                end
                            endcase
                            dac_write_component <= dac_write_component == 2 ? 2'd0 : dac_write_component + 1'b1;
                        end
                        6'h0e: gfx_index <= write_byte[3:0];
                        6'h0f: if (gfx_index < 9) graphics[gfx_index] <= write_byte;
                        default: begin
                            if (crtc_select)
                                crtc_index <= write_byte[4:0];
                            if (crtc_data_port && crtc_index < 25) begin
                                if (crtc_index > 7 || !crtc[5'h11][7])
                                    crtc[crtc_index] <= write_byte;
                                else if (crtc_index == 7)
                                    crtc[7][4] <= write_byte[4];
                            end
                            if (status_port)
                                feature_control <= write_byte[1:0];
                        end
                    endcase
                end
            end
            if (!(|request_sel[3:1])) begin
                pending <= 1'b0;
                ack <= 1'b1;
            end else begin
                request_sel <= request_sel >> 1;
                request_data <= request_data >> 8;
                port_index <= port_index + 1'b1;
            end
        end
    end
endmodule
