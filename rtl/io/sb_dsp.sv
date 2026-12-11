// Sound Blaster DSP at 226h (reset), 22Ah (read data), 22Ch (command/data and
// write status), 22Eh (read status, 8-bit interrupt acknowledge) and 22Fh
// (16-bit interrupt acknowledge). card_type selects the card: 3 = Sound
// Blaster 2.0 (DSP 2.01), 4 = Sound Blaster Pro 2 (DSP 3.02), 6 = Sound
// Blaster 16 (DSP 4.05). Each behaves as DOSBox Staging's soundblaster.cpp
// with sbtype sb2, sbpro2 or sb16 (GPL-2.0-or-later, the reference of
// rtl/io/sim/sb_tb.cpp), except where noted below.
//
// Commands of every type: 10h direct DAC; 14h/15h, 91h single-cycle and 1Ch,
// 90h auto-init 8-bit output; 24h, 99h single-cycle and 2Ch, 98h auto-init
// 8-bit input; 16h/17h, 74h/75h, 76h/77h single-cycle and 1Fh, 7Dh, 7Fh
// auto-init ADPCM (2, 4 and 2.6 bits, with reference byte on the odd and
// auto-init commands); 40h time constant; 48h block size; 80h silence; D0h/D4h
// pause/continue; D1h/D3h/D8h speaker; DAh exit auto-init; 20h direct ADC;
// 30h/31h (no MIDI input); 34h-37h MIDI UART mode until the next reset; 38h
// MIDI out; E0h, E1h, E2h (DMA identification byte), E3h copyright string,
// E4h/E8h test register; F2h 8-bit IRQ after 10 us; F8h. The SB16 adds 41h/42h
// sampling rate, B0h-CFh (bit 4: 16-bit, bit 3: input, bit 2: auto-init; mode
// bit 4: signed, bit 5: stereo), D5h/D6h, D9h, 45h/47h continue auto-init,
// F3h 16-bit IRQ, and DOSBox's ASP/CSP answers: 04h, 05h, 08h, 0Eh/0Fh
// (a 256-byte register file whose register 83h toggles on reads after 04h
// with F1h set), F9h. Other commands do nothing. Unknown command lengths and
// replies follow DOSBox's tables.
//
// Transfers follow DOSBox's state machine: a single-cycle command during an
// auto-init transfer takes effect at the end of the block; pause, continue,
// exit auto-init, zero-length blocks and a new transfer clearing pending
// interrupts all behave as there. On the 8-bit commands the mixer's stereo
// bit (sbpro_stereo, 0Eh bit 1, ignored on the SB 2.0) halves the frame rate.
// The SB Pro 2 sends the first sample of each pair to the right channel, as
// DOSBox does (the CT1345 sends the first byte after the stereo switch left,
// and Creative's procedure plays one silent byte first); the SB16 sends it
// left. A stereo sample left over at the end of a transfer pairs with the
// first one of the next. As in DOSBox, a one-sample first
// stereo transfer after a reset (Creative's silent byte) is dropped. 16-bit
// commands run on dreq16, or as two byte transfers per sample on dreq8 when
// dma16_on_dma8. Input transfers write silence: 80h or 00h for unsigned or
// signed 8-bit data, 8000h or 0000h for 16-bit, at the programmed rate.
//
// Output: a 32-bit phase accumulator advances by rate x 2^32 / WB_HZ each
// clock. The rate is the time constant's 1,000,000 / (256 - tc) or the
// 41h/42h value, halved for SB Pro stereo, limited to 1,000-45,454 Hz. The
// DSP fetches each frame ahead from DMA, and a wrap emits it: dac_valid for
// one clock with dac_left/dac_right (8-bit samples as {sample, 00h}, unsigned
// data with the top bit flipped), while dac_phase shows phase[31:16]. A frame
// that arrives after its wrap is emitted on arrival with the phase it has
// then. dac_streaming is high while a transfer times frames, low while idle or
// paused and for direct DAC writes, which emit at once. dac_muted reports the
// speaker off on the SB 2.0 and SB Pro.
//
// Deviations from DOSBox, each from real hardware as Creative's Sound Blaster
// Series Hardware Programming Guide documents it, or where DOSBox lacks the
// feature: input commands record (DOSBox plays B8h-BFh and C8h-CFh, and skips
// 2Ch, 98h and 99h); 1Fh and 7Fh play; 91h and 99h use the 48h block size;
// 45h/47h continue auto-init; MIDI UART mode; in high-speed mode (90h, 91h,
// 98h, 99h) the DSP is busy and ignores writes until the single-cycle block
// ends or a DSP reset, which then keeps the rate, block size, speaker and
// identification state; on the SB16 D1h/D3h only set the flag D8h reports;
// the 2-bit ADPCM step for code 0 at the top scale is 16 where DOSBox's table
// says 6. The write-status busy bit is real: it is set during the reset,
// high-speed mode, an E2h byte waiting for DMA, the E3h string, a rate
// computation (at most 50 clocks after 40h/41h or a transfer start), and while
// the next byte is a MIDI byte and the MIDI queue is full. Writes while it is
// set are lost. One F2h and one 80h
// can wait at a time.
module sb_dsp #(parameter int WB_HZ = 100_000_000) (
    input  wire        clk, reset, cyc, stb, we,
    input  wire [3:2]  addr,
    // Byte lanes 0, 2 and 3 of the access (lane 1 holds no DSP port), the
    // byte written to 22Ch and bit 0 of the byte written to 226h.
    input  wire        sel0, sel2, sel3,
    input  wire [7:0]  wdata,
    input  wire        reset_wdata,
    output logic       ack,
    output logic [31:0] rdata,
    input  wire [3:0]  card_type,
    input  wire        sbpro_stereo, dma16_on_dma8,
    // irq8_pending | irq16_pending; the two bits feed mixer register 82h.
    output wire        irq,
    output logic       irq8_pending, irq16_pending,
    output wire        dreq8,
    input  wire        dack8,
    input  wire [7:0]  dma8_rdata,
    output wire [7:0]  dma8_wdata,
    output wire        dreq16,
    input  wire        dack16,
    input  wire [15:0] dma16_rdata,
    output wire [15:0] dma16_wdata,
    output logic       dac_valid,
    output logic signed [15:0] dac_left, dac_right,
    output wire  [15:0] dac_phase,
    output logic       dac_streaming,
    output wire        dac_muted,
    output logic       midi_valid,
    output logic [7:0] midi_data,
    input  wire        midi_ready
);
    localparam int RESET_CLOCKS = (WB_HZ + 25_000) / 50_000;
    localparam int F2_CLOCKS = (WB_HZ + 50_000) / 100_000;
    // 2^56 / WB_HZ: a rate times this, over 2^24, is the phase increment.
    localparam logic [30:0] RATE_SCALE = 31'(((64'd1 << 56) + 64'(WB_HZ / 2)) / 64'(WB_HZ));
    localparam logic [19:0] MAX_RATE = 20'd45454, MIN_RATE = 20'd1000;
    localparam logic [19:0] RESET_RATE = 20'd22050;
    localparam logic [8*44-1:0] COPYRIGHT = "COPYRIGHT (C) CREATIVE TECHNOLOGY LTD, 1992.";

    typedef enum logic [2:0] {M_NONE, M_DAC, M_DMA, M_PAUSE, M_MASKED} run_t;
    typedef enum logic [2:0] {F_NONE, F_ADPCM2, F_ADPCM3, F_ADPCM4, F_PCM8, F_PCM16} format_t;

    wire sb16 = card_type == 4'd6;

    // ---- Bus ----------------------------------------------------------------
    logic reset_held, highspeed, identify_pending, midi_uart, rate_busy;
    logic [$clog2(RESET_CLOCKS+1)-1:0] reset_count;
    logic [5:0] string_left;
    // A full MIDI queue holds up only the DSP's own MIDI bytes: the MPU-401
    // shares the queue, and its device reset fills it for about 30 ms.
    // Creative's Windows 3.1 driver resets the MPU-401 and sends E3h at once.
    wire midi_wait;
    wire busy = reset_held || reset_count != 0 || highspeed || identify_pending || string_left != 0 ||
                midi_wait || rate_busy;
    wire access = cyc && stb && !reset;
    wire write_reset = access && we && addr == 2'd1 && sel2;
    wire assert_reset = write_reset && reset_wdata && !reset_held;
    wire release_reset = write_reset && !reset_wdata && reset_held;
    wire read_data = access && !we && addr == 2'd2 && sel2;
    wire ack8 = access && !we && addr == 2'd3 && sel2;
    wire ack16 = access && !we && addr == 2'd3 && sel3;
    wire write_byte = access && we && addr == 2'd3 && sel0 && !busy;
    wire [7:0] byte_in = wdata;

    // ---- Command parser -----------------------------------------------------
    function automatic logic [1:0] command_length(input logic [7:0] c, input logic is_sb16);
        case (c) inside
            8'h10, 8'h38, 8'h40, 8'he0, 8'he2, 8'he4: return 2'd1;
            [8'h14:8'h17], 8'h24, 8'h41, 8'h42, 8'h48, [8'h74:8'h77], 8'h80: return 2'd2;
            8'h04, 8'h08, 8'h0f, 8'hf9: return is_sb16 ? 2'd1 : 2'd0;
            8'h05, 8'h0e: return is_sb16 ? 2'd2 : 2'd0;
            [8'hb0:8'hcf]: return is_sb16 ? 2'd3 : 2'd0;
            default: return 2'd0;
        endcase
    endfunction

    logic [7:0] command, arg0, arg1;
    logic [1:0] args_left, arg_pos;
    wire command_byte = write_byte && !midi_uart;
    wire [1:0] new_length = command_length(byte_in, sb16);
    assign midi_wait = !midi_ready && (midi_uart || args_left != 0 && command == 8'h38);
    wire exec = command_byte && (args_left == 0 ? new_length == 0 : args_left == 1);
    wire [7:0] op = args_left == 0 ? byte_in : command;
    // DOSBox's in.data[0..2]: the arguments, the last one still on the bus.
    wire [7:0] in0 = arg_pos == 0 ? byte_in : arg0;
    wire [7:0] in1 = arg_pos == 1 ? byte_in : arg1;
    wire [7:0] in2 = byte_in;
    wire [16:0] old_count = {in1, in0} + 17'd1;
    wire [16:0] new_count = {in2, in1} + 17'd1;

    // ---- Transfer state -----------------------------------------------------
    run_t run;
    format_t format;
    logic aliased, stereo_command, old_style, signed_data, autoinit, auto_command, input_mode, adpcm;
    logic [17:0] left, single_size, auto_size;
    logic [19:0] rate;
    logic speaker_on, first_transfer;
    logic [7:0] test_register, identify_value, identify_key;

    wire pcm = format == F_PCM8 || format == F_PCM16;
    wire pro_stereo = old_style && !adpcm && sbpro_stereo && card_type != 4'd3;
    wire stereo = pcm && (old_style ? pro_stereo : stereo_command);
    wire word_units = format == F_PCM16 && !aliased;
    wire fetch_on = run == M_DMA && format != F_NONE;
    wire block_end = fetch_on && left == 0;
    wire running = run == M_DMA || run == M_PAUSE || run == M_MASKED;

    // A command that starts a transfer.
    logic start, start_auto, start_old, start_stereo, start_signed, start_input, start_high, start_ref;
    logic start_sets_auto, start_queue;
    format_t start_format;
    logic [17:0] start_length;
    always_comb begin
        start = exec;
        start_format = F_PCM8;
        start_auto = 1'b0;
        start_old = 1'b1;
        start_stereo = 1'b0;
        start_signed = 1'b0;
        start_input = 1'b0;
        start_high = 1'b0;
        start_ref = 1'b0;
        start_length = {1'b0, old_count};
        case (op) inside
            8'h14, 8'h15: ;
            8'h24: start_input = 1'b1;
            8'h91, 8'h99: begin
                start_high = 1'b1;
                start_input = op[3];
                start_length = auto_size;
            end
            8'h1c, 8'h2c: begin
                start_auto = 1'b1;
                start_input = op[5];
            end
            8'h90, 8'h98: begin
                start_auto = 1'b1;
                start_high = 1'b1;
                start_input = op[3];
            end
            8'h16, 8'h17: begin
                start_format = F_ADPCM2;
                start_ref = op[0];
            end
            8'h74, 8'h75: begin
                start_format = F_ADPCM4;
                start_ref = op[0];
            end
            8'h76, 8'h77: begin
                start_format = F_ADPCM3;
                start_ref = op[0];
            end
            8'h1f, 8'h7d, 8'h7f: begin
                start_format = op == 8'h1f ? F_ADPCM2 : op == 8'h7d ? F_ADPCM4 : F_ADPCM3;
                start_auto = 1'b1;
                start_ref = 1'b1;
            end
            [8'hb0:8'hcf]: begin
                start = exec && sb16;
                start_format = op[4] ? F_PCM16 : F_PCM8;
                start_old = 1'b0;
                start_input = op[3];
                start_auto = op[2];
                start_signed = in0[4];
                start_stereo = in0[5];
                start_length = op[4] && dma16_on_dma8 ? {new_count, 1'b0} : {1'b0, new_count};
            end
            default: start = 1'b0;
        endcase
        // The new style sets the block size of its own auto-init transfer.
        start_sets_auto = start_auto && !start_old;
        // Single-cycle after auto-init: the new size waits for the block end.
        start_queue = running && autoinit && !start_auto;
    end

    // ---- Reply FIFO ---------------------------------------------------------
    logic [7:0] fifo [64];
    logic [5:0] fifo_pos, string_index;
    logic [6:0] fifo_used;
    logic [7:0] last_read;
    logic string_version;

    logic [7:0] asp_registers [256];
    logic asp_init;
    initial begin
        for (int i = 0; i < 256; ++i)
            asp_registers[i] = 8'h00;
        asp_registers[5] = 8'h01;
        asp_registers[9] = 8'hf8;
    end
    wire [7:0] asp_value = asp_registers[in0];
    wire asp_toggle = asp_init && in0 == 8'h83;

    logic [7:0] version_major, version_minor;
    always_comb begin
        case (card_type)
            4'd3: {version_major, version_minor} = 16'h0201;
            4'd4: {version_major, version_minor} = 16'h0302;
            default: {version_major, version_minor} = 16'h0405;
        endcase
    end

    logic command_flush, command_push;
    logic [7:0] command_reply;
    always_comb begin
        command_flush = 1'b0;
        command_push = 1'b0;
        command_reply = 8'h00;
        if (exec)
            case (op)
                8'h04: if (!sb16) begin
                    command_flush = 1'b1;
                    command_push = 1'b1;
                    command_reply = card_type == 4'd3 ? 8'h88 : 8'h7b;
                end
                8'h08: if (sb16 && in0 == 8'h03) begin
                    command_push = 1'b1;
                    command_reply = 8'h18;
                end
                8'h0f: if (sb16) begin
                    command_push = 1'b1;
                    command_reply = asp_toggle ? ~asp_value : asp_value;
                end
                8'h20: begin
                    command_push = 1'b1;
                    command_reply = 8'h7f;
                end
                8'hd8: begin
                    command_flush = 1'b1;
                    command_push = 1'b1;
                    command_reply = {8{speaker_on}};
                end
                8'he0: begin
                    command_flush = 1'b1;
                    command_push = 1'b1;
                    command_reply = ~in0;
                end
                8'he1: begin
                    command_flush = 1'b1;
                    command_push = 1'b1;
                    command_reply = version_major;
                end
                8'he3: begin
                    command_flush = 1'b1;
                    command_push = 1'b1;
                    command_reply = COPYRIGHT[8*43 +: 8];
                end
                8'he8: begin
                    command_flush = 1'b1;
                    command_push = 1'b1;
                    command_reply = test_register;
                end
                8'hf8: begin
                    command_flush = 1'b1;
                    command_push = 1'b1;
                end
                8'hf9: if (sb16) begin
                    command_push = 1'b1;
                    case (in0)
                        8'h0e: command_reply = 8'hff;
                        8'h0f: command_reply = 8'h07;
                        8'h37: command_reply = 8'h38;
                        default: command_reply = 8'h00;
                    endcase
                end
                default: ;
            endcase
    end

    wire reset_done = reset_count == 1;
    wire string_push = string_left != 0 && !assert_reset;
    wire [7:0] string_byte = string_version ? version_minor :
                             string_index == 6'd44 ? 8'h00 : COPYRIGHT[8*(43 - string_index) +: 8];
    wire fifo_flush = command_flush || reset_done || assert_reset;
    wire fifo_push = command_push || reset_done || string_push;
    wire [7:0] push_byte = reset_done ? 8'haa : string_push ? string_byte : command_reply;
    wire [5:0] base_pos = fifo_flush ? 6'd0 : fifo_pos;
    wire [6:0] base_used = fifo_flush ? 7'd0 : fifo_used;
    wire push_ok = fifo_push && !base_used[6];
    wire pop = read_data && fifo_used != 0;
    always_ff @(posedge clk)
        if (push_ok)
            fifo[base_pos + base_used[5:0]] <= push_byte;

    // One write port: 0Eh writes, a toggling 0Fh read writes 83h back.
    wire asp_write = exec && sb16 && (op == 8'h0e || (op == 8'h0f && asp_toggle));
    always_ff @(posedge clk)
        if (asp_write)
            asp_registers[in0] <= op == 8'h0e ? in1 : ~asp_value;

    // ---- Rates --------------------------------------------------------------
    // 40h: 1,000,000 / (256 - tc) by restoring division, one bit per clock.
    logic divide_busy;
    logic [4:0] divide_step;
    logic [8:0] divisor;
    logic [9:0] remainder;
    // The quotient's first 19 bits; the last comes from remainder_fits.
    logic [18:0] quotient;
    localparam logic [19:0] DIVIDEND = 20'd1_000_000;
    wire [9:0] remainder_shift = {remainder[8:0], DIVIDEND[divide_step]};
    wire remainder_fits = remainder_shift >= {1'b0, divisor};

    // The last transfer's settings stay, so the rate holds between blocks.
    wire [19:0] base_rate = pro_stereo ? {1'b0, rate[19:1]} : rate;
    wire [19:0] frame_rate = base_rate > MAX_RATE ? MAX_RATE : base_rate < MIN_RATE ? MIN_RATE : base_rate;

    // Phase increments for the frame rate and, for 80h, the sample rate:
    // rate x RATE_SCALE / 2^24, by shift and add over 20 clocks.
    logic multiply_busy, multiply_rate;
    logic [4:0] multiply_step;
    logic [51:0] product;
    logic [31:0] frame_increment, rate_increment;
    logic [19:0] frame_increment_rate, rate_increment_rate, rate_pending;
    wire frame_stale = frame_rate != frame_increment_rate;
    wire rate_stale = rate != rate_increment_rate;
    wire [32:0] product_sum = {1'b0, product[51:20]} + (product[0] ? {2'b0, RATE_SCALE} : 33'd0);
    // A rate that changed this clock shows one clock later, before the next
    // bus access can arrive.
    logic stale;
    always_ff @(posedge clk)
        stale <= !reset && (frame_stale || rate_stale);
    assign rate_busy = divide_busy || multiply_busy || stale;
    wire phase_hold = frame_stale || (multiply_busy && !multiply_rate);

    always_ff @(posedge clk) begin
        if (reset) begin
            divide_busy <= 1'b0;
            multiply_busy <= 1'b0;
            frame_increment_rate <= '0;
            rate_increment_rate <= '0;
        end else begin
            if (assert_reset)
                divide_busy <= 1'b0;
            else if (exec && op == 8'h40) begin
                divide_busy <= 1'b1;
                divide_step <= 5'd19;
                divisor <= 9'd256 - {1'b0, in0};
                remainder <= '0;
            end else if (divide_busy) begin
                remainder <= remainder_fits ? remainder_shift - {1'b0, divisor} : remainder_shift;
                quotient <= {quotient[17:0], remainder_fits};
                divide_step <= divide_step - 1'b1;
                if (divide_step == 0)
                    divide_busy <= 1'b0;
            end

            if (!multiply_busy && (frame_stale || rate_stale)) begin
                multiply_busy <= 1'b1;
                multiply_rate <= !frame_stale;
                multiply_step <= 5'd19;
                product <= {32'b0, frame_stale ? frame_rate : rate};
                rate_pending <= frame_stale ? frame_rate : rate;
            end else if (multiply_busy) begin
                product <= {product_sum, product[19:1]};
                multiply_step <= multiply_step - 1'b1;
                if (multiply_step == 0)
                    multiply_busy <= 1'b0;
            end
            if (multiply_busy && multiply_step == 0) begin
                if (multiply_rate) begin
                    rate_increment <= 32'(({product_sum, product[19:1]} + 52'd8388608) >> 24);
                    rate_increment_rate <= rate_pending;
                end else begin
                    frame_increment <= 32'(({product_sum, product[19:1]} + 52'd8388608) >> 24);
                    frame_increment_rate <= rate_pending;
                end
            end
        end
    end

    // ---- Frame assembly -----------------------------------------------------
    logic frame_ready, frame_input, held, low_held, late;
    logic signed [15:0] frame_left, frame_right;
    logic [15:0] held_raw;
    logic [7:0] low_byte;
    logic [2:0] codes;
    logic [7:0] packed_codes, adpcm_reference, adpcm_step;
    logic [2:0] code_width;
    logic adpcm_have_reference;

    wire need = fetch_on && left != 0 && !frame_ready && codes == 0;
    assign dreq8 = (need && !word_units) || identify_pending;
    assign dreq16 = need && word_units;
    wire identify_ack = dack8 && identify_pending;
    wire unit = format != F_NONE && ((dack8 && !identify_pending && !word_units) || (dack16 && word_units));
    wire [7:0] silence8 = signed_data ? 8'h00 : 8'h80;
    wire [15:0] silence16 = {silence8, 8'h00};
    assign dma8_wdata = identify_pending ? identify_value :
                        format == F_PCM16 ? (low_held ? silence16[15:8] : silence16[7:0]) : silence8;
    assign dma16_wdata = silence16;
    wire [7:0] unit_byte = input_mode ? dma8_wdata : dma8_rdata;
    wire [15:0] unit_word = input_mode ? dma16_wdata : dma16_rdata;

    // A whole sample from this unit, raw as in memory.
    wire sample_done = unit && pcm && !(format == F_PCM16 && aliased && !low_held);
    wire [15:0] sample_raw = format == F_PCM8 ? {8'h00, unit_byte} :
                             aliased ? {unit_byte, low_byte} : unit_word;
    function automatic logic [15:0] expand(input logic [15:0] raw, input logic is_8bit, input logic is_signed);
        return is_8bit ? {raw[7:0] ^ {!is_signed, 7'b0}, 8'h00} : raw ^ {!is_signed, 15'b0};
    endfunction
    wire [15:0] sample_value = expand(sample_raw, format == F_PCM8, signed_data);
    wire [15:0] held_value = expand(held_raw, format == F_PCM8, signed_data);
    wire frame_done = sample_done && (!stereo || held);

    // ADPCM: DOSBox's step index clamped into the table, row = scale level.
    logic [3:0] code;
    logic [5:0] last_index;
    always_comb begin
        case (code_width)
            3'd2: {code, last_index} = {2'b00, packed_codes[7:6], 6'd23};
            3'd3: {code, last_index} = {1'b0, packed_codes[7:5], 6'd39};
            default: {code, last_index} = {packed_codes[7:4], 6'd63};
        endcase
    end
    wire [8:0] index_sum = {1'b0, adpcm_step} + {5'b0, code};
    wire [5:0] table_index = index_sum > {3'b0, last_index} ? last_index : index_sum[5:0];
    wire [5:0] row_bits = table_index >> code_width;
    wire [2:0] row = row_bits[2:0];
    wire [3:0] column = 4'(table_index & ((6'd1 << code_width) - 1'b1));
    wire negative = column[2'(code_width - 1'b1)];
    wire [2:0] magnitude = 3'(column & ((4'd1 << (code_width - 1'b1)) - 1'b1));
    wire [7:0] odd = {4'b0, magnitude, 1'b1};
    wire [7:0] delta = row == 0 ? {5'b0, magnitude} :
                       code_width == 3'd3 && row == 4 ? (odd << 2) + odd : odd << (row - 1'b1);
    wire grow = code_width == 3'd2 ? magnitude == 1 && row < 5 :
                code_width == 3'd3 ? magnitude == 3 && row < 4 : magnitude >= 5 && row < 3;
    wire shrink = magnitude == 0 && row != 0;
    wire [7:0] step_unit = 8'd1 << code_width;
    wire [8:0] adpcm_sum = negative ? {1'b0, adpcm_reference} - {1'b0, delta} :
                                      {1'b0, adpcm_reference} + {1'b0, delta};
    wire [7:0] adpcm_sample = adpcm_sum[8] ? (negative ? 8'h00 : 8'hff) : adpcm_sum[7:0];
    wire decode = codes != 0 && !frame_ready;

    // ---- Output timing ------------------------------------------------------
    logic [31:0] phase;
    wire playing = fetch_on || frame_ready || codes != 0;
    wire phase_on = run != M_PAUSE && playing;
    wire [32:0] phase_next = {1'b0, phase} + {1'b0, frame_increment};
    wire tick = phase_on && !phase_hold && phase_next[32];
    wire emit = frame_ready && phase_on && (tick || late);
    assign dac_phase = phase[31:16];
    // Registered with dac_valid: high for an emitted frame, low for 10h.
    wire streaming = phase_on && (frame_ready ? !frame_input : !input_mode);
    assign dac_muted = !speaker_on && !sb16;

    always_ff @(posedge clk)
        if (!phase_on)
            phase <= '0;
        else if (!phase_hold)
            phase <= phase_next[31:0];

    // ---- Timers -------------------------------------------------------------
    logic [$clog2(F2_CLOCKS+1)-1:0] f2_count;
    logic [16:0] silence_left;
    logic [31:0] silence_phase, silence_increment;
    wire [32:0] silence_next = {1'b0, silence_phase} + {1'b0, silence_increment};
    wire f2_due = f2_count == 1;
    wire silence_due = silence_left == 1 && silence_next[32];
    always_ff @(posedge clk) begin
        if (reset) begin
            f2_count <= '0;
            silence_left <= '0;
        end else begin
            if (exec && op == 8'hf2)
                f2_count <= ($bits(f2_count))'(F2_CLOCKS - 1);
            else if (f2_count != 0)
                f2_count <= f2_count - 1'b1;
            if (exec && op == 8'h80) begin
                silence_left <= old_count;
                silence_phase <= '0;
                silence_increment <= rate_increment;
            end else if (silence_left != 0) begin
                silence_phase <= silence_next[31:0];
                if (silence_next[32])
                    silence_left <= silence_left - 1'b1;
            end
        end
    end

    // ---- Main ---------------------------------------------------------------
    assign irq = irq8_pending || irq16_pending;
    wire any_reset = reset || assert_reset;
    wire full_reset = reset || (assert_reset && !highspeed);

    always_ff @(posedge clk) begin
        ack <= access;
        midi_valid <= 1'b0;
        dac_valid <= 1'b0;
        dac_streaming <= !reset && streaming;
        if (write_byte && (midi_uart || (exec && op == 8'h38))) begin
            midi_valid <= 1'b1;
            midi_data <= byte_in;
        end
        if (access && !we) begin
            rdata <= '1;
            case (addr)
                2'd2: if (sel2) rdata[23:16] <= fifo_used != 0 ? fifo[fifo_pos] : last_read;
                2'd3: begin
                    if (sel0) rdata[7:0] <= {busy, 7'h7f};
                    if (sel2) rdata[23:16] <= {fifo_used != 0, 7'h7f};
                end
                default: ;
            endcase
        end

        // Reply FIFO.
        if (reset) begin
            fifo_pos <= '0;
            fifo_used <= '0;
            last_read <= 8'haa;
            string_left <= '0;
        end else begin
            fifo_pos <= base_pos + 6'(pop);
            fifo_used <= base_used + 7'(push_ok) - 7'(pop);
            if (pop)
                last_read <= fifo[fifo_pos];
            if (string_push) begin
                string_left <= string_left - 1'b1;
                string_index <= string_index + 1'b1;
            end
            if (exec && op == 8'he1) begin
                string_left <= 6'd1;
                string_version <= 1'b1;
            end
            if (exec && op == 8'he3) begin
                string_left <= 6'd44;
                string_index <= 6'd1;
                string_version <= 1'b0;
            end
            if (assert_reset)
                string_left <= '0;
        end

        if (reset)
            reset_held <= 1'b0;
        else if (write_reset)
            reset_held <= reset_wdata;
        if (reset || assert_reset)
            reset_count <= '0;
        else if (release_reset)
            reset_count <= ($bits(reset_count))'(RESET_CLOCKS - 1);
        else if (reset_count != 0)
            reset_count <= reset_count - 1'b1;

        if (reset) begin
            test_register <= '0;
            asp_init <= 1'b0;
        end

        if (full_reset) begin
            rate <= RESET_RATE;
            auto_size <= '0;
            speaker_on <= sb16;
            identify_value <= 8'haa;
            identify_key <= 8'h96;
        end

        if (any_reset) begin
            args_left <= '0;
            arg_pos <= '0;
            run <= M_NONE;
            format <= F_NONE;
            left <= '0;
            single_size <= '0;
            stereo_command <= 1'b0;
            signed_data <= 1'b0;
            autoinit <= 1'b0;
            auto_command <= 1'b0;
            input_mode <= 1'b0;
            highspeed <= 1'b0;
            first_transfer <= 1'b1;
            held <= 1'b0;
            low_held <= 1'b0;
            frame_ready <= 1'b0;
            late <= 1'b0;
            codes <= '0;
            adpcm_reference <= '0;
            adpcm_step <= '0;
            adpcm_have_reference <= 1'b0;
            irq8_pending <= 1'b0;
            irq16_pending <= 1'b0;
            identify_pending <= 1'b0;
            midi_uart <= 1'b0;
            old_style <= 1'b1;
            adpcm <= 1'b0;
            aliased <= 1'b0;
        end else begin
            if (ack8)
                irq8_pending <= 1'b0;
            if (ack16)
                irq16_pending <= 1'b0;
            if (identify_ack)
                identify_pending <= 1'b0;

            // Frames out.
            if (emit) begin
                frame_ready <= 1'b0;
                late <= 1'b0;
                if (!frame_input) begin
                    dac_valid <= 1'b1;
                    dac_left <= frame_left;
                    dac_right <= frame_right;
                end
            end else if (tick)
                late <= 1'b1;
            if (!phase_on)
                late <= 1'b0;

            // DMA units in.
            if (unit) begin
                if (left != 0)
                    left <= left - 1'b1;
                if (!pcm) begin
                    first_transfer <= 1'b0;
                    if (adpcm_have_reference) begin
                        adpcm_have_reference <= 1'b0;
                        adpcm_reference <= unit_byte;
                        adpcm_step <= '0;
                    end else begin
                        packed_codes <= unit_byte;
                        code_width <= format == F_ADPCM2 ? 3'd2 : format == F_ADPCM3 ? 3'd3 : 3'd4;
                        codes <= format == F_ADPCM2 ? 3'd4 : format == F_ADPCM3 ? 3'd3 : 3'd2;
                        frame_input <= 1'b0;
                    end
                end else if (format == F_PCM16 && aliased && !low_held) begin
                    low_byte <= unit_byte;
                    low_held <= 1'b1;
                end else begin
                    low_held <= 1'b0;
                    if (frame_done) begin
                        frame_ready <= 1'b1;
                        frame_input <= input_mode;
                        first_transfer <= 1'b0;
                        held <= 1'b0;
                        if (!stereo)
                            {frame_left, frame_right} <= {2{sample_value}};
                        else if (card_type == 4'd4)
                            {frame_left, frame_right} <= {sample_value, held_value};
                        else
                            {frame_left, frame_right} <= {held_value, sample_value};
                    end else begin
                        held <= 1'b1;
                        held_raw <= sample_raw;
                    end
                end
            end

            if (decode) begin
                codes <= codes - 1'b1;
                packed_codes <= packed_codes << code_width;
                adpcm_reference <= adpcm_sample;
                adpcm_step <= adpcm_step + (grow ? step_unit : shrink ? -step_unit : 8'd0);
                {frame_left, frame_right} <= {2{adpcm_sample ^ 8'h80, 8'h00}};
                frame_ready <= 1'b1;
                frame_input <= 1'b0;
            end

            // End of a block: DOSBox's bookkeeping when dma.left reaches 0.
            if (block_end) begin
                if (format == F_PCM16)
                    irq16_pending <= 1'b1;
                else
                    irq8_pending <= 1'b1;
                if (first_transfer && held)
                    held <= 1'b0;
                first_transfer <= 1'b0;
                if (!autoinit) begin
                    if (single_size != 0) begin
                        left <= single_size;
                        single_size <= '0;
                    end else begin
                        run <= M_NONE;
                        format <= F_NONE;
                        highspeed <= 1'b0;
                    end
                end else begin
                    if (auto_size == 0)
                        run <= M_NONE;
                    left <= auto_size;
                end
            end

            if (f2_due || silence_due)
                irq8_pending <= 1'b1;

            // Commands.
            if (command_byte && args_left != 0) begin
                args_left <= args_left - 1'b1;
                arg_pos <= arg_pos + 1'b1;
                if (arg_pos == 0)
                    arg0 <= byte_in;
                else
                    arg1 <= byte_in;
            end else if (command_byte) begin
                command <= byte_in;
                args_left <= new_length;
                arg_pos <= '0;
            end
            if (exec) begin
                args_left <= '0;
                arg_pos <= '0;
                case (op) inside
                    8'h04: if (sb16) asp_init <= (in0 & 8'hf1) == 8'hf1;
                    8'h10: begin
                        run <= M_DAC;
                        dac_streaming <= 1'b0;
                        dac_valid <= 1'b1;
                        dac_left <= {in0 ^ 8'h80, 8'h00};
                        dac_right <= {in0 ^ 8'h80, 8'h00};
                    end
                    8'h34, 8'h35, 8'h36, 8'h37: midi_uart <= 1'b1;
                    8'h41, 8'h42: if (sb16) rate <= {4'b0, in0, in1};
                    8'h45, 8'h47: if (sb16 && auto_command && format != F_NONE) autoinit <= 1'b1;
                    8'h48: auto_size <= {1'b0, old_count};
                    8'hd0: run <= M_PAUSE;
                    8'hd5: if (sb16) run <= M_PAUSE;
                    8'hd1: speaker_on <= 1'b1;
                    8'hd3: speaker_on <= 1'b0;
                    8'hd4: if (run == M_PAUSE) run <= format != F_NONE ? M_DMA : M_MASKED;
                    8'hd6: if (sb16 && run == M_PAUSE) run <= format != F_NONE ? M_DMA : M_MASKED;
                    8'hd9: if (sb16) autoinit <= 1'b0;
                    8'hda: autoinit <= 1'b0;
                    8'he2: begin
                        // Identification writes one byte through DMA without an IRQ.
                        identify_value <= identify_value + (in0 ^ identify_key);
                        identify_key <= {identify_key[1:0], identify_key[7:2]};
                        identify_pending <= 1'b1;
                    end
                    8'he4: test_register <= in0;
                    8'hf3: if (sb16) irq16_pending <= 1'b1;
                    default: ;
                endcase
            end

            if (start) begin
                irq8_pending <= 1'b0;
                irq16_pending <= 1'b0;
                if (start_sets_auto)
                    auto_size <= start_length;
                if (start_queue)
                    single_size <= start_length;
                else if (!start_auto) begin
                    left <= start_length;
                    single_size <= '0;
                end else
                    left <= start_old ? auto_size : start_length;
                autoinit <= start_auto;
                auto_command <= start_auto;
                format <= start_format;
                aliased <= start_format == F_PCM16 && dma16_on_dma8;
                old_style <= start_old;
                adpcm <= !(start_format == F_PCM8 || start_format == F_PCM16);
                stereo_command <= start_stereo;
                signed_data <= start_signed;
                input_mode <= start_input;
                highspeed <= start_high;
                // A new transfer drops a half-read 16-bit sample. As in DOSBox,
                // a lone stereo sample of the first transfer goes too.
                if (!start_queue) begin
                    low_held <= 1'b0;
                    if (first_transfer && (held || low_held)) begin
                        held <= 1'b0;
                        first_transfer <= 1'b0;
                    end
                end
                if (start_ref)
                    adpcm_have_reference <= 1'b1;
                run <= M_DMA;
            end
        end

        if (divide_busy && divide_step == 0 && !any_reset)
            rate <= {quotient, remainder_fits};
    end
endmodule
