module ps2_host #(
    parameter int WB_HZ = 100_000_000
) (
    input  wire        clk, reset,
    input  wire        clock_pin, data_pin,
    output wire        clock_low, data_low,
    output wire        clock_in, data_in,
    input  wire        inhibit, test_bus,
    input  wire        tx_valid,
    input  wire [7:0]  tx_data,
    output logic       tx_done, tx_failed,
    output logic       rx_valid,
    input  wire        rx_ready,
    output logic [7:0] rx_data,
    output logic       rx_parity, rx_timeout
);
    (* ASYNC_REG = "TRUE" *) logic [1:0] clock_sync, data_sync;
    logic [7:0] clock_history;
    logic filtered_clock;
    assign clock_in = filtered_clock;
    assign data_in = data_sync[1];
    wire falling = filtered_clock && clock_history == 0;
    wire rising = !filtered_clock && (&clock_history);

    always_ff @(posedge clk) begin
        if (reset) begin
            clock_sync <= '1;
            data_sync <= '1;
            clock_history <= '1;
            filtered_clock <= 1'b1;
        end else begin
            clock_sync <= {clock_sync[0], clock_pin};
            data_sync <= {data_sync[0], data_pin};
            clock_history <= {clock_history[6:0], clock_sync[1]};
            if (falling || rising)
                filtered_clock <= !filtered_clock;
        end
    end

    typedef enum logic [3:0] {IDLE, RECEIVE, HOLD_CLOCK, REQUEST, TRANSMIT, ACK_BIT, RELEASE_ACK} state_t;
    state_t state;
    localparam int INHIBIT_TICKS = WB_HZ / 8000;       // 125 us, PS/2 minimum 100 us.
    localparam int SETUP_TICKS = WB_HZ / 100_000;      // Data low before releasing clock.
    localparam int TIMEOUT_TICKS = WB_HZ / 50;         // Allow up to 20 ms for a device clock.
    localparam int TICK_BITS = $clog2(TIMEOUT_TICKS + 1);
    logic [TICK_BITS-1:0] ticks;
    logic [3:0] bit_index;
    logic [8:0] receive_bits;
    logic [9:0] transmit_bits;
    logic drive_data;
    wire pending_tx = tx_valid && !tx_done && !rx_valid;
    wire timed_state = state != IDLE && state != HOLD_CLOCK && state != REQUEST;
    assign clock_low = !reset && !test_bus && (state == HOLD_CLOCK || state == REQUEST ||
                                  (state == IDLE && (inhibit || rx_valid)));
    assign data_low = !reset && !test_bus && (state == REQUEST || (state == TRANSMIT && drive_data));

    always_ff @(posedge clk) begin
        tx_done <= 1'b0;
        tx_failed <= 1'b0;
        if (reset || test_bus) begin
            state <= IDLE;
            rx_valid <= 1'b0;
            ticks <= '0;
            bit_index <= '0;
            drive_data <= 1'b0;
        end else begin
            if (rx_ready)
                rx_valid <= 1'b0;
            ticks <= ticks + 1'b1;
            if (timed_state && ticks == TICK_BITS'(TIMEOUT_TICKS)) begin
                state <= IDLE;
                if (state == RECEIVE) begin
                    rx_data <= 8'hff;
                    rx_parity <= 1'b0;
                    rx_timeout <= 1'b1;
                    rx_valid <= 1'b1;
                end else begin
                    tx_done <= 1'b1;
                    tx_failed <= 1'b1;
                end
            end else begin
                case (state)
                    IDLE: begin
                        if (!inhibit && !rx_valid && falling && !data_in) begin
                            bit_index <= '0;
                            ticks <= '0;
                            state <= RECEIVE;
                        end else if (pending_tx && data_in && (clock_in || inhibit)) begin
                            transmit_bits <= {1'b1, ~^tx_data, tx_data};
                            ticks <= '0;
                            state <= HOLD_CLOCK;
                        end else if (!pending_tx) begin
                            ticks <= '0;
                        end else if (ticks == TICK_BITS'(TIMEOUT_TICKS)) begin
                            tx_done <= 1'b1;
                            tx_failed <= 1'b1;
                            ticks <= '0;
                        end
                    end
                    RECEIVE: if (falling) begin
                        ticks <= '0;
                        if (bit_index == 4'd9) begin
                            rx_data <= receive_bits[7:0];
                            rx_parity <= !(^receive_bits);
                            rx_timeout <= !data_in;
                            rx_valid <= 1'b1;
                            state <= IDLE;
                        end else begin
                            receive_bits <= {data_in, receive_bits[8:1]};
                            bit_index <= bit_index + 1'b1;
                        end
                    end
                    HOLD_CLOCK: if (ticks == TICK_BITS'(INHIBIT_TICKS - 1)) begin
                        ticks <= '0;
                        state <= REQUEST;
                    end
                    REQUEST: if (ticks == TICK_BITS'(SETUP_TICKS - 1)) begin
                        ticks <= '0;
                        drive_data <= 1'b1;
                        bit_index <= '0;
                        state <= TRANSMIT;
                    end
                    TRANSMIT: if (falling) begin
                        ticks <= '0;
                        drive_data <= !transmit_bits[0];
                        transmit_bits <= {1'b1, transmit_bits[9:1]};
                        if (bit_index == 4'd9)
                            state <= ACK_BIT;
                        else
                            bit_index <= bit_index + 1'b1;
                    end
                    ACK_BIT: if (falling) begin
                        ticks <= '0;
                        if (data_in) begin
                            tx_done <= 1'b1;
                            tx_failed <= 1'b1;
                            state <= IDLE;
                        end else begin
                            state <= RELEASE_ACK;
                        end
                    end
                    RELEASE_ACK: if (clock_in && data_in) begin
                        tx_done <= 1'b1;
                        state <= IDLE;
                    end
                    default: state <= IDLE;
                endcase
            end
        end
    end
endmodule
