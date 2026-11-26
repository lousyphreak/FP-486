module led_pwm (
    input  wire       clk, reset, cyc, stb, we,
    input  wire [7:0] wdata,
    input  wire [11:0] phase,
    output wire [7:0] rdata,
    output logic      ack = 1'b0,
    output wire       pwm
);
    logic [7:0] brightness = '0;
    // The extra bit represents a full period (4096 ticks) at maximum brightness.
    logic [12:0] duty_by_brightness [0:255];
    initial $readmemh("led_gamma.mem", duty_by_brightness);
    wire access = cyc && stb && !reset;

    assign rdata = brightness;
    assign pwm = {1'b0, phase} < duty_by_brightness[brightness];

    always_ff @(posedge clk) begin
        ack <= access;
        if (reset)
            brightness <= '0;
        else if (access && we)
            brightness <= wdata;
    end
endmodule
