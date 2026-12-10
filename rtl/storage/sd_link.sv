module sd_link #(
    parameter int WB_HZ = 100_000_000,
    parameter int INIT_HALF = (WB_HZ + 499_999) / 500_000
) (
    input  wire         clk, reset,
    input  wire [$clog2(INIT_HALF)-1:0] half_period,
    (* IOB = "TRUE" *) output logic sd_clk = 0,
    inout  wire         sd_cmd, sd_dat0,
    output logic        sample_rising,
    input  wire         start,
    input  wire [5:0]   command,
    input  wire [31:0]  argument,
    input  wire [5:0]   blocks,
    output logic        done,
    output logic [7:0]  error,
    output logic [135:0] response,
    output logic        hs_supported,
    output logic [3:0]  switch_function,
    output logic [11:0] buffer_addr,
    output wire         buffer_we,
    output wire [31:0]  buffer_wdata,
    input  wire [31:0]  buffer_rdata
);
    localparam int DIV_BITS = $clog2(INIT_HALF);
    localparam int TIMEOUT = WB_HZ / 2;
    localparam int TIMEOUT_BITS = $clog2(TIMEOUT + 1);
    localparam logic [31:0] R1_ERRORS = 32'hfff9_a008;

    logic [DIV_BITS-1:0] div_count, active_half;
    wire tick = div_count == active_half;
    wire falling = tick && sd_clk;

    // The data flops sit in the I/O tiles. The output enables stay in the
    // fabric: the tile's tristate flop is an active-high release, and
    // turning a line around is not timing critical, as the card answers two
    // clocks later at the earliest.
    (* IOB = "TRUE" *) logic cmd_out, cmd_in, dat_out, dat_in;
    logic cmd_oe, dat_oe;
    assign sd_cmd = cmd_oe ? cmd_out : 1'bz;
    assign sd_dat0 = dat_oe ? dat_out : 1'bz;

    always_ff @(posedge clk) begin
        cmd_in <= sd_cmd;
        dat_in <= sd_dat0;
        sample_rising <= !reset && tick && !sd_clk;
        if (reset) begin
            div_count <= 0;
            active_half <= DIV_BITS'(INIT_HALF - 1);
            sd_clk <= 0;
        end else if (tick) begin
            div_count <= 0;
            active_half <= half_period;
            sd_clk <= !sd_clk;
        end else
            div_count <= div_count + 1'b1;
    end

    function automatic logic [6:0] crc7(input logic [6:0] crc, input logic bit_in);
        return {crc[5:0], 1'b0} ^ ((crc[6] ^ bit_in) ? 7'h09 : 7'h00);
    endfunction

    function automatic logic [15:0] crc16(input logic [15:0] crc, input logic bit_in);
        return {crc[14:0], 1'b0} ^ ((crc[15] ^ bit_in) ? 16'h1021 : 16'h0000);
    endfunction

    function automatic logic [31:0] reverse_bytes(input logic [31:0] value);
        return {value[7:0], value[15:8], value[23:16], value[31:24]};
    endfunction

    typedef enum logic [2:0] {
        CMD_GAP, CMD_SEND, CMD_WAIT, CMD_RESPONSE, CMD_CHECK, CMD_DONE
    } cmd_state_t;
    typedef enum logic [3:0] {
        DATA_DONE, READ_START, READ_PAYLOAD, READ_CRC, READ_END, WRITE_GAP,
        WRITE_PAYLOAD, WRITE_CRC, WRITE_END, WRITE_RELEASE, WRITE_REPLY,
        WRITE_TOKEN, WAIT_R1B, WAIT_BUSY
    } data_state_t;
    cmd_state_t cmd_state;
    data_state_t data_state, previous_data_state;

    logic active;
    logic [5:0] cmd_index, tx_bit;
    logic [39:0] header;
    logic [6:0] cmd_crc;
    logic [8:0] response_wait;
    logic [7:0] rx_bit;
    logic [7:0] cmd_error, data_error;
    wire long_response = cmd_index == 2 || cmd_index == 9;
    wire r1_response = !long_response && cmd_index != 3 && cmd_index != 8 && cmd_index != 41;

    logic [11:0] data_bit;
    logic [5:0] blocks_left;
    logic [30:0] word_shift;
    logic [15:0] data_crc;
    logic [3:0] crc_bit;
    logic [2:0] token;
    logic busy_guard;
    logic [TIMEOUT_BITS-1:0] data_timer;
    wire data_timeout = data_timer == TIMEOUT_BITS'(TIMEOUT);
    // The word being sent, registered after the buffer so that DAT0's
    // output flop does not wait on the block RAM. A bit lasts at least two
    // ticks, and the word reaches transmit_word two ticks after its address,
    // so the address moves on with bit 30 (see WRITE_PAYLOAD). Bit 31 then
    // comes from last_bit, taken before the next word replaces this one.
    logic [31:0] transmit_word;
    logic last_bit;
    always_ff @(posedge clk)
        transmit_word <= reverse_bytes(buffer_rdata);
    wire transmit_bit = &data_bit[4:0] ? last_bit : transmit_word[~data_bit[4:0]];
    wire switch_read = cmd_index == 6;

    assign buffer_we = active && sample_rising && data_state == READ_PAYLOAD &&
                       !switch_read && (&data_bit[4:0]);
    assign buffer_wdata = reverse_bytes({word_shift, dat_in});

    always_ff @(posedge clk) begin
        done <= 0;
        previous_data_state <= data_state;
        if (!active || previous_data_state != data_state)
            data_timer <= 0;
        else if (!data_timeout)
            data_timer <= data_timer + 1'b1;

        if (reset) begin
            active <= 0;
            cmd_oe <= 0;
            dat_oe <= 0;
            cmd_state <= CMD_DONE;
            data_state <= DATA_DONE;
            error <= 0;
        end else if (start) begin
            active <= 1;
            cmd_index <= command;
            header <= {2'b01, command, argument};
            cmd_state <= CMD_GAP;
            case (command)
                6, 17, 18: data_state <= READ_START;
                24, 25: data_state <= WRITE_GAP;
                7, 12: data_state <= WAIT_R1B;
                default: data_state <= DATA_DONE;
            endcase
            tx_bit <= 0;
            response_wait <= 0;
            cmd_error <= 0;
            data_error <= 0;
            error <= 0;
            blocks_left <= blocks;
            buffer_addr <= 0;
            data_bit <= 0;
            crc_bit <= 0;
            hs_supported <= 0;
            switch_function <= 0;
        end else if (active) begin
            if (cmd_state == CMD_DONE && (data_state == DATA_DONE || cmd_error != 0)) begin
                active <= 0;
                dat_oe <= 0;
                done <= 1;
                error <= cmd_error != 0 ? cmd_error : data_error;
            end

            case (cmd_state)
                CMD_GAP: if (falling) begin
                    tx_bit <= tx_bit + 1'b1;
                    if (tx_bit == 7) begin
                        cmd_oe <= 1;
                        cmd_out <= 0;
                        header <= {header[38:0], 1'b0};
                        cmd_crc <= 0;
                        tx_bit <= 0;
                        cmd_state <= CMD_SEND;
                    end
                end
                CMD_SEND: if (falling) begin
                    tx_bit <= tx_bit + 1'b1;
                    if (tx_bit == 47) begin
                        cmd_oe <= 0;
                        cmd_state <= cmd_index == 0 ? CMD_DONE : CMD_WAIT;
                    end else if (tx_bit < 39) begin
                        cmd_out <= header[39];
                        header <= {header[38:0], 1'b0};
                        cmd_crc <= crc7(cmd_crc, header[39]);
                    end else if (tx_bit < 46) begin
                        cmd_out <= cmd_crc[6];
                        cmd_crc <= {cmd_crc[5:0], 1'b0};
                    end else
                        cmd_out <= 1;
                end
                CMD_WAIT: if (sample_rising) begin
                    if (!cmd_in) begin
                        rx_bit <= 1;
                        cmd_crc <= 0;
                        response <= 0;
                        cmd_state <= CMD_RESPONSE;
                    end else if (&response_wait) begin
                        cmd_error <= 1;
                        cmd_state <= CMD_DONE;
                    end else
                        response_wait <= response_wait + 1'b1;
                end
                CMD_RESPONSE: if (sample_rising) begin
                    response <= {response[134:0], cmd_in};
                    rx_bit <= rx_bit + 1'b1;
                    if (long_response ? rx_bit >= 8 && rx_bit < 128 : rx_bit < 40)
                        cmd_crc <= crc7(cmd_crc, cmd_in);
                    if (rx_bit == (long_response ? 8'd135 : 8'd47))
                        cmd_state <= CMD_CHECK;
                end
                CMD_CHECK: begin
                    cmd_state <= CMD_DONE;
                    if (!response[0] || (long_response ? response[134] : response[46]) ||
                        (cmd_index != 41 && response[7:1] != cmd_crc) ||
                        (!long_response && cmd_index != 41 && response[45:40] != cmd_index))
                        cmd_error <= 2;
                    else if (r1_response && ((response[39:8] & R1_ERRORS) != 0))
                        cmd_error <= 3;
                end
                CMD_DONE: ;
                default: ;
            endcase

            case (data_state)
                READ_START: if (sample_rising && cmd_state != CMD_GAP && cmd_state != CMD_SEND) begin
                    if (!dat_in) begin
                        data_bit <= 0;
                        data_crc <= 0;
                        data_state <= READ_PAYLOAD;
                    end else if (data_timeout) begin
                        data_error <= 4;
                        data_state <= DATA_DONE;
                    end
                end
                READ_PAYLOAD: if (sample_rising) begin
                    word_shift <= {word_shift[29:0], dat_in};
                    data_crc <= crc16(data_crc, dat_in);
                    data_bit <= data_bit + 1'b1;
                    if (buffer_we)
                        buffer_addr <= buffer_addr + 1'b1;
                    if (switch_read) begin
                        if (data_bit == 110)
                            hs_supported <= dat_in;
                        if (data_bit >= 132 && data_bit <= 135)
                            switch_function <= {switch_function[2:0], dat_in};
                    end
                    if (data_bit == (switch_read ? 12'd511 : 12'd4095)) begin
                        crc_bit <= 0;
                        data_state <= READ_CRC;
                    end
                end
                READ_CRC: if (sample_rising) begin
                    if (dat_in != data_crc[15])
                        data_error <= 5;
                    data_crc <= {data_crc[14:0], 1'b0};
                    crc_bit <= crc_bit + 1'b1;
                    if (&crc_bit)
                        data_state <= READ_END;
                end
                READ_END: if (sample_rising) begin
                    blocks_left <= blocks_left - 1'b1;
                    if (!dat_in)
                        data_error <= 5;
                    data_state <= (blocks_left == 1 || !dat_in || data_error != 0) ? DATA_DONE : READ_START;
                end
                WRITE_GAP: if (falling && cmd_state == CMD_DONE && cmd_error == 0) begin
                    crc_bit <= crc_bit + 1'b1;
                    if (crc_bit == 7) begin
                        dat_oe <= 1;
                        dat_out <= 0;
                        data_crc <= 0;
                        data_state <= WRITE_PAYLOAD;
                    end
                end
                WRITE_PAYLOAD: if (falling) begin
                    dat_out <= transmit_bit;
                    data_crc <= crc16(data_crc, transmit_bit);
                    data_bit <= data_bit + 1'b1;
                    if (data_bit[4:0] == 30) begin
                        buffer_addr <= buffer_addr + 1'b1;
                        last_bit <= transmit_word[0];
                    end
                    if (&data_bit) begin
                        crc_bit <= 0;
                        data_state <= WRITE_CRC;
                    end
                end
                WRITE_CRC: if (falling) begin
                    dat_out <= data_crc[15];
                    data_crc <= {data_crc[14:0], 1'b0};
                    crc_bit <= crc_bit + 1'b1;
                    if (&crc_bit)
                        data_state <= WRITE_END;
                end
                WRITE_END: if (falling) begin
                    dat_out <= 1;
                    data_state <= WRITE_RELEASE;
                end
                WRITE_RELEASE: if (falling) begin
                    dat_oe <= 0;
                    data_state <= WRITE_REPLY;
                end
                WRITE_REPLY: if (sample_rising) begin
                    if (!dat_in) begin
                        crc_bit <= 0;
                        data_state <= WRITE_TOKEN;
                    end else if (data_timeout) begin
                        data_error <= 4;
                        data_state <= DATA_DONE;
                    end
                end
                WRITE_TOKEN: if (sample_rising) begin
                    token <= {token[1:0], dat_in};
                    crc_bit <= crc_bit + 1'b1;
                    if (crc_bit == 3) begin
                        if ({token, dat_in} != 4'b0101)
                            data_error <= 6;
                        busy_guard <= 1;
                        data_state <= WAIT_BUSY;
                    end
                end
                WAIT_R1B: if (cmd_state == CMD_DONE) begin
                    busy_guard <= 1;
                    data_state <= WAIT_BUSY;
                end
                // A multiple block write (CMD25) sends its next block once
                // the card has taken this one; the host then sends CMD12.
                WAIT_BUSY: if (sample_rising) begin
                    busy_guard <= 0;
                    if (!busy_guard && dat_in) begin
                        if (cmd_index == 25 && blocks_left != 1 && data_error == 0) begin
                            blocks_left <= blocks_left - 1'b1;
                            crc_bit <= 0;
                            data_state <= WRITE_GAP;
                        end else
                            data_state <= DATA_DONE;
                    end else if (data_timeout) begin
                        data_error <= 4;
                        data_state <= DATA_DONE;
                    end
                end
                DATA_DONE: ;
                default: ;
            endcase
        end
    end
endmodule
