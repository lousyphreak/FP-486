module uart16550_line (
    input  wire       clk, reset, baud_tick,
    input  wire [6:0] line_control,
    input  wire       serial_in,
    output wire       serial_out,
    input  wire       tx_valid,
    input  wire [7:0] tx_data,
    output wire       tx_take, tx_idle,
    output logic      rx_valid,
    output logic [7:0] rx_data,
    output logic [2:0] rx_errors,
    output wire [7:0] character_ticks
);
    wire [3:0] data_bits = 4'd5 + {2'b00, line_control[1:0]};
    wire parity_enabled = line_control[3];
    wire [5:0] stop_ticks = !line_control[2] ? 6'd16 : data_bits == 5 ? 6'd24 : 6'd32;
    wire [3:0] payload_symbols = 4'd1 + data_bits + {3'b000, parity_enabled};
    assign character_ticks = {payload_symbols, 4'b0000} + {2'b00, stop_ticks};

    function automatic logic parity_bit(input logic [7:0] data);
        return line_control[5] ? !line_control[4] : (^{data, !line_control[4]});
    endfunction

    logic [10:0] tx_frame;
    always_comb begin
        tx_frame = '1;
        tx_frame[0] = 1'b0;
        for (int bit_index = 0; bit_index < 8; bit_index++)
            if (bit_index < data_bits)
                tx_frame[bit_index + 1] = tx_data[bit_index];
        if (parity_enabled)
            tx_frame[data_bits + 4'd1] = parity_bit(tx_data & (8'hff >> (4'd8 - data_bits)));
    end

    logic [10:0] tx_shift;
    logic [5:0] tx_ticks_left;
    logic [3:0] tx_symbols_left;
    logic [5:0] tx_stop_ticks;
    assign tx_idle = tx_ticks_left == 0;
    assign tx_take = baud_tick && tx_valid &&
                     (tx_idle || (tx_ticks_left == 1 && tx_symbols_left == 0));
    assign serial_out = tx_shift[0] && !line_control[6];

    always_ff @(posedge clk) begin
        if (reset) begin
            tx_shift <= '1;
            tx_ticks_left <= '0;
            tx_symbols_left <= '0;
        end else if (tx_take) begin
            tx_shift <= tx_frame;
            tx_ticks_left <= 6'd16;
            tx_symbols_left <= payload_symbols;
            tx_stop_ticks <= stop_ticks;
        end else if (baud_tick && !tx_idle) begin
            tx_ticks_left <= tx_ticks_left - 1'b1;
            if (tx_ticks_left == 1 && tx_symbols_left != 0) begin
                tx_shift <= {1'b1, tx_shift[10:1]};
                tx_symbols_left <= tx_symbols_left - 1'b1;
                tx_ticks_left <= tx_symbols_left == 1 ? tx_stop_ticks : 6'd16;
            end
        end
    end

    typedef enum logic [2:0] {
        RX_IDLE, RX_START, RX_DATA, RX_PARITY, RX_STOP, RX_BREAK_CHECK, RX_MARK
    } rx_state_t;
    rx_state_t rx_state;
    logic [5:0] rx_ticks_left;
    logic [2:0] rx_bit;
    logic rx_bad_parity, rx_all_low;

    always_ff @(posedge clk) begin
        rx_valid <= 1'b0;
        if (reset) begin
            rx_state <= RX_IDLE;
        end else if (baud_tick) begin
            case (rx_state)
                RX_IDLE: if (!serial_in) begin
                    rx_ticks_left <= 6'd8;
                    rx_state <= RX_START;
                end
                RX_MARK: begin
                    if (!serial_in)
                        rx_ticks_left <= 6'd2;
                    else if (rx_ticks_left == 1)
                        rx_state <= RX_IDLE;
                    else
                        rx_ticks_left <= rx_ticks_left - 1'b1;
                end
                RX_BREAK_CHECK: begin
                    rx_ticks_left <= rx_ticks_left - 1'b1;
                    if (serial_in || rx_ticks_left == 1) begin
                        rx_errors <= {!serial_in, 1'b1, rx_bad_parity};
                        rx_valid <= 1'b1;
                        rx_ticks_left <= 6'd2;
                        rx_state <= serial_in ? RX_IDLE : RX_MARK;
                    end
                end
                default: begin
                    rx_ticks_left <= rx_ticks_left - 1'b1;
                    if (rx_ticks_left == 1) begin
                        rx_ticks_left <= 6'd16;
                        case (rx_state)
                            RX_START: begin
                                rx_data <= '0;
                                rx_bit <= '0;
                                rx_bad_parity <= 1'b0;
                                rx_all_low <= 1'b1;
                                rx_state <= serial_in ? RX_IDLE : RX_DATA;
                            end
                            RX_DATA: begin
                                rx_data[rx_bit] <= serial_in;
                                rx_all_low <= rx_all_low && !serial_in;
                                if ({1'b0, rx_bit} == data_bits - 1'b1)
                                    rx_state <= parity_enabled ? RX_PARITY : RX_STOP;
                                else
                                    rx_bit <= rx_bit + 1'b1;
                            end
                            RX_PARITY: begin
                                rx_bad_parity <= serial_in != parity_bit(rx_data);
                                rx_all_low <= rx_all_low && !serial_in;
                                rx_state <= RX_STOP;
                            end
                            RX_STOP: begin
                                if (!serial_in && rx_all_low) begin
                                    rx_ticks_left <= stop_ticks - 6'd8;
                                    rx_state <= RX_BREAK_CHECK;
                                end else begin
                                    rx_errors <= {1'b0, !serial_in, rx_bad_parity};
                                    rx_valid <= 1'b1;
                                    rx_state <= RX_IDLE;
                                end
                            end
                            default: rx_state <= RX_IDLE;
                        endcase
                    end
                end
            endcase
        end
    end
endmodule
