module bus_trace (
    input  wire         clk, restart, enabled,
    input  wire         cycle_start, cycle_pending, capture_done,
    input  wire [159:0] sample,
    output wire         hold_cycle,
    output wire         tx_valid,
    output wire [7:0]  tx_data,
    input  wire         tx_ready
);
    typedef enum logic [2:0] {IDLE, CAPTURE, SEND_HEADER, LOAD_SAMPLE, SEND_SAMPLE} state_t;
    state_t state = IDLE;
    (* ram_style = "block" *) logic [159:0] samples [0:255];
    logic [8:0] sample_count;
    logic [7:0] read_index;
    logic [4:0] byte_index;
    logic [159:0] read_word;
    logic [31:0] hold_ticks = '0, captured_hold_ticks;
    logic truncated;

    wire begin_capture = enabled && state == IDLE && (cycle_start || cycle_pending);
    wire [79:0] header = {7'b0, truncated, captured_hold_ticks, 7'b0, sample_count,
                          8'h02, 8'hdc, 8'hcd};
    assign hold_cycle = state == SEND_HEADER || state == LOAD_SAMPLE || state == SEND_SAMPLE;
    assign tx_valid = state == SEND_HEADER || state == SEND_SAMPLE;
    assign tx_data = state == SEND_HEADER ? header[{byte_index[3:0], 3'b000} +: 8]
                                          : read_word[{byte_index, 3'b000} +: 8];

    wire [7:0] write_index = begin_capture ? 8'd0 : sample_count[7:0];
    always_ff @(posedge clk) begin
        if (begin_capture || (state == CAPTURE && sample_count != 256))
            samples[write_index] <= sample;
        if (state == LOAD_SAMPLE)
            read_word <= samples[read_index];
    end

    always_ff @(posedge clk) begin
        if (restart) begin
            state <= IDLE;
            hold_ticks <= '0;
        end else begin
            if (hold_cycle && (cycle_start || cycle_pending))
                hold_ticks <= hold_ticks + 1'b1;

            case (state)
                IDLE: if (begin_capture) begin
                    captured_hold_ticks <= hold_ticks;
                    hold_ticks <= '0;
                    sample_count <= 1;
                    truncated <= 1'b0;
                    state <= CAPTURE;
                end
                CAPTURE: begin
                    if (sample_count == 256)
                        truncated <= 1'b1;
                    else
                        sample_count <= sample_count + 1'b1;

                    if (capture_done) begin
                        byte_index <= '0;
                        read_index <= '0;
                        state <= SEND_HEADER;
                    end
                end
                SEND_HEADER: if (tx_ready) begin
                    if (byte_index == 9)
                        state <= LOAD_SAMPLE;
                    else
                        byte_index <= byte_index + 1'b1;
                end
                LOAD_SAMPLE: begin
                    byte_index <= '0;
                    state <= SEND_SAMPLE;
                end
                SEND_SAMPLE: if (tx_ready) begin
                    if (byte_index == 19) begin
                        read_index <= read_index + 1'b1;
                        state <= {1'b0, read_index} + 9'd1 == sample_count ? IDLE : LOAD_SAMPLE;
                    end else
                        byte_index <= byte_index + 1'b1;
                end
            endcase
        end
    end
endmodule
