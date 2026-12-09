// Clock-domain crossings for the display path, written out instead of the
// Xilinx XPM macros so the core simulates in Verilator and needs no vendor
// library. Both follow the XPM structure: two-flop synchronisers with
// ASYNC_REG, and a four-phase handshake for multi-bit values. The
// synchroniser flops start from their FPGA power-on values, as the XPMs do.
/* verilator lint_off DECLFILENAME */
/* verilator lint_off PROCASSINIT */

// A level, synchronised into dest_clk.
module virge_cdc_single (
    input  wire src_in,
    input  wire dest_clk,
    output wire dest_out
);
    (* ASYNC_REG = "TRUE" *) logic [1:0] sync = '0;
    always_ff @(posedge dest_clk)
        sync <= {sync[0], src_in};
    assign dest_out = sync[1];
endmodule

// A multi-bit value sent from src_clk to dest_clk. src_send rises with
// src_in stable and stays up until src_rcv; src_in must not change until
// then. Without EXT_ACK, dest_req pulses for one dest_clk cycle when dest_out
// is new and the handshake completes by itself. With EXT_ACK, dest_req stays
// up until dest_ack, and src_rcv waits for it (XPM DEST_EXT_HSK).
module virge_cdc_handshake #(
    parameter int WIDTH = 1,
    parameter bit EXT_ACK = 1'b0
) (
    input  wire src_clk,
    input  wire [WIDTH-1:0] src_in,
    input  wire src_send,
    output wire src_rcv,
    input  wire dest_clk,
    output logic [WIDTH-1:0] dest_out,
    output logic dest_req,
    input  wire dest_ack
);
    logic [WIDTH-1:0] hold;
    logic req = 1'b0;
    always_ff @(posedge src_clk) begin
        if (src_send && !req && !src_rcv) begin
            hold <= src_in;
            req <= 1'b1;
        end else if (src_rcv)
            req <= 1'b0;
    end

    // ack rises once the value is taken (and, with EXT_ACK, acknowledged)
    // and falls after req does.
    (* ASYNC_REG = "TRUE" *) logic [1:0] req_sync = '0;
    logic ack = 1'b0, active = 1'b0;
    always_ff @(posedge dest_clk) begin
        req_sync <= {req_sync[0], req};
        if (!req_sync[1]) ack <= 1'b0;
        if (EXT_ACK) begin
            if (req_sync[1] && !ack && !active) begin
                dest_out <= hold;
                active <= 1'b1;
            end else if (active && dest_ack) begin
                active <= 1'b0;
                ack <= 1'b1;
            end
        end else if (req_sync[1] && !ack) begin
            dest_out <= hold;
            ack <= 1'b1;
        end
    end
    if (EXT_ACK) begin : level
        assign dest_req = active;
    end else begin : pulse
        logic new_value = 1'b0;
        always_ff @(posedge dest_clk) new_value <= req_sync[1] && !ack;
        assign dest_req = new_value;
    end

    (* ASYNC_REG = "TRUE" *) logic [1:0] ack_sync = '0;
    always_ff @(posedge src_clk)
        ack_sync <= {ack_sync[0], ack};
    assign src_rcv = ack_sync[1];
endmodule
/* verilator lint_on PROCASSINIT */
/* verilator lint_on DECLFILENAME */
