module qmtech_clocks (
    input  wire clk50, restart_cpu, hold_reset,
    output wire wb_clk, cmd_clk, ddr_clk, ref_clk, opl_clk, clock_ready,
    output wire cpu_clk, cpu_reset,
    output wire sample_bus, launch_reply, complete_reply
);
    wire wb_locked, ref_locked, forward_clk;
    wire feedback, raw_clk, raw_cmd, raw_ddr, raw_forward, raw_opl;
    // 800 MHz VCO. Forward the CPU clock 1.875 ns ahead of the fabric.
    MMCME2_BASE #(
        .CLKIN1_PERIOD(5.0), .DIVCLK_DIVIDE(1), .CLKFBOUT_MULT_F(4.0),
        .CLKOUT0_DIVIDE_F(8.0), .CLKOUT1_DIVIDE(2),
        .CLKOUT2_DIVIDE(8), .CLKOUT2_PHASE(292.5), .CLKOUT3_DIVIDE(4),
        .CLKOUT4_DIVIDE(32)
    ) wb_mmcm (
        .CLKIN1(ref_clk), .CLKFBIN(feedback), .CLKFBOUT(feedback),
        .CLKOUT0(raw_clk), .CLKOUT1(raw_ddr), .LOCKED(wb_locked), .PWRDWN(1'b0), .RST(!ref_locked),
        .CLKFBOUTB(), .CLKOUT0B(), .CLKOUT1B(), .CLKOUT2(raw_forward), .CLKOUT2B(), .CLKOUT3(raw_cmd), .CLKOUT3B(),
        .CLKOUT4(raw_opl), .CLKOUT5(), .CLKOUT6()
    );
    BUFG opl_buffer (.I(raw_opl), .O(opl_clk));
    BUFG cmd_buffer (.I(raw_cmd), .O(cmd_clk));
    BUFG forward_buffer (.I(raw_forward), .O(forward_clk));
    BUFG wb_clock_buffer (.I(raw_clk), .O(wb_clk));
    BUFG ddr_clock_buffer (.I(raw_ddr), .O(ddr_clk));

    wire ref_feedback, raw_ref;
    // The 200 MHz clock is the IDELAYCTRL reference and the MMCM input.
    PLLE2_BASE #(.CLKIN1_PERIOD(20.0), .CLKFBOUT_MULT(20), .CLKOUT0_DIVIDE(5)) ref_pll (
        .CLKIN1(clk50), .CLKFBIN(ref_feedback), .CLKFBOUT(ref_feedback), .CLKOUT0(raw_ref),
        .LOCKED(ref_locked), .PWRDWN(1'b0), .RST(1'b0),
        .CLKOUT1(), .CLKOUT2(), .CLKOUT3(), .CLKOUT4(), .CLKOUT5()
    );
    BUFG ref_clock_buffer (.I(raw_ref), .O(ref_clk));

    wire clocks_locked = wb_locked && ref_locked;
    (* ASYNC_REG = "TRUE" *) logic [3:0] clock_start = '0;
    always_ff @(posedge wb_clk or negedge clocks_locked)
        if (!clocks_locked) clock_start <= '0;
        else clock_start <= {clock_start[2:0], 1'b1};
    // clock_ready and cpu_reset reach most of the design. Both come straight
    // from registers that synthesis may replicate, a clock after the
    // synchronizer for clock_ready.
    (* max_fanout = 64 *) logic ready_q = 1'b0;
    always_ff @(posedge wb_clk)
        ready_q <= clock_start[3];
    assign clock_ready = ready_q;

    logic [1:0] phase = 0;
    assign sample_bus = phase == 0;
    assign complete_reply = phase == 1;
    assign launch_reply = phase == 2;
    always_ff @(posedge wb_clk)
        phase <= launch_reply ? 0 : phase + 1'b1;

    // Six half-ticks per CPU cycle. Drive high for both halves of
    // phase 0 and the first half of phase 1.
    ODDR #(.DDR_CLK_EDGE("SAME_EDGE")) cpu_clock_out (
        .C(forward_clk), .CE(1'b1), .D1(phase < 2), .D2(sample_bus),
        .R(1'b0), .S(1'b0), .Q(cpu_clk)
    );

    // Keep the CPU clock running for 10 ms before releasing reset, and longer
    // while hold_reset is high.
    localparam int RESET_TICKS = 1_000_000;
    // cpu_reset is registered from the next count, so it changes on the same
    // edge as the count it reflects.
    logic [$clog2(RESET_TICKS+1)-1:0] reset_ticks = RESET_TICKS, next_ticks;
    (* max_fanout = 64 *) logic reset_q = 1'b1;
    assign cpu_reset = reset_q;
    always_comb begin
        next_ticks = reset_ticks;
        if (!clock_start[3] || restart_cpu)
            next_ticks = RESET_TICKS;
        else if (reset_ticks > 1 || (reset_ticks == 1 && complete_reply && !hold_reset))
            next_ticks = reset_ticks - 1'b1;
    end
    always_ff @(posedge wb_clk) begin
        reset_ticks <= next_ticks;
        reset_q <= !clock_start[2] || next_ticks != 0;
    end
endmodule
