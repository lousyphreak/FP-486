// SPDX-License-Identifier: GPL-2.0-or-later
//
// Host queue followed by a 31,250-baud, 8N1 MIDI sender.
// phi is a TICK_HZ clock enable.
module sc55_midi_wire #(
    parameter int TICK_HZ = 10_000_000,
    parameter int FIFO_DEPTH = 16
) (
    input  wire       clk, reset, phi,
    input  wire       midi_valid,
    input  wire [7:0] midi_data,
    output wire       midi_ready,
    output wire       frame_valid,
    output wire [7:0] frame_data
);
    localparam int PTR_BITS = FIFO_DEPTH > 1 ? $clog2(FIFO_DEPTH) : 1;
    localparam int COUNT_BITS = $clog2(FIFO_DEPTH + 1);
    localparam int FRAME_RATE = 31_250 / 10;

    logic [7:0] fifo [0:FIFO_DEPTH-1];
    logic [PTR_BITS-1:0] head, tail;
    logic [COUNT_BITS-1:0] count;
    wire frame_end;
    assign midi_ready = !reset && count != COUNT_BITS'(FIFO_DEPTH);
    assign frame_valid = !reset && phi && count != 0 && frame_end;
    assign frame_data = fifo[head];
    wire enqueue = midi_valid && midi_ready;
    wire dequeue = frame_valid;
    // A byte that finds the wire idle takes a whole frame time.
    synth_rate #(.CLOCK_HZ(TICK_HZ), .RATE_0(FRAME_RATE)) frame_rate (
        .clk, .reset(reset || (dequeue && count == 1 && !enqueue)), .enable(phi && count != 0), .select(1'b0),
        .tick(frame_end)
    );

    always_ff @(posedge clk) begin
        if (enqueue)
            fifo[tail] <= midi_data;
        if (reset) begin
            {head, tail, count} <= '0;
        end else begin
            if (enqueue)
                tail <= tail == PTR_BITS'(FIFO_DEPTH - 1) ? '0 : tail + 1'b1;
            if (dequeue)
                head <= head == PTR_BITS'(FIFO_DEPTH - 1) ? '0 : head + 1'b1;
            case ({enqueue, dequeue})
                2'b10: count <= count + 1'b1;
                2'b01: count <= count - 1'b1;
                default: begin end
            endcase
        end
    end
endmodule
