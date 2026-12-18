module i8042 #(
    parameter int WB_HZ = 100_000_000
) (
    input  wire        clk, reset, cyc, stb, we, command_port, fast_a20_port, pin_update,
    input  wire [7:0]  wdata,
    output logic       ack,
    output logic [31:0] rdata,
    input  wire [1:0]  ps2_rx_valid, ps2_tx_done, ps2_tx_failed,
    input  wire [7:0]  ps2_rx_data [0:1],
    output wire [1:0]  ps2_rx_ready, ps2_tx_valid, ps2_enabled,
    output wire [7:0]  ps2_tx_data,
    output wire        irq, aux_irq,
    output logic       a20_enabled,
    output logic       restart
);
    typedef enum logic [2:0] {KEYBOARD, CONFIG, OUTPUT_PORT, INSERT, AUXILIARY, INSERT_AUX} data_target_t;
    data_target_t target;
    logic [7:0] config_byte, input_byte, output_byte;
    logic input_full, output_full, input_command, break_pending;
    logic output_aux, timeout_error;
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

    assign ps2_enabled = ~config_byte[5:4];
    wire aux_receive = !(ps2_rx_valid[0] && ps2_enabled[0]) && ps2_enabled[1];
    wire [7:0] rx_byte = ps2_rx_data[aux_receive];
    wire [7:0] translated = rx_byte < 8'h80 ? SET1[rx_byte[6:0]] :
                            rx_byte == 8'h83 ? 8'h41 : rx_byte == 8'h84 ? 8'h54 : rx_byte;
    wire access = !reset && cyc && stb;
    wire read_data = access && !we && !command_port && !fast_a20_port;
    wire buffered_write = access && we && !input_full && !fast_a20_port;
    wire fast_write = access && we && fast_a20_port;
    wire [3:0] status_high = status_mode == INPUT_LOW ? INPUT_PORT[3:0] :
                             status_mode == INPUT_HIGH ? INPUT_PORT[7:4] :
                             {1'b0, timeout_error, output_full && output_aux, 1'b1};
    wire [7:0] status = {status_high, input_command, config_byte[2], input_full, output_full};
    assign irq = config_byte[0] && output_full && !output_aux;
    assign aux_irq = config_byte[1] && output_full && output_aux;

    wire command_replies = input_byte inside {8'h20, 8'ha9, 8'haa, 8'hab, 8'hc0, 8'hd0, 8'he0};
    wire produces_output = input_command ? command_replies : target == INSERT || target == INSERT_AUX;
    wire device_write = input_full && !input_command && (target == KEYBOARD || target == AUXILIARY);
    wire tx_done = device_write && ps2_tx_done[target == AUXILIARY];
    wire tx_failed = ps2_tx_failed[target == AUXILIARY];
    wire execute = input_full && !device_write && (!produces_output || !output_full);
    wire rx_ready = !output_full && !(execute && produces_output) && !(tx_done && tx_failed);
    assign ps2_rx_ready = rx_ready ? {aux_receive, !aux_receive && ps2_enabled[0]} : 2'b0;
    assign ps2_tx_valid = device_write && !output_full ? {target == AUXILIARY, target == KEYBOARD} : 2'b0;
    assign ps2_tx_data = input_byte;
    wire write_output_port = execute && !input_command && target == OUTPUT_PORT;
    wire a20_command = execute && input_command && (input_byte == 8'hdd || input_byte == 8'hdf);
    wire a20_write = fast_write || write_output_port || a20_command;
    wire buffered_a20_write = buffered_write &&
                              (command_port ? (wdata == 8'hdd || wdata == 8'hdf) : target == OUTPUT_PORT);
    logic [1:0] a20_ack_delay;

    // The 8-bit ISA data and status ports take six 8.33 MHz bus clocks
    // per read. Drivers such as OS/2 MOUSE.SYS count polls for timeouts.
    // Sample the register once at STB and hold its value until ACK.
    localparam int READ_CLOCKS = (WB_HZ / 1_000_000 * 720 + 999) / 1000;
    logic [$clog2(READ_CLOCKS)-1:0] read_delay;
    wire isa_read = access && !we && !fast_a20_port;

    always_ff @(posedge clk) begin
        ack <= (access && !isa_read && !fast_write && !buffered_a20_write) ||
               (!reset && read_delay == 1) ||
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
            read_delay <= '0;
            break_pending <= 1'b0;
            timeout_error <= 1'b0;
            output_aux <= 1'b0;
            status_mode <= NORMAL_STATUS;
        end else begin
            if (isa_read)
                read_delay <= $bits(read_delay)'(READ_CLOCKS - 1);
            else if (read_delay != 0)
                read_delay <= read_delay - 1'b1;
            if (access && !we)
                rdata <= fast_a20_port ? {8'hff, 6'b0, a20_enabled, 1'b0, 16'hffff} :
                         {24'hffffff, command_port ? status : output_byte};
            if (read_data) begin
                output_full <= 1'b0;
                timeout_error <= 1'b0;
            end
            if (buffered_write) begin
                input_byte <= wdata;
                input_command <= command_port;
                input_full <= 1'b1;
                if (!command_port && target == KEYBOARD)
                    config_byte[4] <= 1'b0;
            end

            if (|(ps2_rx_valid & ps2_rx_ready)) begin
                if (!aux_receive && config_byte[6] && rx_byte == 8'hf0) begin
                    break_pending <= 1'b1;
                end else begin
                    output_byte <= aux_receive || !config_byte[6] ? rx_byte :
                                   break_pending ? translated | 8'h80 : translated;
                    output_full <= 1'b1;
                    output_aux <= aux_receive;
                    if (!aux_receive && rx_byte != 8'he0 && rx_byte != 8'he1)
                        break_pending <= 1'b0;
                end
            end
            if (tx_done) begin
                input_full <= 1'b0;
                target <= KEYBOARD;
                if (tx_failed) begin
                    output_byte <= 8'hff;
                    output_full <= 1'b1;
                    timeout_error <= 1'b1;
                    output_aux <= target == AUXILIARY;
                end
            end
            if (execute) begin
                input_full <= 1'b0;
                target <= KEYBOARD;
                if (input_command) begin
                    status_mode <= NORMAL_STATUS;
                    if (produces_output) begin
                        output_full <= 1'b1;
                        output_aux <= 1'b0;
                    end
                    case (input_byte)
                        8'h20: output_byte <= config_byte;
                        8'h60: target <= CONFIG;
                        8'ha7: config_byte[5] <= 1'b1;
                        8'ha8: config_byte[5] <= 1'b0;
                        8'ha9, 8'hab: output_byte <= 8'h00;
                        8'haa: begin
                            config_byte <= 8'h74;
                            break_pending <= 1'b0;
                            output_byte <= 8'h55;
                        end
                        8'had: config_byte[4] <= 1'b1;
                        8'hae: config_byte[4] <= 1'b0;
                        8'hc0: output_byte <= INPUT_PORT;
                        8'hc1: status_mode <= INPUT_LOW;
                        8'hc2: status_mode <= INPUT_HIGH;
                        8'hd0: output_byte <= {2'b0, output_full && output_aux, output_full && !output_aux, 2'b0, a20_enabled, 1'b1};
                        8'hd1: target <= OUTPUT_PORT;
                        8'hd2: target <= INSERT;
                        8'hd3: target <= INSERT_AUX;
                        8'hd4: begin
                            target <= AUXILIARY;
                            config_byte[5] <= 1'b0;
                        end
                        8'hdd, 8'hdf: ;
                        8'he0: output_byte <= 8'h03;
                        default: restart <= input_byte[7:4] == 4'hf && !input_byte[0];
                    endcase
                end else begin
                    case (target)
                        CONFIG: begin
                            config_byte <= input_byte & 8'h7f;
                            break_pending <= 1'b0;
                        end
                        OUTPUT_PORT: restart <= !input_byte[0];
                        INSERT, INSERT_AUX: begin
                            output_byte <= input_byte;
                            output_full <= 1'b1;
                            output_aux <= target == INSERT_AUX;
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
