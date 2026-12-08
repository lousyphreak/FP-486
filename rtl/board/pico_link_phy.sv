module pico_link_phy (
    input wire clk, reset, start, from_pico,
    input wire [7:0] period_ticks,
    input wire [3:0] sample_delay,
    input wire [1:0] tx_phase,
    input wire [15:0] nibble_count,
    input wire [3:0] tx_data,
    output wire tx_step,
    output logic rx_step = 0,
    output wire [3:0] rx_data,
    output wire busy,
    (* IOB = "TRUE" *) output logic sck = 0,
    inout wire [3:0] data
);
    // At 200 MHz two ticks give a 10 ns SCK pulse at every link speed.
    // READY is held low on D0 until the longer acknowledgement pulse.
    typedef enum logic [2:0] {IDLE, READY, ACK_HIGH, ACK_LOW, TRANSFER, TAIL} state_t;
    state_t state = IDLE;
    (* ASYNC_REG = "TRUE" *) logic [1:0] ready_n = '1;
    logic [7:0] ticks;
    logic [15:0] remaining, sample_strobes = 0;
    // remaining == 0, registered for the 200 MHz step decode.
    logic finished = 1;
    (* IOB = "TRUE" *) logic [3:0] output_bits = '1;
    (* IOB = "TRUE" *) logic [3:0] input_bits;
    logic drive = 0;
    logic launch_q = 0;

    wire launch = state == TRANSFER && ticks == 0 && !finished;
    wire prepare = state == TRANSFER && !finished && ticks == {6'b0, tx_phase};
    assign busy = state != IDLE;
    // Phase 1/2 launch data 5/10 ns ahead of SCK. Phase 3 launches data
    // one tick after SCK. The full nibble period is held at every phase.
    assign tx_step = !from_pico && (tx_phase == 3 ? launch_q : prepare);
    assign rx_data = input_bits;
    assign data = drive ? output_bits : 4'bz;

    always_ff @(posedge clk) begin
        input_bits <= data;
        ready_n <= {ready_n[0], input_bits[0]};
        sample_strobes <= {sample_strobes[14:0], launch && from_pico};
        rx_step <= sample_strobes[sample_delay];
        launch_q <= launch;

        if (tx_step) begin
            drive <= 1;
            output_bits <= tx_data;
        end

        if (ticks != 0)
            ticks <= ticks - 1'b1;
        if (reset) begin
            state <= IDLE;
            sck <= 0;
            drive <= 0;
            sample_strobes <= 0;
            rx_step <= 0;
            launch_q <= 0;
        end else case (state)
            IDLE: if (start) begin
                remaining <= nibble_count;
                finished <= nibble_count == 0;
                state <= READY;
            end
            READY: if (!ready_n[1]) begin
                sck <= 1;
                ticks <= 7;
                state <= ACK_HIGH;
            end
            ACK_HIGH: if (ticks == 0) begin
                sck <= 0;
                ticks <= 15;
                state <= ACK_LOW;
            end
            ACK_LOW: if (ticks == 0) begin
                ticks <= tx_phase == 3 ? 8'd0 : {6'b0, tx_phase};
                state <= TRANSFER;
            end
            TRANSFER: begin
                if (launch) begin
                    sck <= 1;
                    ticks <= period_ticks - 1'b1;
                    remaining <= remaining - 1'b1;
                    finished <= remaining == 1;
                end
                if (ticks == period_ticks - 2)
                    sck <= 0;
                if (ticks == 0 && finished) begin
                    ticks <= 15;
                    state <= TAIL;
                end
            end
            TAIL: if (ticks == 0) begin
                drive <= 0;
                state <= IDLE;
            end
            default: state <= IDLE;
        endcase
    end
endmodule
