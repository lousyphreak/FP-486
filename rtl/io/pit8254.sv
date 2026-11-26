module pit8254 #(
    parameter int WB_HZ = 100_000_000
) (
    input  wire        clk, reset, cyc, stb, we, system_port,
    input  wire [3:0]  sel,
    input  wire [31:0] wdata,
    output logic       ack,
    output logic [31:0] rdata,
    output wire        irq, speaker
);
    localparam int PHASE_BITS = $clog2(WB_HZ);
    localparam logic [PHASE_BITS:0] PERIOD = (PHASE_BITS+1)'(WB_HZ);
    localparam logic [PHASE_BITS:0] HALF_PERIOD = PERIOD >> 1;
    logic [PHASE_BITS-1:0] phase;
    wire [PHASE_BITS:0] next_phase = {1'b0, phase} + (PHASE_BITS+1)'(1_193_182);
    wire clock_fall = next_phase >= PERIOD;
    wire clock_rise = {1'b0, phase} < HALF_PERIOD && next_phase >= HALF_PERIOD;

    always_ff @(posedge clk) begin
        if (reset)
            phase <= '0;
        else
            phase <= clock_fall ? PHASE_BITS'(next_phase - PERIOD) : PHASE_BITS'(next_phase);
    end

    wire access = cyc && stb && !reset;
    wire byte_access = access && |sel;
    wire [1:0] lane = sel[0] ? 2'd0 : sel[1] ? 2'd1 : sel[2] ? 2'd2 : 2'd3;
    wire [7:0] write_byte = wdata[8 * lane +: 8];
    wire write_control = byte_access && we && !system_port && lane == 2'd3;
    wire read_back = write_control && write_byte[7:6] == 2'd3;
    wire [7:0] read_byte [0:3];
    wire [2:0] counter_out;
    logic [3:0] port_b;
    logic previous_out1, refresh_toggle;
    assign read_byte[3] = 8'hff;
    assign irq = counter_out[0];
    assign speaker = port_b[1] && counter_out[2];

    always_ff @(posedge clk) begin
        ack <= access;
        if (access && !we) begin
            rdata <= 32'hffffffff;
            if (system_port)
                rdata[15:8] <= {2'b0, counter_out[2], refresh_toggle, port_b};
            else if (byte_access)
                rdata[8 * lane +: 8] <= read_byte[lane];
        end

        previous_out1 <= counter_out[1];
        if (reset) begin
            port_b <= '0;
            refresh_toggle <= 1'b0;
        end else begin
            if (access && system_port && we)
                port_b <= wdata[11:8];
            if (previous_out1 && !counter_out[1])
                refresh_toggle <= !refresh_toggle;
        end
    end

    for (genvar ch = 0; ch < 3; ch++) begin : channels
        wire data_port = byte_access && !system_port && lane == 2'(ch);
        wire channel_control = write_control && write_byte[7:6] == 2'(ch);
        wire latch_request = read_back && write_byte[ch + 1];
        pit_counter counter (
            .clk, .reset, .clock_rise, .clock_fall, .gate(ch == 2 ? port_b[0] : 1'b1),
            .program_mode(channel_control && write_byte[5:4] != 0),
            .latch_count((channel_control && write_byte[5:4] == 0) || (latch_request && !write_byte[5])),
            .latch_status(latch_request && !write_byte[4]),
            .write_count(data_port && we), .read_count(data_port && !we),
            .wdata(write_byte), .rdata(read_byte[ch]), .out(counter_out[ch])
        );
    end
endmodule
