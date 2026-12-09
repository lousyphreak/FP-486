// Converts the active synth's output to one stereo sample per request from
// the 48 kHz HDMI side: the SC-55 at 64 kHz on Mk I or 48 MHz / (25 * (slots
// + 2)) on Mk II and ST, or the LA32 at 32 kHz. All rates come from the board
// crystal, so the step between output positions is an exact fraction of input
// samples: 4/3 on Mk I, 40 / (slots + 2) on Mk II and ST, and 2/3 on the LA32.
// Each output is a 64-tap windowed-sinc interpolation between 128 stored
// filter phases, with the weights linearly interpolated between neighbouring
// phases. The SC-55 table cuts off at 21 kHz for a 64 kHz input and the LA32
// table at 15 kHz. Unit gain is 2^17.
//
// Output n + num/den reads inputs n - 31 to n + 32 from a 128-sample history.
// The read position trails the newest input by about 48 samples, 0.75 ms.
// If it drifts outside the safe window, it restarts there and slips counts it.
module synth_resampler #(
    parameter COEFFICIENT_FILE = "synth_resampler.mem"
) (
    input  wire         clk, reset,
    input  wire         active,
    input  wire         gp4, la32,
    input  wire [4:0]   voice_slots,
    input  wire         in_valid,
    input  wire signed [15:0] in_left, in_right,
    input  wire         request,
    output logic        out_valid,
    output logic signed [15:0] out_left, out_right,
    output logic [15:0] slips
);
    localparam int TAPS = 64;
    localparam logic [15:0] TARGET = 16'd48;

    // Filter weights, two tables of 128 phases of 64 taps, filling eight
    // RAMB36 tiles.
    (* rom_style = "block" *) logic [17:0] weights [0:16383];
    initial $readmemh(COEFFICIENT_FILE, weights);

    // Step per output and the phase scale num * 2^17 / den.
    logic [5:0] den, step_int, step_frac;
    logic [16:0] reciprocal;
    wire [5:0] slot_den = 6'(voice_slots) + 6'd2;
    logic [16:0] reciprocals [0:63];
    logic [5:0] quotients [0:63], remainders [0:63];
    for (genvar d = 0; d < 64; d++) begin : step_table
        assign reciprocals[d] = d < 2 ? 17'd0 : 17'((131072 + d / 2) / d);
        assign quotients[d] = d < 2 ? 6'd0 : 6'(40 / d);
        assign remainders[d] = d < 2 ? 6'd0 : 6'(40 % d);
    end
    logic weight_table;
    always_ff @(posedge clk) begin
        weight_table <= la32;
        den <= gp4 && !la32 ? slot_den : 6'd3;
        step_int <= la32 ? 6'd0 : gp4 ? quotients[slot_den] : 6'd1;
        step_frac <= la32 ? 6'd2 : gp4 ? remainders[slot_den] : 6'd1;
        reciprocal <= gp4 && !la32 ? reciprocals[slot_den] : 17'(131072 / 3 + 1);
    end

    // Input history.
    (* ram_style = "distributed" *) logic [31:0] history [0:127];
    logic [15:0] written;
    always_ff @(posedge clk) begin
        if (reset || !active)
            written <= '0;
        else if (in_valid)
            written <= written + 1'b1;
        if (in_valid)
            history[written[6:0]] <= {in_left, in_right};
    end

    // Output position.
    logic [15:0] position;
    logic [5:0] num;
    logic synced;
    wire [15:0] distance = written - position;
    wire in_window = distance >= 16'd34 && distance <= 16'd96;

    typedef enum logic [2:0] {IDLE, SETUP, PHASE, RUN, FINISH} state_t;
    state_t state;
    logic [6:0] tap;
    logic [6:0] phase;
    logic [9:0] fraction;
    logic [6:0] base;
    logic [16:0] phase_product;
    // Pipeline: read, weight difference, interpolated weight, products, sums.
    logic [4:0] valid_pipe;
    logic last_phase;
    logic [17:0] weight_a, weight_b;
    logic [31:0] sample, sample_d1;
    logic signed [15:0] left_d2, right_d2, left_d3, right_d3;
    logic signed [18:0] weight_delta;
    logic signed [17:0] weight_a_d1, weight_a_d2;
    logic signed [28:0] delta_product;
    logic signed [18:0] weight;
    logic signed [34:0] product_left, product_right;
    logic signed [41:0] sum_left, sum_right;
    logic zero_b;

    wire [13:0] address_a = {weight_table, phase, tap[5:0]};
    wire [13:0] address_b = last_phase ? {weight_table, 7'd0, tap[5:0] - 6'd1} : {weight_table, phase + 7'd1, tap[5:0]};

    function automatic logic signed [15:0] saturate(input logic signed [41:0] value);
        logic signed [41:0] rounded = (value + 42'sd65536) >>> 17;
        if (rounded > 42'sd32767) return 16'sh7fff;
        if (rounded < -42'sd32768) return 16'sh8000;
        return 16'(rounded);
    endfunction

    always_ff @(posedge clk) begin
        out_valid <= 1'b0;
        // Stage 1: weights and sample.
        weight_a <= weights[address_a];
        weight_b <= weights[address_b];
        zero_b <= last_phase && tap[5:0] == 0;
        sample <= history[7'(base + tap[6:0])];
        // Stage 2: difference toward the next phase.
        weight_delta <= (zero_b ? 19'sd0 : 19'(signed'(weight_b))) - 19'(signed'(weight_a));
        weight_a_d1 <= weight_a;
        sample_d1 <= sample;
        // Stage 3: scaled difference.
        delta_product <= weight_delta * $signed({1'b0, fraction});
        weight_a_d2 <= weight_a_d1;
        {left_d2, right_d2} <= sample_d1;
        // Stage 4: interpolated weight.
        weight <= 19'(weight_a_d2) + 19'(delta_product >>> 10);
        left_d3 <= left_d2;
        right_d3 <= right_d2;
        // Stage 5: products, then sums.
        product_left <= left_d3 * weight;
        product_right <= right_d3 * weight;
        if (valid_pipe[4]) begin
            sum_left <= sum_left + 42'(product_left);
            sum_right <= sum_right + 42'(product_right);
        end
        valid_pipe <= {valid_pipe[3:0], state == RUN};

        if (reset) begin
            state <= IDLE;
            synced <= 1'b0;
            slips <= '0;
            valid_pipe <= '0;
        end else begin
            case (state)
                IDLE: if (request) begin
                    if (!active) begin
                        synced <= 1'b0;
                        {out_left, out_right} <= '0;
                        out_valid <= 1'b1;
                    end else if (!synced || !in_window) begin
                        // Start again behind the newest input once the
                        // history holds every sample the filter reads.
                        if (synced && slips != '1) slips <= slips + 1'b1;
                        synced <= 1'b0;
                        if (written >= TARGET + 16'd32) begin
                            position <= written - TARGET;
                            num <= '0;
                            synced <= 1'b1;
                            state <= SETUP;
                        end else begin
                            {out_left, out_right} <= '0;
                            out_valid <= 1'b1;
                        end
                    end else begin
                        state <= SETUP;
                    end
                end
                SETUP: begin
                    phase_product <= 17'(23'(num) * 23'(reciprocal));
                    base <= 7'(position - 16'd31);
                    tap <= '0;
                    sum_left <= '0;
                    sum_right <= '0;
                    state <= PHASE;
                end
                PHASE: begin
                    phase <= phase_product[16:10];
                    fraction <= phase_product[9:0];
                    last_phase <= &phase_product[16:10];
                    state <= RUN;
                end
                RUN: begin
                    tap <= tap + 1'b1;
                    if (tap == 7'(TAPS - 1)) state <= FINISH;
                end
                FINISH: if (valid_pipe == 0) begin
                    out_left <= saturate(sum_left);
                    out_right <= saturate(sum_right);
                    out_valid <= 1'b1;
                    // Advance by step_int + step_frac / den.
                    if (num + step_frac >= den) begin
                        num <= num + step_frac - den;
                        position <= position + 16'(step_int) + 16'd1;
                    end else begin
                        num <= num + step_frac;
                        position <= position + 16'(step_int);
                    end
                    state <= IDLE;
                end
                default: state <= IDLE;
            endcase
        end
    end
endmodule
