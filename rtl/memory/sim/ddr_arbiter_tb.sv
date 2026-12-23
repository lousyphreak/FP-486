// The DDR3 port arbiter beside a copy of the previous two-master owner logic,
// which must match while the SC-55 and the display are idle.
module ddr_arbiter_tb (
    input  wire         clk, reset,
    input  wire         ram_cyc, ram_stb, ram_offer, ram_lock, ram_we,
    input  wire [1:0]   ram_id,
    input  wire [27:4]  ram_addr,
    input  wire [15:0]  ram_sel,
    input  wire [127:0] ram_wdata,
    output wire         ram_stall, ram_ack,
    output wire [1:0]   ram_ack_id,
    input  wire         video_cyc, video_stb, video_we,
    input  wire [27:4]  video_addr,
    input  wire [15:0]  video_sel,
    input  wire [127:0] video_wdata,
    output wire         video_stall, video_ack,
    input  wire         sc55_cyc, sc55_stb, sc55_we,
    input  wire [27:4]  sc55_addr,
    input  wire [15:0]  sc55_sel,
    input  wire [127:0] sc55_wdata,
    output wire         sc55_stall, sc55_ack,
    input  wire         display_cyc, display_stb, display_urgent,
    input  wire [27:4]  display_addr,
    output wire         display_stall, display_ack,
    output wire         ctl_cyc, ctl_stb, ctl_we,
    output wire [27:4]  ctl_addr,
    output wire [15:0]  ctl_sel,
    output wire [127:0] ctl_wdata,
    output wire [3:0]   ctl_aux,
    input  wire         ctl_stall, ctl_ack,
    input  wire [3:0]   ctl_ack_aux,
    output logic        reference_video_owner
);
    ddr_arbiter dut (.*);

    // The owner logic that ddr3_ram used before the SC-55 port.
    logic [3:0] turn_beats;
    wire ram_locked = ram_cyc && ram_lock;
    always_ff @(posedge clk) begin
        if (reset) begin
            reference_video_owner <= 1'b0;
            turn_beats <= '0;
        end else if (reference_video_owner) begin
            if (!video_stb) begin
                reference_video_owner <= 1'b0;
                turn_beats <= '0;
            end else if (!ctl_stall) begin
                turn_beats <= turn_beats + 1'b1;
                if (ram_locked || (&turn_beats && ram_offer)) begin
                    reference_video_owner <= 1'b0;
                    turn_beats <= '0;
                end
            end
        end else if (!video_stb || ram_locked) begin
            turn_beats <= '0;
        end else if (!ram_offer || (ram_stb && !ctl_stall && &turn_beats)) begin
            reference_video_owner <= 1'b1;
            turn_beats <= '0;
        end else if (ram_stb && !ctl_stall) begin
            turn_beats <= turn_beats + 1'b1;
        end
    end
endmodule
