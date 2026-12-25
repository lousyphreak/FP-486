// The G3D core's counters (rtl/video/g3d/g3d_counters.sv) on JTAG, for
// tools/g3dstat.py on the PC: it works while a game runs, and the 486 has
// nothing to do with it.
//
// USER3, 64 bits, bit 0 first. In: 6-0 the counter that the next read gives,
// 7 take a snapshot. Out: 47-0 the counter, 54-48 which one, 55 a snapshot is
// being taken, 63-56 C3h.
module g3d_counters_jtag (
    input  wire clk,
    output logic ask,
    input  wire busy,
    output wire [6:0] index,
    input  wire [47:0] value
);
    wire drck, capture, shift, update, selected, tdi;
    logic [63:0] data;
    logic [6:0] wanted = '0;
    logic ask_toggle = 1'b0;
    BSCANE2 #(.JTAG_CHAIN(3)) jtag (
        .DRCK(drck), .CAPTURE(capture), .SHIFT(shift), .UPDATE(update), .SEL(selected), .TDI(tdi), .TDO(data[0]),
        .TCK(), .TMS(), .RUNTEST(), .RESET()
    );
    // The value has been there since the last update, thousands of clocks ago.
    always_ff @(posedge drck)
        if (capture) data <= {8'hc3, busy, wanted, value};
        else if (shift) data <= {tdi, data[63:1]};
    always_ff @(posedge update)
        if (selected) begin
            wanted <= data[6:0];
            ask_toggle <= ask_toggle ^ data[7];
        end
    (* ASYNC_REG = "TRUE" *) logic [6:0] index_sync [2];
    (* ASYNC_REG = "TRUE" *) logic [1:0] ask_sync = '0;
    logic ask_seen = 1'b0;
    always_ff @(posedge clk) begin
        index_sync <= '{wanted, index_sync[0]};
        ask_sync <= {ask_sync[0], ask_toggle};
        ask_seen <= ask_sync[1];
        ask <= ask_seen != ask_sync[1];
    end
    assign index = index_sync[1];
endmodule
