// Converts the Sound Blaster DSP's output to one stereo sample per request
// from the 48 kHz HDMI side. The DSP times its frames with a phase
// accumulator: dac_valid marks a frame taking effect, and dac_phase is the
// fraction of a frame period elapsed since the latest frame's ideal instant.
// In the cycle of dac_valid, dac_phase already refers to the new frame; a
// lead or lag of up to three clocks between the two is tolerated.
//
// While frames stream, each request reads the position latest frame +
// dac_phase / 65536 - 66, which is exact, and interpolates there with a
// 128-tap Kaiser-windowed sinc whose cutoff is 0.475 times the input rate.
// The kernel is in input-sample units, so one table serves every rate below
// 48 kHz. The weights are linearly interpolated between table points 1/256
// input sample apart. Unit gain is 2^21.
//
// When frames stop (the end of a DMA block, a pause, direct DAC writes),
// the position runs on at the last measured rate and the current DAC value
// fills the history, one copy per frame period, so the end of the stream
// plays out and settles on the held value. Once the filter sees only copies,
// requests read the DAC value directly, as a zero-order hold that follows
// direct writes at once. A stream that resumes before that continues from
// the running position: an offset of up to two samples keeps the output
// continuous and then moves to a whole number of samples by 2^-16 sample
// per request, so a DSP whose accumulator keeps running between blocks is
// followed exactly again. A stream that starts from the hold sees a history
// filled with the held value. dac_muted silences the input.
module sb_resampler #(
    parameter COEFFICIENT_FILE = "sb_resampler.mem"
) (
    input  wire         clk, reset,
    input  wire         dac_valid,
    input  wire signed [15:0] dac_left, dac_right,
    input  wire [15:0]  dac_phase,
    input  wire         dac_streaming, dac_muted,
    input  wire         request,
    output logic        out_valid,
    output logic signed [15:0] out_left, out_right
);
    localparam int TAPS = 128;
    // Output delay in input samples: half the kernel plus room for the offset.
    localparam logic [15:0] DELAY = 16'(TAPS / 2 + 2);
    // Copies needed before the filter reads nothing else.
    localparam logic [7:0] HOLD_COUNT = 8'(TAPS + 4);
    // Cycles of tolerated misalignment between dac_valid and dac_phase.
    localparam int GUARD = 4;
    // The running position advances at least 1/16 sample per request, so the
    // history fills with copies within 45 ms.
    localparam logic [23:0] MIN_STEP = 24'h100000;
    // The offset moves toward a whole sample by 2^-16 sample per request.
    localparam logic signed [39:0] SLEW_STEP = 40'sd256;

    // Right half of the kernel, 1/256 input sample apart, in 11 RAMB36 tiles.
    (* rom_style = "block" *) logic [21:0] weights [0:16383];
    initial $readmemh(COEFFICIENT_FILE, weights);

    // Input history. Entries older than the newest `fresh` read as `held`.
    (* ram_style = "distributed" *) logic [31:0] history [0:255];
    logic [15:0] count;
    logic [7:0] fresh, copies;
    logic [31:0] held, value_q;
    wire [31:0] value = dac_muted ? '0 : {dac_left, dac_right};
    wire frame = dac_valid && dac_streaming;

    // Frames are locked to the DSP's phase from a frame until the stream
    // stops or the phase wraps without one.
    logic locked, lock_broken, refill;
    logic [16:0] since_frame;
    logic [1:0] phase_q;
    logic [GUARD-1:0] wraps;
    wire wrap = phase_q == 2'b11 && dac_phase[15:14] == 2'b00;
    wire missed = wraps[GUARD-1] && since_frame > 17'(2 * GUARD);
    wire unlock = !dac_streaming || missed || &since_frame;
    wire hold = !locked && copies >= HOLD_COUNT;

    typedef enum logic [2:0] {IDLE, WAIT, DECIDE, SETUP, RUN, FINISH} state_t;
    state_t state;
    logic [2:0] wait_count;
    // Sampled at the request.
    logic [15:0] phase_s, count_s;
    logic recent_s;
    // Output position: entry index and a 24-bit fraction. offset keeps the
    // position continuous where a stream resumes; step is the advance per
    // request.
    logic [39:0] position;
    // The step averages the advance per request, over the first ones of a
    // stream and then over about 64.
    logic signed [39:0] offset;
    logic [23:0] step;
    logic [2:0] settle;
    logic was_locked;

    // The decision's arithmetic runs every clock in three pipeline stages.
    // DECIDE waits until no frame has changed their inputs for three clocks
    // and none arrives in its own clock.
    wire [15:0] frames_after = count - count_s;
    wire [15:0] latest_s = count_s - 1'b1;
    wire [15:0] frame_used = frames_after != 0 && !phase_s[15] ? latest_s + 1'b1 :
                             recent_s && phase_s[15] ? latest_s - 1'b1 : latest_s;
    wire [23:0] free_step = step < MIN_STEP ? MIN_STEP : step;
    wire signed [39:0] whole_offset = (offset + 40'sh800000) & ~40'shffffff;
    // Stage 1: the DSP's position, the free-running one, the slewed offset.
    logic [39:0] dsp_position, free_position;
    logic signed [39:0] slewed_offset;
    // Stage 2: positions for each case, the advance since the last request.
    logic [39:0] resume_position, slewed_position, advance;
    logic signed [39:0] new_offset;
    logic due_count;
    // Stage 3: the averaged step.
    logic [23:0] next_step;
    wire signed [39:0] gap = free_position - dsp_position;
    wire [23:0] measured = advance[39:24] != 0 ? 24'hffffff : advance[23:0];
    always_ff @(posedge clk) begin
        dsp_position <= {frame_used, phase_s, 8'd0};
        free_position <= position + {16'd0, free_step};
        slewed_offset <= offset < whole_offset - SLEW_STEP ? offset + SLEW_STEP :
                         offset > whole_offset + SLEW_STEP ? offset - SLEW_STEP : whole_offset;
        new_offset <= gap < -40'sh2000000 ? -40'sh2000000 : gap > 40'sh0ffffff ? 40'sh0ffffff : gap;
        resume_position <= gap < -40'sh2000000 ? dsp_position - 40'h2000000 :
                           gap > 40'sh0ffffff ? dsp_position + 40'h0ffffff : free_position;
        slewed_position <= dsp_position + slewed_offset;
        advance <= dsp_position + offset - position;
        due_count <= $signed(free_position[39:24] - count) >= 0;
        next_step <= step + 24'($signed({1'b0, measured} - {1'b0, step}) >>> settle);
    end
    wire resume = !was_locked || lock_broken;
    wire due = !locked && !hold && due_count;
    wire hold_next = !locked && (copies >= HOLD_COUNT || (due && copies == HOLD_COUNT - 1'b1));
    wire decide = state == DECIDE && !frame && since_frame >= 17'd3;
    wire append = decide && due;

    always_ff @(posedge clk) begin
        value_q <= value;
        phase_q <= dac_phase[15:14];
        wraps <= {wraps[GUARD-2:0], wrap};
        if (frame || append)
            history[count[7:0]] <= value;
        if (reset) begin
            count <= '0;
            fresh <= '0;
            copies <= HOLD_COUNT;
            held <= '0;
            locked <= 1'b0;
            lock_broken <= 1'b0;
            refill <= 1'b0;
            since_frame <= '1;
        end else begin
            since_frame <= frame ? '0 : since_frame + 17'(!(&since_frame));
            if (frame) begin
                count <= count + 1'b1;
                copies <= '0;
                locked <= 1'b1;
                if (hold) begin
                    // Start from a history of the value held until now.
                    held <= value_q;
                    fresh <= 8'd1;
                    refill <= 1'b1;
                end else if (fresh != '1)
                    fresh <= fresh + 1'b1;
            end else begin
                if (append) begin
                    count <= count + 1'b1;
                    if (copies != HOLD_COUNT) copies <= copies + 1'b1;
                    if (fresh != '1) fresh <= fresh + 1'b1;
                end
                if (unlock) locked <= 1'b0;
            end
            if (locked && !frame && unlock)
                lock_broken <= 1'b1;
            else if (decide)
                lock_broken <= 1'b0;
            if (decide)
                refill <= 1'b0;
        end
    end

    // Filter pipeline: read, weight difference, scaled difference,
    // interpolated weight, products, sums.
    logic [6:0] tap;
    logic [7:0] base;
    logic [15:0] age;
    logic [7:0] phase, fraction;
    logic [7:0] fresh_d;
    logic [31:0] held_d;
    logic [5:0] valid_pipe;
    logic [21:0] weight_a, weight_b;
    logic zero_a, zero_b;
    logic [31:0] sample, sample_d1;
    logic signed [15:0] left_d2, right_d2, left_d3, right_d3;
    logic signed [22:0] weight_delta, a_d1, a_d2;
    // A 23-bit by 9-bit product, which 31 bits hold.
    logic signed [30:0] delta_product;
    logic signed [22:0] weight;
    logic signed [38:0] product_left, product_right;
    logic signed [45:0] sum_left, sum_right;

    // Taps 0-63 lie at or before the output position, 64-127 after it.
    wire right_side = tap[6];
    wire [5:0] distance = right_side ? tap[5:0] : ~tap[5:0];
    wire [14:0] address_a = right_side ? {7'(distance) + 7'd1, 8'd0} - 15'(phase) : {1'b0, distance, phase};
    wire [14:0] address_b = right_side ? address_a - 1'b1 : address_a + 1'b1;
    wire stale = age >= 16'(fresh_d);

    function automatic logic signed [15:0] saturate(input logic signed [45:0] sum);
        logic signed [45:0] rounded = (sum + 46'sd1048576) >>> 21;
        if (rounded > 46'sd32767) return 16'sh7fff;
        if (rounded < -46'sd32768) return 16'sh8000;
        return 16'(rounded);
    endfunction

    always_ff @(posedge clk) begin
        out_valid <= 1'b0;
        // Stage 1: weights and sample.
        weight_a <= weights[address_a[13:0]];
        weight_b <= weights[address_b[13:0]];
        zero_a <= address_a[14];
        zero_b <= address_b[14];
        sample <= stale ? held_d : history[base + 8'(tap)];
        // Stage 2: difference toward the neighbouring table point.
        weight_delta <= (zero_b ? 23'sd0 : 23'(signed'(weight_b))) - (zero_a ? 23'sd0 : 23'(signed'(weight_a)));
        a_d1 <= zero_a ? 23'sd0 : 23'(signed'(weight_a));
        sample_d1 <= sample;
        // Stage 3: scaled difference.
        delta_product <= weight_delta * $signed({1'b0, fraction});
        a_d2 <= a_d1;
        {left_d2, right_d2} <= sample_d1;
        // Stage 4: interpolated weight.
        weight <= a_d2 + 23'(delta_product >>> 8);
        left_d3 <= left_d2;
        right_d3 <= right_d2;
        // Stage 5: products, then sums.
        product_left <= left_d3 * weight;
        product_right <= right_d3 * weight;
        if (valid_pipe[4]) begin
            sum_left <= sum_left + 46'(product_left);
            sum_right <= sum_right + 46'(product_right);
        end
        valid_pipe <= {valid_pipe[4:0], state == RUN};
        if (state == RUN)
            age <= age - 1'b1;

        if (reset) begin
            state <= IDLE;
            position <= '0;
            offset <= '0;
            step <= 24'h800000;
            settle <= '0;
            was_locked <= 1'b0;
            valid_pipe <= '0;
        end else begin
            case (state)
                IDLE: if (request) begin
                    phase_s <= dac_phase;
                    count_s <= count;
                    recent_s <= since_frame <= 17'(GUARD);
                    wait_count <= 3'(GUARD - 1);
                    state <= WAIT;
                end
                WAIT: begin
                    wait_count <= wait_count - 1'b1;
                    if (wait_count == 0) state <= DECIDE;
                end
                DECIDE: if (decide) begin
                    was_locked <= locked;
                    if (locked) begin
                        if (refill) begin
                            // Fresh from the hold: the history is the held value.
                            offset <= '0;
                            position <= dsp_position;
                            settle <= '0;
                        end else if (resume) begin
                            offset <= new_offset;
                            position <= resume_position;
                        end else begin
                            offset <= slewed_offset;
                            position <= slewed_position;
                            step <= next_step;
                            if (settle != 3'd6) settle <= settle + 1'b1;
                        end
                    end else
                        position <= free_position;
                    if (hold_next) begin
                        {out_left, out_right} <= value;
                        out_valid <= 1'b1;
                        state <= IDLE;
                    end else
                        state <= SETUP;
                end
                SETUP: begin
                    // Taps start TAPS / 2 - 1 entries before the output's integer position.
                    base <= 8'(position[39:24] - DELAY - 16'(TAPS / 2 - 1));
                    age <= count - 1'b1 - (position[39:24] - DELAY - 16'(TAPS / 2 - 1));
                    phase <= position[23:16];
                    fraction <= position[15:8];
                    fresh_d <= fresh;
                    held_d <= held;
                    tap <= '0;
                    sum_left <= '0;
                    sum_right <= '0;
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
                    state <= IDLE;
                end
                default: state <= IDLE;
            endcase
        end
    end
endmodule
