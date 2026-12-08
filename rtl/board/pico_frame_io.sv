module pico_frame_io #(
    parameter int BYTES = 224
) (
    input  wire        clk, reset, ref_clk,
    input  wire        write_byte, start,
    input  wire [7:0]  offset, write_data,
    output wire [7:0]  read_data,
    output wire        busy, done, received,
    output wire        pico_sck,
    output logic       pico_cs_n = 1,
    inout  wire [3:0]  pico_data
);
    // Each RAM has one writer. The two toggles hand off the completed buffers
    // and keep both interfaces away from the same buffer during modification.
    logic [7:0] tx_ram [0:BYTES-1], rx_ram [0:BYTES-1];
    logic request = 0, reply = 0, result = 0;
    (* ASYNC_REG = "TRUE" *) logic [1:0] request_sync = '0, reply_sync = '0;
    (* ASYNC_REG = "TRUE" *) logic [1:0] ref_reset = '1;
    logic seen = 0;
    assign read_data = rx_ram[offset];
    assign busy = request != reply_sync[1];
    assign done = reply_sync[1] != seen;
    assign received = result;

    always_ff @(posedge clk) begin
        reply_sync <= {reply_sync[0], reply};
        seen <= reply_sync[1];
        if (write_byte)
            tx_ram[offset] <= write_data;
        if (start)
            request <= !request;
    end

    always_ff @(posedge ref_clk)
        ref_reset <= {ref_reset[0], reset};

    typedef enum logic [2:0] {RECOVER, IDLE, START_TX, TX, START_RX, RX} state_t;
    state_t state = RECOVER;
    localparam int TIMEOUT = 200_000_000 / 5;
    localparam int RESET_GAP = 200_000_000 / 50;
    logic [$clog2(TIMEOUT+1)-1:0] timer = 0;
    logic [8:0] nibble;
    logic [3:0] low_nibble;
    wire from_pico = state == START_RX || state == RX;
    wire tx_step, rx_step, phy_busy;
    wire [3:0] rx_data;
    // The nibble counter moves only on PHY steps, at least four ticks
    // apart, so the next nibble can be read one tick ahead.
    logic [3:0] tx_nibble;
    pico_link_phy phy (
        .clk(ref_clk), .reset(ref_reset[1] || state == RECOVER),
        .start(state == START_TX || state == START_RX), .from_pico,
        .period_ticks(8'd4), .sample_delay(4'd8), .tx_phase(2'd1), .nibble_count(16'(2*BYTES)),
        .tx_data(tx_nibble), .tx_step, .rx_step, .rx_data,
        .busy(phy_busy), .sck(pico_sck), .data(pico_data)
    );

    always_ff @(posedge ref_clk) begin
        request_sync <= {request_sync[0], request};
        tx_nibble <= nibble[0] ? tx_ram[nibble[8:1]][7:4] : tx_ram[nibble[8:1]][3:0];
        if (tx_step || rx_step)
            nibble <= nibble + 1'b1;
        if (rx_step) begin
            if (nibble[0])
                rx_ram[nibble[8:1]] <= {rx_data, low_nibble};
            else
                low_nibble <= rx_data;
        end
        if (ref_reset[1]) begin
            state <= RECOVER;
            pico_cs_n <= 1;
            result <= 0;
            timer <= $bits(timer)'(RESET_GAP);
        end else if ((state == TX || state == RX) && phy_busy && timer == 0) begin
            state <= RECOVER;
            pico_cs_n <= 1;
            result <= 0;
            reply <= request_sync[1];
            timer <= $bits(timer)'(RESET_GAP);
        end else begin
            if (timer != 0)
                timer <= timer - 1'b1;
            case (state)
                RECOVER: if (timer == 0)
                    state <= IDLE;
                IDLE: if (request_sync[1] != reply) begin
                    pico_cs_n <= 0;
                    state <= START_TX;
                end
                START_TX: begin
                    nibble <= 0;
                    timer <= $bits(timer)'(TIMEOUT);
                    state <= TX;
                end
                TX: if (!phy_busy) begin
                    pico_cs_n <= 1;
                    state <= START_RX;
                end
                START_RX: begin
                    nibble <= 0;
                    timer <= $bits(timer)'(TIMEOUT);
                    state <= RX;
                end
                RX: if (!phy_busy) begin
                    result <= 1;
                    reply <= request_sync[1];
                    state <= IDLE;
                end
                default: state <= RECOVER;
            endcase
        end
    end
endmodule
