// Sound Blaster mixer at 224h (index) and 225h (data), and the board's Sound
// Blaster configuration register at 52Ch.
//
// The mixer is a Creative CT1745 (Sound Blaster 16) in every card type. The
// SB Pro registers 04h, 22h, 26h, 28h and 2Eh hold four bits per channel and
// map onto the five-bit CT1745 volumes 30h-39h: a write stores each nibble n
// as 2n+1, a read returns the top four bits of each volume. 02h, 06h and 08h
// (CT1335 master, FM and CD) set both channels from the low nibble and read
// back bits 4:2 of the right channel in bits 3:1. 0Ah is the mic volume,
// three bits stored as 4n+1. 0Ch and 0Eh read back as written, 0Eh with bits
// 0 and 4 set. Registers 3Bh-47h store and return whole bytes. 00h reads 00h,
// 14h reads 00h and every other register 0Ah, as in DOSBox Staging. Reading
// 224h returns the index.
//
// A write to register 00h, and a CPU reset, set every register to the
// CT1745's own default (Creative's Sound Blaster Series Hardware Programming
// Guide, chapter 4): master, voice and FM volume 24 (-14 dB), mic and PC
// speaker volume 0, output switches 1Fh, input switches 15h and 0Bh, gains
// and AGC 0, treble and bass 8 (flat), 0Ch and 0Eh 0. Line and CD volume
// deliberately depart from Creative's 0: they start at 24 like master, voice
// and FM, so that the board plays the Roland synth (line) and the CD-ROM
// drive's audio (CD) without a mixer program, also after a driver resets the
// mixer at its start.
//
// volume_up and volume_down (the keyboard's volume keys, media_keys.sv) step
// both master volumes (30h/31h, and so 02h and 22h) by one 2 dB step, each
// held between 0 and 31. A step in the same clock as a guest write to a
// master register, or a mixer reset, is dropped.
//
// 80h and 81h read and write the IRQ and DMA fields of the configuration
// register in every card type, with the priorities of DOSBox Staging: the
// lowest set bit of 80h bits 0-3 picks IRQ 2, 5, 7 or 10; 81h bits 0, 1 and 3
// pick 8-bit DMA 0, 1 or 3, and bits 5, 6 and 7 pick 16-bit DMA 5, 6 or 7.
// 81h without a 16-bit bit moves 16-bit data over the 8-bit channel, as
// Creative documents. A write without any valid bit leaves that field alone.
// 82h reads the pending interrupts: bit 0 8-bit DMA or SB-MIDI, bit 1 16-bit
// DMA, bit 2 MPU-401, and bit 5 set on the SB16 as in DOSBox Staging.
//
// Configuration register 52Ch, 32 bits read/write, reset only by
// config_reset (power-on), not by the CPU reset:
//   3:0   card type: 3 = SB 2.0 (DSP 2.01), 4 = SB Pro 2 (DSP 3.02), 6 = SB16 (DSP 4.05)
//   7:4   IRQ: 2 (IRQ 9 on the AT), 5, 7 or 10
//   11:8  8-bit DMA: 0, 1 or 3
//   15:12 16-bit DMA: 5, 6, 7, or the 8-bit channel to move 16-bit data over
//         it (stored as such, so it follows a later change of the 8-bit channel)
// A field written with any other value keeps its old value. Power-on: SB16,
// IRQ 5, DMA 1, high DMA 5.
//
// Tested against DOSBox Staging's src/hardware/audio/soundblaster.cpp
// (GPL-2.0-or-later) by rtl/io/sim/sb_tb.cpp; see there for the exceptions.
module sb_mixer (
    input  wire        clk, reset, config_reset,
    // cyc selects 224h/225h (sel[1:0]), config_cyc selects 52Ch.
    input  wire        cyc, config_cyc, stb, we,
    input  wire [1:0]  sel,
    input  wire [15:0] wdata,
    output logic       ack, config_ack,
    output logic [31:0] rdata, config_rdata,
    input  wire        irq8_pending, irq16_pending, mpu_irq,
    input  wire        volume_up, volume_down,
    output logic [3:0] card_type, irq_select,
    output logic [2:0] dma8_channel,
    output wire  [2:0] dma16_channel,
    // CT1745 values, unscaled, for the HDMI audio path.
    output mixer_pkg::mixer_controls_t controls,
    // 0Eh bit 1: SB Pro stereo for the 8-bit commands of DSP 3.xx.
    output logic       pcm_stereo
);
    logic [4:0] master_l, master_r, voice_l, voice_r, fm_l, fm_r, line_l, line_r, cd_l, cd_r;
    wire  [4:0] output_switches;
    wire  [1:0] output_gain_l, output_gain_r;
    wire  [3:0] treble_l, treble_r, bass_l, bass_r;
    wire        pcm_filter;
    assign controls = '{
        master_l: master_l, master_r: master_r, voice_l: voice_l, voice_r: voice_r, fm_l: fm_l, fm_r: fm_r,
        line_l: line_l, line_r: line_r, cd_l: cd_l, cd_r: cd_r, output_switches: output_switches,
        output_gain_l: output_gain_l, output_gain_r: output_gain_r, treble_l: treble_l, treble_r: treble_r,
        bass_l: bass_l, bass_r: bass_r, pcm_filter: pcm_filter
    };
    localparam logic [4:0] RESET_VOLUME = 5'd24;
    // Registers 3Bh-47h.
    localparam logic [7:0] EXT_RESET [13] = '{
        8'h00, 8'h1f, 8'h15, 8'h0b, 8'h00, 8'h00, 8'h00, 8'h00, 8'h00, 8'h80, 8'h80, 8'h80, 8'h80
    };

    logic [7:0] index;
    logic [4:0] mic;
    logic [7:0] input_control;
    logic filter_off;
    logic [7:0] ext [13];
    function automatic logic [3:0] ext_slot(input logic [7:0] i);
        return 4'(i - 8'h3b);
    endfunction
    function automatic logic in_ext(input logic [7:0] i);
        return i >= 8'h3b && i <= 8'h47;
    endfunction

    // Configuration.
    logic [2:0] dma16_high;
    logic dma16_on_dma8;
    assign dma16_channel = dma16_on_dma8 ? dma8_channel : dma16_high;

    wire access = cyc && stb && !reset;
    wire index_write = access && we && sel[0];
    wire data_write = access && we && sel[1];
    // A word write to 224h sends the new index before its data byte.
    wire [7:0] reg_index = index_write ? wdata[7:0] : index;
    wire [7:0] value = wdata[15:8];
    wire reset_mixer = data_write && reg_index == 8'h00;
    wire master_write = data_write &&
        (reg_index == 8'h02 || reg_index == 8'h22 || reg_index == 8'h30 || reg_index == 8'h31);

    function automatic logic [4:0] step(input logic [4:0] level);
        if (volume_up)
            return level == 5'd31 ? level : level + 1'b1;
        else
            return level == 5'd0 ? level : level - 1'b1;
    endfunction

    assign output_switches = ext[1][4:0];
    assign output_gain_l = ext[6][7:6];
    assign output_gain_r = ext[7][7:6];
    assign treble_l = ext[9][7:4];
    assign treble_r = ext[10][7:4];
    assign bass_l = ext[11][7:4];
    assign bass_r = ext[12][7:4];
    assign pcm_filter = card_type == 4'd4 && !filter_off;

    function automatic logic [7:0] pro_volume(input logic [4:0] left, right);
        return {left[4:1], right[4:1]};
    endfunction

    logic [7:0] irq_bits, dma_bits;
    always_comb begin
        case (irq_select)
            4'd2: irq_bits = 8'h01;
            4'd5: irq_bits = 8'h02;
            4'd7: irq_bits = 8'h04;
            default: irq_bits = 8'h08;
        endcase
        case (dma8_channel)
            3'd0: dma_bits = 8'h01;
            3'd1: dma_bits = 8'h02;
            default: dma_bits = 8'h08;
        endcase
        if (!dma16_on_dma8)
            dma_bits[dma16_high] = 1'b1;
    end

    logic [7:0] read_byte;
    always_comb begin
        case (index)
            8'h00, 8'h14: read_byte = 8'h00;
            8'h02: read_byte = {4'b0, master_r[4:2], 1'b0};
            8'h04: read_byte = pro_volume(voice_l, voice_r);
            8'h06: read_byte = {4'b0, fm_r[4:2], 1'b0};
            8'h08: read_byte = {4'b0, cd_r[4:2], 1'b0};
            8'h0a: read_byte = {5'b0, mic[4:2]};
            8'h0c: read_byte = input_control;
            8'h0e: read_byte = {2'b00, filter_off, 1'b1, 2'b00, pcm_stereo, 1'b1};
            8'h22: read_byte = pro_volume(master_l, master_r);
            8'h26: read_byte = pro_volume(fm_l, fm_r);
            8'h28: read_byte = pro_volume(cd_l, cd_r);
            8'h2e: read_byte = pro_volume(line_l, line_r);
            8'h30: read_byte = {master_l, 3'b0};
            8'h31: read_byte = {master_r, 3'b0};
            8'h32: read_byte = {voice_l, 3'b0};
            8'h33: read_byte = {voice_r, 3'b0};
            8'h34: read_byte = {fm_l, 3'b0};
            8'h35: read_byte = {fm_r, 3'b0};
            8'h36: read_byte = {cd_l, 3'b0};
            8'h37: read_byte = {cd_r, 3'b0};
            8'h38: read_byte = {line_l, 3'b0};
            8'h39: read_byte = {line_r, 3'b0};
            8'h3a: read_byte = {mic, 3'b0};
            8'h80: read_byte = irq_bits;
            8'h81: read_byte = dma_bits;
            8'h82: read_byte = {2'b00, card_type == 4'd6, 2'b00, mpu_irq, irq16_pending, irq8_pending};
            default: read_byte = in_ext(index) ? ext[ext_slot(index)] : 8'h0a;
        endcase
    end

    // Configuration writes, from 52Ch or from mixer registers 80h and 81h.
    wire config_access = config_cyc && stb;
    wire config_write = config_access && we;
    wire [3:0] new_type = wdata[3:0], new_irq = wdata[7:4], new_dma8 = wdata[11:8], new_dma16 = wdata[15:12];
    wire type_valid = new_type == 4'd3 || new_type == 4'd4 || new_type == 4'd6;
    wire irq_valid = new_irq == 4'd2 || new_irq == 4'd5 || new_irq == 4'd7 || new_irq == 4'd10;
    wire dma8_valid = new_dma8 == 4'd0 || new_dma8 == 4'd1 || new_dma8 == 4'd3;
    wire [2:0] next_dma8 = config_write && sel[1] && dma8_valid ? new_dma8[2:0] : dma8_channel;
    wire dma16_high_valid = new_dma16 >= 4'd5 && new_dma16 <= 4'd7;

    always_ff @(posedge clk) begin
        ack <= access;
        config_ack <= config_access;
        if (access && !we)
            rdata <= {16'hffff, sel[1] ? read_byte : 8'hff, sel[0] ? index : 8'hff};
        if (config_access && !we)
            config_rdata <= {16'h0000, 1'b0, dma16_channel, 1'b0, dma8_channel, irq_select, card_type};

        if (config_reset) begin
            card_type <= 4'd6;
            irq_select <= 4'd5;
            dma8_channel <= 3'd1;
            dma16_high <= 3'd5;
            dma16_on_dma8 <= 1'b0;
        end else begin
            if (config_write && sel[0]) begin
                if (type_valid) card_type <= new_type;
                if (irq_valid) irq_select <= new_irq;
            end
            if (config_write && sel[1]) begin
                dma8_channel <= next_dma8;
                if (dma16_high_valid) begin
                    dma16_high <= new_dma16[2:0];
                    dma16_on_dma8 <= 1'b0;
                end else if (new_dma16 == {1'b0, next_dma8})
                    dma16_on_dma8 <= 1'b1;
            end
            if (data_write && reg_index == 8'h80) begin
                if (value[0]) irq_select <= 4'd2;
                else if (value[1]) irq_select <= 4'd5;
                else if (value[2]) irq_select <= 4'd7;
                else if (value[3]) irq_select <= 4'd10;
            end
            if (data_write && reg_index == 8'h81) begin
                if (value[0]) dma8_channel <= 3'd0;
                else if (value[1]) dma8_channel <= 3'd1;
                else if (value[3]) dma8_channel <= 3'd3;
                dma16_on_dma8 <= value[7:5] == 0;
                if (value[5]) dma16_high <= 3'd5;
                else if (value[6]) dma16_high <= 3'd6;
                else if (value[7]) dma16_high <= 3'd7;
            end
        end

        if (reset)
            index <= '0;
        else if (index_write)
            index <= wdata[7:0];

        if (reset || reset_mixer) begin
            {master_l, master_r, voice_l, voice_r, fm_l, fm_r} <= {6{RESET_VOLUME}};
            {cd_l, cd_r, line_l, line_r} <= {4{RESET_VOLUME}};
            mic <= '0;
            input_control <= '0;
            pcm_stereo <= 1'b0;
            filter_off <= 1'b0;
            ext <= EXT_RESET;
        end else begin
            if ((volume_up || volume_down) && !master_write) begin
                master_l <= step(master_l);
                master_r <= step(master_r);
            end
            if (data_write) case (reg_index)
                8'h02: {master_l, master_r} <= {2{value[3:0], 1'b1}};
                8'h04: {voice_l, voice_r} <= {value[7:4], 1'b1, value[3:0], 1'b1};
                8'h06: {fm_l, fm_r} <= {2{value[3:0], 1'b1}};
                8'h08: {cd_l, cd_r} <= {2{value[3:0], 1'b1}};
                8'h0a: mic <= {value[2:0], 2'b01};
                8'h0c: input_control <= value;
                8'h0e: {filter_off, pcm_stereo} <= {value[5], value[1]};
                8'h22: {master_l, master_r} <= {value[7:4], 1'b1, value[3:0], 1'b1};
                8'h26: {fm_l, fm_r} <= {value[7:4], 1'b1, value[3:0], 1'b1};
                8'h28: {cd_l, cd_r} <= {value[7:4], 1'b1, value[3:0], 1'b1};
                8'h2e: {line_l, line_r} <= {value[7:4], 1'b1, value[3:0], 1'b1};
                8'h30: master_l <= value[7:3];
                8'h31: master_r <= value[7:3];
                8'h32: voice_l <= value[7:3];
                8'h33: voice_r <= value[7:3];
                8'h34: fm_l <= value[7:3];
                8'h35: fm_r <= value[7:3];
                8'h36: cd_l <= value[7:3];
                8'h37: cd_r <= value[7:3];
                8'h38: line_l <= value[7:3];
                8'h39: line_r <= value[7:3];
                8'h3a: mic <= value[7:3];
                default:
                    if (in_ext(reg_index))
                        ext[ext_slot(reg_index)] <= value;
            endcase
        end
    end
endmodule
