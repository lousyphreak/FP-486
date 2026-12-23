// Pixel and serial clocks for HDMI, and the sequence that changes them.
//
// A new mode is taken with a request pulse. The pixel clock domain is then held in
// reset while the MMCM is reconfigured. If the MMCM does not lock with the new
// settings, the last mode that worked comes back.
module video_clock
    import mmcm_settings_pkg::*;
#(
    parameter real REFERENCE_PERIOD = 16.666667,
    // Clocks for this mode are started after reset.
    parameter hdmi_pkg::video_mode_t DEFAULT_MODE = hdmi_pkg::cta_video_mode(1),
    parameter clock_settings_t DEFAULT_CLOCK = '{7'd1, 10'd84, 7'd5},
    // Fastest clocks that will be used. Vivado derives the timing constraints from these.
    parameter int MAX_REFERENCE_DIVIDE = 3,
    parameter real MAX_MULTIPLY = 38.5,
    parameter int MAX_SERIAL_DIVIDE = 1,
    // In clk cycles
    parameter int LOCK_TIMEOUT = 1_000_000,
    parameter int SETTLE_TIME = 2_000
) (
    input  wire clk, reset,         // Up to 200 MHz
    input  wire reference_clk,      // From a BUFG, stable when reset is released

    input  wire request,
    input  wire hdmi_pkg::video_mode_t request_mode,
    input  wire clock_settings_t request_clock,

    output hdmi_pkg::video_mode_t mode,    // Only changes while pixel_reset is high
    output clock_settings_t clock_settings,
    output wire running,                   // The picture is on, clk domain
    output logic [7:0] switches, fallbacks, lock_losses,

    output wire pixel_clk, serial_clk, pixel_reset
);
    typedef enum logic [2:0] {STOP, READ, READ_WAIT, WRITE_WAIT, LOCK, SETTLE, RUN} state_t;
    state_t state = STOP;
    localparam int TIMER_BITS = $clog2((LOCK_TIMEOUT > SETTLE_TIME ? LOCK_TIMEOUT : SETTLE_TIME) + 1);
    logic [TIMER_BITS-1:0] timer = '0;
    logic [3:0] index = '0;
    logic mmcm_reset = 1'b1, video_reset = 1'b1;
    logic pending = 1'b0;
    hdmi_pkg::video_mode_t pending_mode, good_mode;
    clock_settings_t pending_clock, good_clock;

    logic drp_enable = 1'b0, drp_write = 1'b0;
    logic [15:0] drp_in;
    wire [15:0] drp_out;
    wire drp_ready;
    register_write_t next_write;
    // The settings are stable for many cycles before the first use, the index for one.
    always_ff @(posedge clk) next_write <= register_write(clock_settings, index);

    wire locked_raw;
    (* ASYNC_REG = "TRUE" *) logic [1:0] locked_sync = '0;
    wire locked = locked_sync[1];
    always_ff @(posedge clk) locked_sync <= {locked_sync[0], locked_raw};

    assign running = state == RUN;
    always_ff @(posedge clk) begin
        drp_enable <= 1'b0;
        drp_write <= 1'b0;
        if (reset) begin
            state <= STOP;
            timer <= TIMER_BITS'(SETTLE_TIME);
            mmcm_reset <= 1'b1;
            video_reset <= 1'b1;
            pending <= 1'b0;
            mode <= DEFAULT_MODE;
            clock_settings <= DEFAULT_CLOCK;
            good_mode <= DEFAULT_MODE;
            good_clock <= DEFAULT_CLOCK;
            switches <= '0;
            fallbacks <= '0;
            lock_losses <= '0;
        end else begin
            if (timer != 0)
                timer <= timer - 1'b1;
            case (state)
                // Give users of the pixel clock time to finish what they are doing.
                STOP: if (timer == 0) begin
                    mmcm_reset <= 1'b1;
                    index <= '0;
                    timer <= TIMER_BITS'(2);
                    state <= READ;
                end
                READ: if (timer == 0) begin
                    drp_enable <= 1'b1;
                    state <= READ_WAIT;
                end
                READ_WAIT: if (drp_ready) begin
                    drp_in <= (drp_out & next_write.keep) | (next_write.value & ~next_write.keep);
                    drp_enable <= 1'b1;
                    drp_write <= 1'b1;
                    state <= WRITE_WAIT;
                end
                WRITE_WAIT: if (drp_ready) begin
                    if (index == 4'(REGISTER_WRITES - 1)) begin
                        mmcm_reset <= 1'b0;
                        timer <= TIMER_BITS'(LOCK_TIMEOUT);
                        state <= LOCK;
                    end else begin
                        index <= index + 1'b1;
                        timer <= TIMER_BITS'(2);
                        state <= READ;
                    end
                end
                LOCK: if (locked) begin
                    timer <= TIMER_BITS'(SETTLE_TIME);
                    state <= SETTLE;
                end else if (timer == 0) begin
                    fallbacks <= fallbacks + 1'b1;
                    mode <= good_mode;
                    clock_settings <= good_clock;
                    timer <= TIMER_BITS'(2);
                    state <= STOP;
                end
                SETTLE: if (!locked) begin
                    timer <= TIMER_BITS'(LOCK_TIMEOUT);
                    state <= LOCK;
                end else if (timer == 0) begin
                    video_reset <= 1'b0;
                    good_mode <= mode;
                    good_clock <= clock_settings;
                    state <= RUN;
                end
                default: if (pending || !locked) begin
                    video_reset <= 1'b1;
                    timer <= TIMER_BITS'(SETTLE_TIME);
                    state <= STOP;
                    if (!locked)
                        lock_losses <= lock_losses + 1'b1;
                end
            endcase
            // The mode must not change before the pixel domain is in reset.
            if (state == STOP && pending && timer == TIMER_BITS'(SETTLE_TIME / 2)) begin
                pending <= 1'b0;
                mode <= pending_mode;
                clock_settings <= pending_clock;
                switches <= switches + 1'b1;
            end
            if (request && settings_valid(request_clock)) begin
                pending <= 1'b1;
                pending_mode <= request_mode;
                pending_clock <= request_clock;
            end
        end
    end

    wire feedback, serial_raw, pixel_raw;
    MMCME2_ADV #(
        .CLKIN1_PERIOD(REFERENCE_PERIOD), .DIVCLK_DIVIDE(MAX_REFERENCE_DIVIDE),
        .CLKFBOUT_MULT_F(MAX_MULTIPLY),
        .CLKOUT0_DIVIDE_F(real'(MAX_SERIAL_DIVIDE)), .CLKOUT1_DIVIDE(5 * MAX_SERIAL_DIVIDE)
    ) mmcm (
        .CLKIN1(reference_clk), .CLKIN2(1'b0), .CLKINSEL(1'b1),
        .CLKFBIN(feedback), .CLKFBOUT(feedback), .CLKFBOUTB(),
        .CLKOUT0(serial_raw), .CLKOUT0B(), .CLKOUT1(pixel_raw), .CLKOUT1B(),
        .CLKOUT2(), .CLKOUT2B(), .CLKOUT3(), .CLKOUT3B(), .CLKOUT4(), .CLKOUT5(), .CLKOUT6(),
        .LOCKED(locked_raw), .CLKINSTOPPED(), .CLKFBSTOPPED(), .PWRDWN(1'b0), .RST(mmcm_reset),
        .DCLK(clk), .DADDR(next_write.address), .DEN(drp_enable), .DWE(drp_write),
        .DI(drp_in), .DO(drp_out), .DRDY(drp_ready),
        .PSCLK(1'b0), .PSEN(1'b0), .PSINCDEC(1'b0), .PSDONE()
    );
    // BUFIO is the only buffer rated for more than 625 MHz. All of its loads are in one bank.
    BUFR #(.BUFR_DIVIDE("BYPASS"), .SIM_DEVICE("7SERIES")) pixel_buffer (
        .I(pixel_raw), .O(pixel_clk), .CE(1'b1), .CLR(1'b0)
    );
    BUFIO serial_buffer (.I(serial_raw), .O(serial_clk));

    // Asserts without a clock, releases on the pixel clock.
    (* ASYNC_REG = "TRUE" *) logic [1:0] pixel_reset_sync = '1;
    always_ff @(posedge pixel_clk or posedge video_reset)
        if (video_reset) pixel_reset_sync <= '1;
        else pixel_reset_sync <= {pixel_reset_sync[0], 1'b0};
    assign pixel_reset = pixel_reset_sync[1];
endmodule
