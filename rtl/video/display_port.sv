// Turns the runs of blocks that the display asks for into single reads on its port of
// ddr_arbiter.sv. All are answered in order.
module display_port (
    input  wire clk, reset,
    input  wire request,
    output wire request_ready,
    input  wire [27:4] request_address,
    input  wire [4:0] request_count,        // 1 to 16

    output wire cyc,                        // Until the last reply
    output logic stb = 1'b0,
    output logic [27:4] addr,
    input  wire stall, ack
);
    logic [3:0] blocks_left;                // After this one
    logic [8:0] waiting = '0;               // For a row at most
    wire accepted = stb && !stall;
    assign cyc = stb || waiting != 0;
    assign request_ready = !stb || (!stall && blocks_left == 0);

    always_ff @(posedge clk) begin
        waiting <= waiting + 9'(accepted) - 9'(ack);
        if (request_ready) begin
            stb <= request;
            addr <= request_address;
            blocks_left <= 4'(request_count - 1'b1);
        end else if (accepted) begin
            addr[10:4] <= addr[10:4] + 1'b1;    // A run never crosses a 2 KiB border
            blocks_left <= blocks_left - 1'b1;
        end
        if (reset) begin
            stb <= 1'b0;
            waiting <= '0;
        end
    end
endmodule
