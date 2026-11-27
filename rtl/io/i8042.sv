module i8042 #(
    parameter int WB_HZ = 100_000_000
) (
    input  wire        clk, reset, cyc, stb, we, command_port, fast_a20_port, pin_update,
    input  wire [7:0]  wdata,
    output logic       ack,
    output logic [31:0] rdata,
    input  wire        ps2_clock, ps2_data,
    output wire        clock_low, data_low, irq,
    output logic       a20_enabled,
    output logic       restart
);
    typedef enum logic [2:0] {KEYBOARD, CONFIG, OUTPUT_PORT, INSERT, AUXILIARY} data_target_t;
    data_target_t target;
    logic [7:0] config_byte, input_byte, output_byte;
    logic input_full, output_full, input_command, break_pending;
    logic parity_error, timeout_error;
    typedef enum logic [1:0] {NORMAL_STATUS, INPUT_LOW, INPUT_HIGH} status_mode_t;
    status_mode_t status_mode;
    localparam logic [7:0] INPUT_PORT = 8'hbf;

    // IBM scan-set 2 to scan-set 1 byte translation. Prefixes are handled
    // separately so the same table covers ordinary, extended and Pause keys.
    localparam logic [7:0] SET1 [0:127] = '{
        8'hff, 8'h43, 8'h41, 8'h3f, 8'h3d, 8'h3b, 8'h3c, 8'h58,
        8'h64, 8'h44, 8'h42, 8'h40, 8'h3e, 8'h0f, 8'h29, 8'h59,
        8'h65, 8'h38, 8'h2a, 8'h70, 8'h1d, 8'h10, 8'h02, 8'h5a,
        8'h66, 8'h71, 8'h2c, 8'h1f, 8'h1e, 8'h11, 8'h03, 8'h5b,
        8'h67, 8'h2e, 8'h2d, 8'h20, 8'h12, 8'h05, 8'h04, 8'h5c,
        8'h68, 8'h39, 8'h2f, 8'h21, 8'h14, 8'h13, 8'h06, 8'h5d,
        8'h69, 8'h31, 8'h30, 8'h23, 8'h22, 8'h15, 8'h07, 8'h5e,
        8'h6a, 8'h72, 8'h32, 8'h24, 8'h16, 8'h08, 8'h09, 8'h5f,
        8'h6b, 8'h33, 8'h25, 8'h17, 8'h18, 8'h0b, 8'h0a, 8'h60,
        8'h6c, 8'h34, 8'h35, 8'h26, 8'h27, 8'h19, 8'h0c, 8'h61,
        8'h6d, 8'h73, 8'h28, 8'h74, 8'h1a, 8'h0d, 8'h62, 8'h6e,
        8'h3a, 8'h36, 8'h1c, 8'h1b, 8'h75, 8'h2b, 8'h63, 8'h76,
        8'h55, 8'h56, 8'h77, 8'h78, 8'h79, 8'h7a, 8'h0e, 8'h7b,
        8'h7c, 8'h4f, 8'h7d, 8'h4b, 8'h47, 8'h7e, 8'h7f, 8'h6f,
        8'h52, 8'h53, 8'h50, 8'h4c, 8'h4d, 8'h48, 8'h01, 8'h45,
        8'h57, 8'h4e, 8'h51, 8'h4a, 8'h37, 8'h49, 8'h46, 8'h54
    };

    localparam int LINE_TICKS = WB_HZ / 50_000;
    logic [$clog2(LINE_TICKS+1)-1:0] test_ticks;
    logic [1:0] test_phase;
    wire testing = test_ticks != 0;
    wire line_settled = test_ticks == 1;
    wire clock_in, data_in, rx_valid, rx_parity, rx_timeout, tx_done, tx_failed;
    wire link_clock_low, link_data_low;
    wire [7:0] line_error = test_phase == 0 && !clock_in ? 8'h01 :
                            test_phase == 1 && clock_in ? 8'h02 :
                            (test_phase == 0 || test_phase == 3) && !data_in ? 8'h03 :
                            test_phase == 2 && data_in ? 8'h04 : 8'h00;
    wire test_done = line_settled && (test_phase == 3 || line_error != 0);
    // Sample idle, pull clock low, pull both low, then release data before clock.
    assign clock_low = link_clock_low || (testing && test_phase != 0);
    assign data_low = link_data_low || (testing && test_phase == 2);
    wire [7:0] rx_byte;
    wire [7:0] translated = rx_byte < 8'h80 ? SET1[rx_byte[6:0]] :
                            rx_byte == 8'h83 ? 8'h41 : rx_byte == 8'h84 ? 8'h54 : rx_byte;
    wire access = !reset && cyc && stb;
    wire read_data = access && !we && !command_port && !fast_a20_port;
    wire buffered_write = access && we && !input_full && !fast_a20_port;
    wire fast_write = access && we && fast_a20_port;
    wire [3:0] status_high = status_mode == INPUT_LOW ? INPUT_PORT[3:0] :
                             status_mode == INPUT_HIGH ? INPUT_PORT[7:4] :
                             {parity_error, timeout_error, 1'b0, 1'b1};
    wire [7:0] status = {status_high, input_command, config_byte[2], input_full, output_full};
    assign irq = config_byte[0] && output_full;

    wire command_replies = input_byte inside {8'h20, 8'ha9, 8'haa, 8'hab, 8'hc0, 8'hd0, 8'he0};
    wire produces_output = input_command ? command_replies : target == INSERT || target == AUXILIARY ||
                           (target == KEYBOARD && config_byte[4]);
    wire device_write = input_full && !input_command && target == KEYBOARD && !config_byte[4];
    wire execute = input_full && !device_write && !testing && (!produces_output || !output_full);
    wire rx_ready = !output_full && !testing && !(execute && produces_output) && !(tx_done && tx_failed);
    wire write_output_port = execute && !input_command && target == OUTPUT_PORT;
    wire a20_command = execute && input_command && (input_byte == 8'hdd || input_byte == 8'hdf);
    wire a20_write = fast_write || write_output_port || a20_command;
    wire buffered_a20_write = buffered_write &&
                              (command_port ? (wdata == 8'hdd || wdata == 8'hdf) : target == OUTPUT_PORT);
    logic [1:0] a20_ack_delay;

    ps2_host #(.WB_HZ(WB_HZ)) link (
        .clk, .reset, .clock_pin(ps2_clock), .data_pin(ps2_data),
        .clock_low(link_clock_low), .data_low(link_data_low), .test_bus(testing),
        .clock_in, .data_in, .inhibit(config_byte[4] || output_full || (execute && produces_output)),
        .tx_valid(device_write && !output_full && !testing), .tx_data(input_byte), .tx_done, .tx_failed,
        .rx_valid, .rx_ready, .rx_data(rx_byte), .rx_parity, .rx_timeout
    );

    always_ff @(posedge clk) begin
        ack <= (access && !fast_write && !buffered_a20_write) ||
               (!reset && pin_update && a20_ack_delay == 1);
        restart <= 1'b0;
        if (reset) begin
            config_byte <= 8'h30;
            target <= KEYBOARD;
            input_full <= 1'b0;
            input_command <= 1'b0;
            output_full <= 1'b0;
            output_byte <= '0;
            a20_enabled <= 1'b1;
            a20_ack_delay <= '0;
            break_pending <= 1'b0;
            parity_error <= 1'b0;
            timeout_error <= 1'b0;
            test_ticks <= '0;
            test_phase <= '0;
            status_mode <= NORMAL_STATUS;
        end else begin
            if (access && !we)
                rdata <= fast_a20_port ? {8'hff, 6'b0, a20_enabled, 1'b0, 16'hffff} :
                         {24'hffffff, command_port ? status : output_byte};
            if (read_data) begin
                output_full <= 1'b0;
                parity_error <= 1'b0;
                timeout_error <= 1'b0;
            end
            if (buffered_write) begin
                input_byte <= wdata;
                input_command <= command_port;
                input_full <= 1'b1;
            end

            if (rx_valid && rx_ready) begin
                if (rx_parity || rx_timeout) begin
                    output_byte <= 8'hff;
                    output_full <= 1'b1;
                    parity_error <= rx_parity;
                    timeout_error <= rx_timeout;
                    break_pending <= 1'b0;
                end else if (config_byte[6] && rx_byte == 8'hf0) begin
                    break_pending <= 1'b1;
                end else begin
                    output_byte <= config_byte[6] && break_pending ? translated | 8'h80 :
                                   config_byte[6] ? translated : rx_byte;
                    output_full <= 1'b1;
                    if (rx_byte != 8'he0 && rx_byte != 8'he1)
                        break_pending <= 1'b0;
                end
            end
            if (tx_done) begin
                input_full <= 1'b0;
                if (tx_failed) begin
                    output_byte <= 8'hff;
                    output_full <= 1'b1;
                    timeout_error <= 1'b1;
                end
            end
            if (line_settled && !test_done) begin
                test_phase <= test_phase + 1'b1;
                test_ticks <= $bits(test_ticks)'(LINE_TICKS);
            end else if (testing) begin
                test_ticks <= test_ticks - 1'b1;
            end
            if (test_done) begin
                output_byte <= line_error;
                output_full <= 1'b1;
                input_full <= 1'b0;
            end

            if (execute) begin
                input_full <= 1'b0;
                target <= KEYBOARD;
                if (input_command) begin
                    status_mode <= NORMAL_STATUS;
                    if (produces_output && input_byte != 8'hab)
                        output_full <= 1'b1;
                    case (input_byte)
                        8'h20: output_byte <= config_byte;
                        8'h60: target <= CONFIG;
                        8'ha9: output_byte <= 8'h01;  // No auxiliary connector.
                        8'haa: begin
                            config_byte <= 8'h74;
                            break_pending <= 1'b0;
                            output_byte <= 8'h55;
                        end
                        8'hab: begin
                            input_full <= 1'b1;
                            test_phase <= '0;
                            test_ticks <= $bits(test_ticks)'(LINE_TICKS);
                        end
                        8'had: config_byte[4] <= 1'b1;
                        8'hae: config_byte[4] <= 1'b0;
                        8'hc0: output_byte <= INPUT_PORT;
                        8'hc1: status_mode <= INPUT_LOW;
                        8'hc2: status_mode <= INPUT_HIGH;
                        8'hd0: output_byte <= {3'b0, output_full, 2'b0, a20_enabled, 1'b1};
                        8'hd1: target <= OUTPUT_PORT;
                        8'hd2: target <= INSERT;
                        8'hd4: target <= AUXILIARY;
                        8'hdd, 8'hdf: ;
                        8'he0: output_byte <= {6'b0, data_in, clock_in};
                        default: restart <= input_byte[7:4] == 4'hf && !input_byte[0];
                    endcase
                end else begin
                    case (target)
                        CONFIG: begin
                            config_byte <= (input_byte & 8'h5d) | 8'h20;
                            break_pending <= 1'b0;
                        end
                        OUTPUT_PORT: restart <= !input_byte[0];
                        INSERT: begin
                            output_byte <= input_byte;
                            output_full <= 1'b1;
                        end
                        KEYBOARD, AUXILIARY: begin
                            output_byte <= 8'hff;
                            output_full <= 1'b1;
                            timeout_error <= 1'b1;
                        end
                        default: ;
                    endcase
                end
            end
            // The first pin-update phase drives A20M#. Leave two CPU clocks
            // before acknowledging the write (Am486 Hardware Reference Manual, 6.2.15).
            if (a20_write) begin
                a20_enabled <= fast_write ? wdata[1] : input_byte[1];
                a20_ack_delay <= 2'd3;
            end else if (pin_update && a20_ack_delay != 0)
                a20_ack_delay <= a20_ack_delay - 1'b1;
            if (fast_write && wdata[0])
                restart <= 1'b1;
        end
    end
endmodule
