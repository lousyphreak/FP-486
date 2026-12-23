// SPDX-License-Identifier: GPL-2.0-or-later
// Derived from Nuked-MT32, Copyright (C) 2024-2026 nukeykt.
//
// MT-32 output mix: the dry LA32 channels plus 17/25 of the reverb output,
// scaled by the CPU's PWM volume and clamped, with the reference's integer
// truncation. Sequential: 121 clocks per sample.
//   left  = clamp((expand(ch2) + expand(ch3) + reverb1 * 17 / 25) * (255 - pwm) / 255)
//   right = clamp((expand(ch6) + expand(ch7) + reverb0 * 17 / 25) * (255 - pwm) / 255)
// On the first-generation board (gen1) every DAC input, the reverb output
// included, is shifted left by one bit without the wrap of bit 14 into
// bit 0, and the PWM drives no VCA (the firmware sets the master volume
// digitally), so the volume factor is 255/255. The dry and reverb inputs must
// hold until valid; pwm is sampled at start.
module mt32_mix (
    input  wire        clk, reset,
    input  wire        start,
    // LA32 channels 2, 3, 6, 7.
    input  wire signed [15:0] dry [4],
    input  wire signed [15:0] reverb0, reverb1,
    input  wire [7:0]  pwm,
    input  wire        gen1,
    output logic       valid,
    output logic signed [15:0] left, right
);
    typedef enum logic [3:0] {IDLE, PRODUCT, SCALE, DIV25, SUM, ABS, VOLUME, DIVIDE, DIV255, STORE} state_t;
    state_t state;

    logic [7:0] vol;
    logic channel;          // 0 left, 1 right
    logic negative;
    logic [25:0] num;       // dividend, then quotient
    logic [8:0] rem;
    logic [7:0] divisor;
    logic [4:0] count;
    logic [16:0] magnitude;
    logic signed [18:0] total;

    // output_expand in the reference; bit 0 is 0 on the first generation.
    function automatic logic signed [15:0] expand(input logic signed [15:0] s);
        return {s[15], s[13:0], s[14] && !gen1};
    endfunction

    wire signed [15:0] rv_in = channel ? reverb0 : reverb1;
    wire signed [15:0] rv = gen1 ? expand(rv_in) : rv_in;
    logic signed [20:0] rv17;
    wire signed [18:0] reverb_part = negative ? -19'(num[19:0]) : 19'(num[19:0]);
    wire signed [18:0] dry_sum = 19'(expand(channel ? dry[2] : dry[0])) +
                                  19'(expand(channel ? dry[3] : dry[1]));
    wire [9:0] rem_next = {rem, num[25]};
    wire fits = rem_next >= {2'b0, divisor};
    wire signed [26:0] scaled = negative ? -27'(num) : 27'(num);
    wire signed [15:0] clamped = scaled > 27'sd32767 ? 16'sd32767 :
                                 scaled < -27'sd32768 ? -16'sd32768 : scaled[15:0];

    always_ff @(posedge clk) begin
        valid <= 1'b0;
        if (reset) begin
            state <= IDLE;
            {left, right} <= '0;
        end else begin
            case (state)
                IDLE: if (start) begin
                    vol <= gen1 ? 8'd255 : 8'd255 - pwm;
                    channel <= 1'b0;
                    state <= PRODUCT;
                end
                PRODUCT: begin
                    rv17 <= 21'(rv) * 21'sd17;
                    state <= SCALE;
                end
                // |reverb * 17| / 25, 20 quotient bits aligned at the top.
                SCALE: begin
                    negative <= rv17 < 0;
                    num <= {(rv17 < 0 ? 20'(-rv17) : 20'(rv17)), 6'd0};
                    rem <= '0;
                    divisor <= 8'd25;
                    count <= 5'd19;
                    state <= DIV25;
                end
                DIV25, DIV255: begin
                    rem <= fits ? 9'(rem_next - {2'b0, divisor}) : rem_next[8:0];
                    num <= {num[24:0], fits};
                    count <= count - 1'b1;
                    if (count == 0) state <= state == DIV25 ? SUM : STORE;
                end
                SUM: begin
                    total <= dry_sum + reverb_part;
                    state <= ABS;
                end
                ABS: begin
                    negative <= total < 0;
                    magnitude <= total < 0 ? 17'(-total) : 17'(total);
                    num <= '0;
                    count <= 5'd7;
                    state <= VOLUME;
                end
                // |total| * vol by shift and add, msb of vol first.
                VOLUME: begin
                    num <= {num[24:0], 1'b0} + (vol[count[2:0]] ? 26'(magnitude) : 26'd0);
                    count <= count - 1'b1;
                    if (count == 0) state <= DIVIDE;
                end
                DIVIDE: begin
                    rem <= '0;
                    divisor <= 8'd255;
                    count <= 5'd25;
                    state <= DIV255;
                end
                STORE: begin
                    if (channel) right <= clamped;
                    else left <= clamped;
                    channel <= 1'b1;
                    if (channel) begin
                        valid <= 1'b1;
                        state <= IDLE;
                    end else state <= PRODUCT;
                end
                default: state <= IDLE;
            endcase
        end
    end
endmodule
