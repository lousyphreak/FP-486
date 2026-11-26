module pit_counter (
    input  wire       clk, reset, clock_rise, clock_fall, gate,
    input  wire       program_mode, latch_count, latch_status, write_count, read_count,
    input  wire [7:0] wdata,
    output wire [7:0] rdata,
    output wire       out
);
    localparam logic [2:0] TERMINAL = 3'd0, ONE_SHOT = 3'd1, RATE = 3'd2,
                           SQUARE = 3'd3, STROBE_SW = 3'd4, STROBE_HW = 3'd5;

    logic [5:0] control_word;
    wire [1:0] access_mode = control_word[5:4];
    wire [2:0] mode = control_word[2] ? {1'b0, control_word[2:1]} : control_word[3:1];
    wire periodic = mode == RATE || mode == SQUARE;
    wire strobe = mode == STROBE_SW || mode == STROBE_HW;
    wire hardware_triggered = mode == ONE_SHOT || mode == STROBE_HW;

    logic [15:0] count, reload, latched_count;
    logic [7:0] low_byte, latched_status;
    logic read_high, write_high, count_latched, status_latched, null_count;
    logic divisor_written, running, odd_high, strobe_armed, out_state;
    logic previous_gate, gate_edge_pending, sampled_gate, gate_trigger;
    wire gate_rise = gate && !previous_gate;
    wire [15:0] reload_value = mode == SQUARE ? {reload[15:1], 1'b0} : reload;
    wire software_load = null_count && (mode == TERMINAL || mode == STROBE_SW || (periodic && !running));
    wire hardware_load = (periodic || hardware_triggered) && gate_trigger;
    wire load = divisor_written && (software_load || hardware_load);
    wire [15:0] read_value = count_latched ? latched_count : count;
    wire [7:0] count_byte = access_mode == 2'd2 || read_high ? read_value[15:8] : read_value[7:0];
    assign rdata = status_latched ? latched_status : count_byte;
    assign out = (periodic && !gate) || out_state;

    function automatic logic [15:0] decrement(input logic [15:0] value, input logic bcd, two);
        logic [3:0] step;
        logic borrow;
        logic [15:0] decimal_count;
        step = two ? 4'd2 : 4'd1;
        borrow = value[3:0] < step;
        decimal_count[3:0] = value[3:0] - step + (borrow ? 4'd10 : 4'd0);
        for (int digit = 1; digit < 4; digit++) begin
            decimal_count[4 * digit +: 4] = !borrow ? value[4 * digit +: 4] :
                                           value[4 * digit +: 4] == 0 ? 4'd9 :
                                           value[4 * digit +: 4] - 1'b1;
            borrow = borrow && value[4 * digit +: 4] == 0;
        end
        return bcd ? decimal_count : value - {12'b0, step};
    endfunction

    always_ff @(posedge clk) begin
        previous_gate <= gate;
        if (reset) begin
            control_word <= 6'h30;
            count <= '0;
            reload <= '0;
            read_high <= 1'b0;
            write_high <= 1'b0;
            count_latched <= 1'b0;
            status_latched <= 1'b0;
            null_count <= 1'b1;
            divisor_written <= 1'b0;
            running <= 1'b0;
            odd_high <= 1'b0;
            strobe_armed <= 1'b0;
            out_state <= 1'b0;
            gate_edge_pending <= 1'b0;
            sampled_gate <= 1'b0;
            gate_trigger <= 1'b0;
        end else begin
            if (clock_rise) begin
                sampled_gate <= gate;
                gate_trigger <= gate_edge_pending || gate_rise;
                gate_edge_pending <= 1'b0;
            end else if (gate_rise) begin
                gate_edge_pending <= 1'b1;
            end

            if (clock_fall) begin
                // A terminal-count strobe lasts one clock, even if GATE inhibits counting.
                if (strobe)
                    out_state <= 1'b1;
                if (load) begin
                    count <= reload_value;
                    null_count <= 1'b0;
                    running <= 1'b1;
                    odd_high <= reload[0];
                    strobe_armed <= strobe;
                    out_state <= mode != TERMINAL && mode != ONE_SHOT;
                end else if (running && (hardware_triggered || sampled_gate)) begin
                    count <= decrement(count, control_word[0], mode == SQUARE);
                    case (mode)
                        RATE: begin
                            if (count == 1) begin
                                count <= reload;
                                null_count <= 1'b0;
                            end
                            out_state <= count != 2;
                        end
                        SQUARE: begin
                            // Odd divisors hold the high half for one extra clock.
                            if (count == (odd_high ? 16'd0 : 16'd2)) begin
                                count <= reload_value;
                                null_count <= 1'b0;
                                out_state <= !out_state;
                                odd_high <= !out_state && reload[0];
                            end
                        end
                        STROBE_SW, STROBE_HW: if (count == 1 && strobe_armed) begin
                            out_state <= 1'b0;
                            strobe_armed <= 1'b0;
                        end
                        default: if (count == 1)
                            out_state <= 1'b1;
                    endcase
                end
            end
            if (periodic && !gate)
                out_state <= 1'b1;

            if (latch_count && !count_latched) begin
                latched_count <= count;
                count_latched <= 1'b1;
                read_high <= 1'b0;
            end
            if (latch_status && !status_latched) begin
                latched_status <= {out, null_count, control_word};
                status_latched <= 1'b1;
            end

            if (write_count) begin
                if (access_mode == 2'd3)
                    write_high <= !write_high;
                if (access_mode == 2'd3 && !write_high) begin
                    low_byte <= wdata;
                    if (mode == TERMINAL) begin
                        running <= 1'b0;
                        divisor_written <= 1'b0;
                    end
                end else begin
                    case (access_mode)
                        2'd1: reload <= {8'h00, wdata};
                        2'd2: reload <= {wdata, 8'h00};
                        default: reload <= {wdata, low_byte};
                    endcase
                    divisor_written <= 1'b1;
                    null_count <= 1'b1;
                end
                if (mode == TERMINAL)
                    out_state <= 1'b0;
            end

            if (read_count) begin
                if (status_latched) begin
                    status_latched <= 1'b0;
                end else begin
                    if (access_mode == 2'd3)
                        read_high <= !read_high;
                    if (access_mode != 2'd3 || read_high)
                        count_latched <= 1'b0;
                end
            end

            if (program_mode) begin
                control_word <= wdata[5:0];
                out_state <= wdata[3:1] != TERMINAL;
                read_high <= 1'b0;
                write_high <= 1'b0;
                count_latched <= 1'b0;
                status_latched <= 1'b0;
                null_count <= 1'b1;
                divisor_written <= 1'b0;
                running <= 1'b0;
                gate_edge_pending <= 1'b0;
                gate_trigger <= 1'b0;
            end
        end
    end
endmodule
