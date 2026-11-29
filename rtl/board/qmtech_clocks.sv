module qmtech_clocks #(
    parameter int WB_HZ = 100_000_000,
    parameter int CPU_DIV = 3,
    parameter int MMCM_INPUT_DIV = 1,
    parameter int MMCM_FEEDBACK_EIGHTHS = 32,
    parameter int MMCM_OUTPUT_DIV = 8,
    parameter bit DDR3_ENABLED = 1'b1,
    parameter bit REGISTER_CPU_INPUTS = 1'b0,
    parameter bit CPU_HALF_SHIFT = 1'b0,
    parameter int WRITE_PHASE = 0,
    parameter int REPLY_PHASE = 1
) (
    input  wire clk50, restart_cpu, hold_reset,
    output wire wb_clk, ddr_clk, ref_clk, clock_ready,
    output wire cpu_clk, cpu_reset,
    output wire latch_cpu_inputs, sample_address, sample_write, launch_reply, complete_reply
);
    wire wb_locked, ref_locked;
    if (WB_HZ != 50_000_000) begin : generate_wb_clock
        wire feedback, raw_clk, raw_ddr;
        MMCME2_BASE #(
            .CLKIN1_PERIOD(DDR3_ENABLED ? 5.0 : 20.0), .DIVCLK_DIVIDE(MMCM_INPUT_DIV),
            .CLKFBOUT_MULT_F(MMCM_FEEDBACK_EIGHTHS / 8.0),
            .CLKOUT0_DIVIDE_F(real'(MMCM_OUTPUT_DIV)),
            .CLKOUT1_DIVIDE(DDR3_ENABLED ? MMCM_OUTPUT_DIV / 4 : 1)
        ) wb_mmcm (
            .CLKIN1(DDR3_ENABLED ? ref_clk : clk50), .CLKFBIN(feedback), .CLKFBOUT(feedback),
            .CLKOUT0(raw_clk), .CLKOUT1(raw_ddr), .LOCKED(wb_locked), .PWRDWN(1'b0), .RST(!ref_locked)
        );
        BUFG wb_clock_buffer (.I(raw_clk), .O(wb_clk));
        BUFG ddr_clock_buffer (.I(raw_ddr), .O(ddr_clk));
    end else begin : use_board_clock
        assign wb_clk = clk50;
        assign wb_locked = 1'b1;
        assign ddr_clk = 1'b0;
    end

    if (DDR3_ENABLED) begin : generate_ref_clock
        wire feedback, raw_ref;
        // The 200 MHz clock is the IDELAYCTRL reference and the MMCM input.
        PLLE2_BASE #(.CLKIN1_PERIOD(20.0), .CLKFBOUT_MULT(20), .CLKOUT0_DIVIDE(5)) ref_pll (
            .CLKIN1(clk50), .CLKFBIN(feedback), .CLKFBOUT(feedback), .CLKOUT0(raw_ref),
            .LOCKED(ref_locked), .PWRDWN(1'b0), .RST(1'b0)
        );
        BUFG ref_clock_buffer (.I(raw_ref), .O(ref_clk));
    end else begin : no_ref_clock
        assign ref_clk = 1'b0;
        assign ref_locked = 1'b1;
    end

    wire clocks_locked = wb_locked && ref_locked;
    (* ASYNC_REG = "TRUE" *) logic [3:0] clock_start = '0;
    always_ff @(posedge wb_clk or negedge clocks_locked)
        if (!clocks_locked) clock_start <= '0;
        else clock_start <= {clock_start[2:0], 1'b1};
    assign clock_ready = clock_start[3];

    localparam int PHASE_BITS = $clog2(CPU_DIV);
    logic [PHASE_BITS-1:0] phase = '0;
    wire last_phase = phase == PHASE_BITS'(CPU_DIV - 1);
    localparam int CPU_SAMPLE_PHASE = REGISTER_CPU_INPUTS || CPU_HALF_SHIFT;
    assign latch_cpu_inputs = phase == 0;
    assign sample_address = phase == PHASE_BITS'(CPU_SAMPLE_PHASE);
    assign complete_reply = phase == PHASE_BITS'(1 + CPU_SAMPLE_PHASE);
    assign sample_write = phase == PHASE_BITS'(WRITE_PHASE);
    assign launch_reply = phase == PHASE_BITS'(REPLY_PHASE);
    always_ff @(posedge wb_clk)
        phase <= last_phase ? '0 : phase + 1'b1;

    // The CPU rises at phase 0, optionally on the falling fabric edge.
    wire [PHASE_BITS:0] first_half_tick = {phase, 1'b0};
    wire [PHASE_BITS:0] second_half_tick = {phase, 1'b1};
    localparam int CPU_FALL_HALF_TICK = CPU_DIV + CPU_HALF_SHIFT;
    ODDR #(.DDR_CLK_EDGE("SAME_EDGE")) cpu_clock_out (
        .C(wb_clk), .CE(1'b1),
        .D1((!CPU_HALF_SHIFT || phase != 0) && first_half_tick < CPU_FALL_HALF_TICK),
        .D2(second_half_tick < CPU_FALL_HALF_TICK),
        .R(1'b0), .S(1'b0), .Q(cpu_clk)
    );

    // Keep the CPU clock running for 10 ms before releasing reset, and longer
    // while hold_reset is high.
    localparam int RESET_TICKS = WB_HZ / 100;
    logic [$clog2(RESET_TICKS+1)-1:0] reset_ticks = RESET_TICKS;
    assign cpu_reset = !clock_ready || reset_ticks != 0;
    always_ff @(posedge wb_clk) begin
        if (!clock_ready || restart_cpu)
            reset_ticks <= RESET_TICKS;
        else if (reset_ticks > 1 || (reset_ticks == 1 && launch_reply && !hold_reset))
            reset_ticks <= reset_ticks - 1'b1;
    end
endmodule
