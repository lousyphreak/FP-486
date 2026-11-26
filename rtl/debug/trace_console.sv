module trace_console #(
    parameter int WB_HZ = 100_000_000
) (
    input  wire         wb_clk, clock_ready, uart_rx,
    input  wire         cycle_start, cycle_pending, capture_done,
    input  wire [159:0] sample,
    output wire         uart_tx, restart, trace_hold
);
    wire [7:0] rx_data;
    wire rx_valid, tx_busy;
    logic trace_enabled = 1'b0;
    assign restart = rx_valid && (rx_data == "T" || rx_data == "G");
    always_ff @(posedge wb_clk)
        if (!clock_ready || restart)
            trace_enabled <= restart && rx_data == "T";

    wire trace_valid;
    wire [7:0] trace_byte;
    logic [1:0] reply_left = '0;
    logic [7:0] reply_command;
    wire [7:0] reply_byte = reply_left == 3 ? 8'hcd : reply_left == 2 ? 8'hdc : reply_command;
    always_ff @(posedge wb_clk) begin
        if (restart) begin
            reply_command <= rx_data;
            reply_left <= 3;
        end else if (reply_left != 0 && !tx_busy) begin
            reply_left <= reply_left - 1'b1;
        end
    end

    bus_trace trace (
        .clk(wb_clk), .restart, .enabled(trace_enabled), .cycle_start, .cycle_pending, .capture_done,
        .sample, .hold_cycle(trace_hold), .tx_valid(trace_valid), .tx_data(trace_byte),
        .tx_ready(reply_left == 0 && !tx_busy)
    );

    // The existing UART truncates the clock period to whole ns. Use an
    // integral reference period and scale the bit rate to get the right ticks.
    localparam int UART_REFERENCE_HZ = 100_000_000;
    localparam int UART_REFERENCE_RATE = 64'd115_200 * UART_REFERENCE_HZ / WB_HZ;
    uart_rx #(.BIT_RATE(UART_REFERENCE_RATE), .CLK_HZ(UART_REFERENCE_HZ)) receiver (
        .clk(wb_clk), .resetn(clock_ready), .uart_rxd(uart_rx), .uart_rx_en(1'b1),
        .uart_rx_valid(rx_valid), .uart_rx_data(rx_data), .uart_rx_break()
    );
    uart_tx #(.BIT_RATE(UART_REFERENCE_RATE), .CLK_HZ(UART_REFERENCE_HZ)) transmitter (
        .clk(wb_clk), .resetn(clock_ready), .uart_txd(uart_tx), .uart_tx_busy(tx_busy),
        .uart_tx_en(reply_left != 0 || trace_valid), .uart_tx_data(reply_left != 0 ? reply_byte : trace_byte)
    );
endmodule
