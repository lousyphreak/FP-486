module sbpro_dsp #(parameter int WB_HZ = 100_000_000) (
    input  wire        clk, reset, cyc, stb, we,
    input  wire [3:2]  addr,
    input  wire [3:0]  sel,
    input  wire [31:0] wdata,
    output logic       ack,
    output logic [31:0] rdata,
    input  wire        stereo,
    output logic       irq,
    output wire        dreq,
    input  wire        dack,
    input  wire [7:0]  dma_data, adc_sample,
    output wire [7:0]  dma_write_data,
    output wire [15:0] pcm,
    // MIDI output through command 38h or UART mode (34h-37h). The board has
    // no MIDI input, so the MIDI read commands 30h and 31h are no-ops.
    output logic       midi_valid,
    output logic [7:0] midi_data,
    input  wire        midi_ready
);
    typedef enum logic [2:0] {
        IDLE, SINGLE, AUTO, SILENCE, FAST_SINGLE = 3'b100, FAST_AUTO
    } mode_t;
    mode_t mode;

    logic reset_held;
    logic [4:0] reset_delay;
    logic [15:0] response;
    logic [1:0] response_count, args_left;
    logic [7:0] command, low_arg, test_byte;
    logic [7:0] time_constant, sample_timer;
    logic [15:0] block_length, remaining, next_length;
    logic paused, single_queued, speaker_on, right_next, capture, sample_request, midi_uart;
    logic identify_pending;
    logic [7:0] identify_value, identify_key;
    logic [7:0] left_sample;
    logic [15:0] dac;
    logic [2:0] adpcm_width, adpcm_codes, adpcm_scale;
    logic adpcm_reference, adpcm_last_byte;
    logic [7:0] adpcm_packed, adpcm_level;

    localparam int PHASE_BITS = $clog2(WB_HZ);
    logic [PHASE_BITS-1:0] phase;
    wire [PHASE_BITS:0] phase_sum = {1'b0, phase} + (PHASE_BITS+1)'(1_000_000);
    wire us_tick = phase_sum >= (PHASE_BITS+1)'(WB_HZ);
    always_ff @(posedge clk)
        phase <= reset ? '0 : us_tick ? PHASE_BITS'(phase_sum - WB_HZ) : PHASE_BITS'(phase_sum);

    wire access = cyc && stb && !reset;
    wire write_reset = access && we && addr == 2'd1 && sel[2];
    wire assert_reset = write_reset && wdata[16] && !reset_held;
    wire release_reset = write_reset && !wdata[16] && reset_held;
    wire full_reset = reset || (assert_reset && !mode[2]);
    // A full MIDI queue holds off every write, as the DSP's MIDI transmitter does.
    wire busy = reset_held || reset_delay != 0 || mode[2] || identify_pending || !midi_ready;

    wire read_data = access && !we && addr == 2'd2 && sel[2];
    wire irq_ack = access && !we && addr == 2'd3 && sel[2];
    wire write_command = access && we && addr == 2'd3 && sel[0] && !busy;
    wire [7:0] byte_out = wdata[7:0];
    // In UART mode every write goes to MIDI until the next DSP reset.
    wire command_byte = write_command && !midi_uart;
    wire new_command = command_byte && args_left == 0;
    wire last_arg = command_byte && args_left == 1;
    wire [15:0] length_arg = {byte_out, low_arg};
    function automatic logic [2:0] adpcm_bits(input logic [7:0] opcode);
        case (opcode)
            8'h16, 8'h17, 8'h1f: return 3'd2;
            8'h76, 8'h77, 8'h7f: return 3'd3;
            8'h74, 8'h75, 8'h7d: return 3'd4;
            default: return 3'd0;
        endcase
    endfunction

    wire [2:0] adpcm_arg_width = adpcm_bits(command);
    wire adpcm = adpcm_width != 0;
    wire queue_single = mode == AUTO && !paused && last_arg &&
                        (adpcm ? adpcm_arg_width == adpcm_width && !command[0] :
                         command == (capture ? 8'h24 : 8'h14));
    wire stop_auto = new_command && byte_out == 8'hda;
    wire dma_byte = sample_request && dack && !identify_pending;
    wire sample_due = mode != IDLE && !paused && us_tick && sample_timer == 0;
    wire decode_adpcm = sample_due && adpcm && adpcm_codes != 0;
    wire block_done = adpcm ? adpcm_last_byte && (adpcm_codes == 0 || (decode_adpcm && adpcm_codes == 1)) :
                      remaining == 0 && (dma_byte || (mode == SILENCE && sample_due));
    wire [7:0] signed_byte = dma_data ^ 8'h80;

    // The top bit of each code gives its sign. Shifting the packed byte by
    // three also zero-extends the final two-bit code of the 2.6-bit format.
    logic adpcm_negative;
    logic [2:0] adpcm_magnitude, adpcm_expand, adpcm_limit;
    always_comb begin
        adpcm_negative = adpcm_packed[7];
        case (adpcm_width)
            3'd2: {adpcm_magnitude, adpcm_expand, adpcm_limit} = {{2'b0, adpcm_packed[6]}, 3'd1, 3'd5};
            3'd3: {adpcm_magnitude, adpcm_expand, adpcm_limit} = {{1'b0, adpcm_packed[6:5]}, 3'd3, 3'd4};
            default: {adpcm_magnitude, adpcm_expand, adpcm_limit} = {adpcm_packed[6:4], 3'd5, 3'd3};
        endcase
    end
    wire [7:0] odd_magnitude = {4'b0, adpcm_magnitude, 1'b1};
    wire [7:0] adpcm_delta = adpcm_scale == 0 ? {5'b0, adpcm_magnitude} :
                            adpcm_width == 3 && adpcm_scale == 4 ? (odd_magnitude << 2) + odd_magnitude :
                            odd_magnitude << (adpcm_scale - 1'b1);
    wire [8:0] adpcm_sum = adpcm_negative ? {1'b0, adpcm_level} - {1'b0, adpcm_delta} :
                                          {1'b0, adpcm_level} + {1'b0, adpcm_delta};
    wire [7:0] adpcm_sample = adpcm_sum[8] ? (adpcm_negative ? 8'h00 : 8'hff) : adpcm_sum[7:0];

    mode_t start_mode;
    logic [15:0] start_length;
    logic start_capture;
    wire [2:0] start_adpcm_width = new_command ? adpcm_bits(byte_out) : adpcm_arg_width;
    always_comb begin
        start_mode = IDLE;
        start_length = block_length;
        start_capture = 1'b0;
        if (new_command) begin
            case (byte_out)
                8'h1c: start_mode = AUTO;
                8'h1f, 8'h7d, 8'h7f: start_mode = AUTO;
                8'h2c: begin
                    start_mode = AUTO;
                    start_capture = 1'b1;
                end
                8'h90: start_mode = FAST_AUTO;
                8'h91: start_mode = FAST_SINGLE;
                8'h98, 8'h99: begin
                    start_mode = byte_out[0] ? FAST_SINGLE : FAST_AUTO;
                    start_capture = 1'b1;
                end
                default: ;
            endcase
        end else if (last_arg) begin
            start_length = length_arg;
            if ((command == 8'h14 || command == 8'h24 || adpcm_arg_width != 0) && !queue_single) begin
                start_mode = SINGLE;
                start_capture = command == 8'h24;
            end else if (command == 8'h80)
                start_mode = SILENCE;
        end
    end

    assign pcm = speaker_on ? dac : 16'b0;
    assign dreq = sample_request || identify_pending;
    assign dma_write_data = identify_pending ? identify_value : adc_sample;

    always_ff @(posedge clk) begin
        ack <= access;
        midi_valid <= 1'b0;
        if (write_command && (midi_uart || (args_left == 1 && command == 8'h38))) begin
            midi_valid <= 1'b1;
            midi_data <= byte_out;
        end
        if (access && !we) begin
            rdata <= '1;
            if (addr == 2'd3) begin
                if (sel[0]) rdata[7:0] <= {busy, 7'h7f};
                if (sel[2]) rdata[23:16] <= {response_count != 0, 7'h7f};
            end else if (read_data && response_count != 0)
                rdata[23:16] <= response[7:0];
        end

        if (reset)
            reset_held <= 1'b0;
        else if (write_reset)
            reset_held <= wdata[16];

        if (full_reset) begin
            time_constant <= 8'd211;
            block_length <= '0;
            test_byte <= '0;
            speaker_on <= 1'b0;
            identify_value <= 8'haa;
            identify_key <= 8'h96;
        end

        if (reset || assert_reset) begin
            reset_delay <= '0;
            response_count <= '0;
            args_left <= '0;
            mode <= IDLE;
            remaining <= '0;
            irq <= 1'b0;
            paused <= 1'b0;
            sample_request <= 1'b0;
            identify_pending <= 1'b0;
            capture <= 1'b0;
            adpcm_width <= '0;
            adpcm_codes <= '0;
            adpcm_scale <= '0;
            adpcm_level <= 8'h80;
            adpcm_reference <= 1'b0;
            adpcm_last_byte <= 1'b0;
            sample_timer <= '0;
            single_queued <= 1'b0;
            right_next <= 1'b0;
            dac <= '0;
            midi_uart <= 1'b0;
        end else begin
            if (release_reset)
                reset_delay <= 5'd21;
            else if (us_tick && reset_delay != 0)
                reset_delay <= reset_delay - 1'b1;

            if (read_data && response_count != 0) begin
                response <= response >> 8;
                response_count <= response_count - 1'b1;
            end
            if (us_tick && reset_delay == 1) begin
                response <= 16'h00aa;
                response_count <= 1;
            end

            if (irq_ack)
                irq <= 1'b0;
            if (dack)
                identify_pending <= 1'b0;

            if (!stereo)
                right_next <= 1'b0;

            if (mode != IDLE && !paused && us_tick)
                sample_timer <= sample_due ? ~time_constant : sample_timer - 1'b1;
            if (sample_due && mode != SILENCE && (!adpcm || (!adpcm_last_byte && adpcm_codes <= 1)))
                sample_request <= 1'b1;
            if (dma_byte)
                sample_request <= 1'b0;
            if (decode_adpcm) begin
                adpcm_codes <= adpcm_codes - 1'b1;
                adpcm_packed <= adpcm_packed << adpcm_width;
                adpcm_level <= adpcm_sample;
                dac <= {2{adpcm_sample ^ 8'h80}};
                if (adpcm_magnitude == 0 && adpcm_scale != 0)
                    adpcm_scale <= adpcm_scale - 1'b1;
                else if (adpcm_magnitude >= adpcm_expand && adpcm_scale < adpcm_limit)
                    adpcm_scale <= adpcm_scale + 1'b1;
            end
            if (dma_byte && adpcm) begin
                adpcm_last_byte <= remaining == 0;
                if (adpcm_reference) begin
                    adpcm_reference <= 1'b0;
                    adpcm_level <= dma_data;
                    adpcm_scale <= '0;
                end else begin
                    adpcm_packed <= dma_data;
                    adpcm_codes <= 3'd6 - adpcm_width;
                end
            end else if (dma_byte && !capture) begin
                if (!stereo)
                    dac <= {signed_byte, signed_byte};
                else if (right_next) begin
                    dac <= {signed_byte, left_sample};
                    right_next <= 1'b0;
                end else begin
                    left_sample <= signed_byte;
                    right_next <= 1'b1;
                    if (block_done && (mode == SINGLE || mode == FAST_SINGLE || stop_auto))
                        dac[7:0] <= signed_byte;
                end
            end

            if (dma_byte || (sample_due && mode == SILENCE))
                remaining <= remaining - 1'b1;
            if (block_done) begin
                irq <= 1'b1;
                adpcm_last_byte <= 1'b0;
                if (single_queued || queue_single) begin
                    mode <= SINGLE;
                    remaining <= queue_single ? length_arg : next_length;
                    single_queued <= 1'b0;
                end else if ((mode == AUTO && !stop_auto) || mode == FAST_AUTO)
                    remaining <= block_length;
                else
                    mode <= IDLE;
            end

            if (command_byte && args_left != 0) begin
                args_left <= args_left - 1'b1;
                if (args_left == 2)
                    low_arg <= byte_out;
                else case (command)
                    8'h10: dac <= {2{byte_out ^ 8'h80}};
                    8'h14, 8'h16, 8'h24, 8'h74, 8'h76: if (queue_single && !block_done) begin
                        next_length <= length_arg;
                        single_queued <= 1'b1;
                    end
                    8'h40: time_constant <= byte_out;
                    8'h48: block_length <= length_arg;
                    8'he0: begin
                        response <= {8'b0, ~byte_out};
                        response_count <= 1;
                    end
                    8'he2: begin
                        // Identification writes one byte through DMA without raising IRQ5.
                        identify_value <= identify_value + (byte_out ^ identify_key);
                        identify_key <= {identify_key[1:0], identify_key[7:2]};
                        identify_pending <= 1'b1;
                    end
                    8'he4: test_byte <= byte_out;
                    default: ;
                endcase
            end else if (new_command) begin
                command <= byte_out;
                case (byte_out)
                    8'h10, 8'h38, 8'h40, 8'he0, 8'he2, 8'he4: args_left <= 1;
                    8'h34, 8'h35, 8'h36, 8'h37: midi_uart <= 1'b1;
                    8'h14, 8'h16, 8'h17, 8'h24, 8'h48,
                    8'h74, 8'h75, 8'h76, 8'h77, 8'h80: args_left <= 2;
                    8'h20: begin
                        response <= {8'h00, adc_sample};
                        response_count <= 1;
                    end
                    8'hd0: paused <= 1'b1;
                    8'hd1: speaker_on <= 1'b1;
                    8'hd3: speaker_on <= 1'b0;
                    8'hd4: paused <= 1'b0;
                    8'hd8: begin
                        response <= {8'h00, {8{speaker_on}}};
                        response_count <= 1;
                    end
                    8'hda: if (mode == AUTO && !block_done) mode <= SINGLE;
                    8'he1: begin
                        response <= 16'h0203;
                        response_count <= 2;
                    end
                    8'he8: begin
                        response <= {8'h00, test_byte};
                        response_count <= 1;
                    end
                    8'hf2: irq <= 1'b1;
                    default: ;
                endcase
            end

            if (start_mode != IDLE) begin
                mode <= start_mode;
                capture <= start_capture;
                adpcm_width <= start_adpcm_width;
                adpcm_codes <= '0;
                adpcm_reference <= start_adpcm_width != 0 && (new_command || command[0]);
                adpcm_last_byte <= 1'b0;
                remaining <= start_length;
                paused <= 1'b0;
                sample_request <= 1'b0;
                sample_timer <= '0;
                single_queued <= 1'b0;
                right_next <= 1'b0;
                if (start_mode == SILENCE)
                    dac <= '0;
            end
        end
    end
endmodule
