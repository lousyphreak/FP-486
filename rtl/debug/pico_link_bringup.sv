module pico_link_bringup #(
    parameter int PLL_MULT = 20,
    parameter int PLL_DIV = 5
) (
    input wire clk50,
    output wire pico_sck,
    output logic pico_cs_n = 1,
    inout wire [3:0] pico_data
);
    wire feedback, raw_clk, locked, clk;
    PLLE2_BASE #(.CLKIN1_PERIOD(20.0), .CLKFBOUT_MULT(PLL_MULT), .CLKOUT0_DIVIDE(PLL_DIV)) pll (
        .CLKIN1(clk50), .CLKFBIN(feedback), .CLKFBOUT(feedback),
        .CLKOUT0(raw_clk), .LOCKED(locked), .PWRDWN(1'b0), .RST(1'b0)
    );
    BUFG clk_buffer (.I(raw_clk), .O(clk));
    (* ASYNC_REG = "TRUE" *) logic [2:0] start_sync = 0;
    always_ff @(posedge clk or negedge locked)
        if (!locked) start_sync <= 0;
        else start_sync <= {start_sync[1:0], 1'b1};
    wire reset = !start_sync[2];

    wire capture, shift, drck;
    wire cmd_tdi, cmd_shift, cmd_update, cmd_drck, cmd_selected;
    logic [31:0] cmd_data, cmd_shift_data;
    logic cmd_toggle = 0;
    BSCANE2 #(.JTAG_CHAIN(2)) command_jtag (
        .DRCK(cmd_drck), .SHIFT(cmd_shift), .TDI(cmd_tdi), .UPDATE(cmd_update), .SEL(cmd_selected),
        .TDO(cmd_shift_data[0]), .TCK(), .TMS(), .RUNTEST(), .RESET(), .CAPTURE()
    );
    always_ff @(posedge cmd_drck)
        if (cmd_shift) cmd_shift_data <= {cmd_tdi, cmd_shift_data[31:1]};
    always_ff @(posedge cmd_update)
        if (cmd_selected) begin
            cmd_data <= cmd_shift_data;
            cmd_toggle <= !cmd_toggle;
        end
    (* ASYNC_REG = "TRUE" *) logic [1:0] cmd_sync = 0;
    logic command_seen = 0;

    function automatic [31:0] next_pattern(input logic [31:0] previous);
        logic [31:0] next_word;
        next_word = previous ^ (previous << 13);
        next_word = next_word ^ (next_word >> 17);
        return next_word ^ (next_word << 5);
    endfunction

    typedef enum logic [2:0] {IDLE, LAUNCH_TX, TX, LAUNCH_RX, RX, FINISH} state_t;
    state_t state = IDLE;
    logic [31:0] prng = 0, pairs = 0, rx_errors = 0, frames = 0;
    logic [17:0] target = 0;
    logic [19:0] settle = 0;
    logic [11:0] nibble = 0;
    logic [63:0] cycles = 0;
    logic [7:0] period_ticks = 200;
    logic [3:0] sample_delay = 8;
    logic [1:0] tx_phase = 0;
    logic stuck = 0;
    wire phy_busy, tx_step, rx_step;
    wire [3:0] rx_data;
    wire from_pico = state == LAUNCH_RX || state == RX;
    wire phy_start = state == LAUNCH_TX || state == LAUNCH_RX;
    wire [31:0] symbol_word = nibble[11:3] == 0 ? 32'hc4a7ef5e :
                              nibble[11:3] == 384 ? 32'hffffffff : prng;
    wire [3:0] expected_nibble = symbol_word[{nibble[2:0], 2'b00} +: 4];

    pico_link_phy phy (
        .clk, .reset(reset || state == IDLE),
        .start(phy_start), .from_pico, .period_ticks, .sample_delay, .tx_phase, .nibble_count(16'd3080),
        .tx_data(expected_nibble), .tx_step, .rx_step, .rx_data, .busy(phy_busy),
        .sck(pico_sck), .data(pico_data)
    );
    always_ff @(posedge clk) begin
        cmd_sync <= {cmd_sync[0], cmd_toggle};
        if (reset) begin
            state <= IDLE;
            pico_cs_n <= 1;
        end else if (cmd_sync[1] != command_seen) begin
            command_seen <= cmd_sync[1];
            target <= cmd_data[29:12];
            tx_phase <= cmd_data[31:30];
            sample_delay <= cmd_data[11:8];
            period_ticks <= cmd_data[7:0];
            pairs <= 0;
            rx_errors <= 0;
            frames <= 0;
            cycles <= 0;
            stuck <= 0;
            pico_cs_n <= cmd_data[29:12] == 0;
            state <= cmd_data[29:12] == 0 ? IDLE : LAUNCH_TX;
        end else begin
            if (state != IDLE && state != FINISH)
                cycles <= cycles + 1'b1;
            if (tx_step || rx_step) begin
                nibble <= nibble + 1'b1;
                if (nibble[2:0] == 7 && nibble[11:3] != 0)
                    prng <= next_pattern(prng);
            end
            case (state)
                LAUNCH_TX: begin
                    state <= TX;
                    nibble <= 0;
                    prng <= 32'h29b48fc3;
                end
                TX: if (!phy_busy) begin
                    pico_cs_n <= 1;
                    state <= LAUNCH_RX;
                end
                LAUNCH_RX: begin
                    state <= RX;
                    nibble <= 0;
                    prng <= 32'h825a467d;
                end
                RX: begin
                    if (rx_step && rx_data != expected_nibble)
                        rx_errors <= rx_errors + 1'b1;
                    if (!phy_busy) begin
                        if (nibble != 3080)
                            stuck <= 1;
                        pairs <= pairs + 1'b1;
                        frames <= frames + 1'b1;
                        pico_cs_n <= 0;
                        if (pairs + 1 == {14'd0, target}) begin
                            state <= FINISH;
                            settle <= 20'd999999;
                        end else begin
                            state <= LAUNCH_TX;
                        end
                    end
                end
                FINISH: if (settle == 0) begin
                    pico_cs_n <= 1;
                    state <= IDLE;
                end else settle <= settle - 1'b1;
                default: ;
            endcase
        end
    end

    logic [255:0] status;
    BSCANE2 #(.JTAG_CHAIN(1)) status_jtag (
        .DRCK(drck), .CAPTURE(capture), .SHIFT(shift), .TDO(status[0]),
        .RESET(), .RUNTEST(), .SEL(), .TCK(), .TDI(), .TMS(), .UPDATE()
    );
    wire [31:0] flags = {5'd0, tx_phase, pico_cs_n, stuck, sample_delay, period_ticks, state, pico_data, phy_busy, locked, reset, 1'b0};
    always_ff @(posedge drck)
        if (capture) status <= {cycles, frames, {14'd0,target}, rx_errors, pairs, flags, 32'h46504c4b};
        else if (shift) status <= {1'b0, status[255:1]};
endmodule
