// Board MIDI output shared by the Sound Blaster DSP and the MPU-401. Both
// write into one FIFO, which drains as 8N1 at 31,250 baud like a MIDI cable.
// byte_valid marks each byte as its start bit begins, for an internal synth.
// The I/O bus serializes the two writers, so at most one byte arrives per
// access. The DSP sees ready while two entries are free. The MPU-401 drains
// its own buffer into the queue on its own, between host accesses, so it sees
// ready only while four are free: a DSP that found ready then still finds
// room for its write, which it would otherwise ignore as busy.
module midi_port #(
    parameter int WB_HZ = 100_000_000,
    parameter int DEPTH = 16
) (
    input  wire        clk, reset,
    input  wire        dsp_valid, mpu_valid,
    input  wire [7:0]  dsp_data, mpu_data,
    output wire        ready, mpu_ready,
    output wire        tx,
    output logic       byte_valid,
    output logic [7:0] byte_data
);
    localparam int BIT_CLOCKS = (WB_HZ + 15_625) / 31_250;
    localparam int ADDR_BITS = $clog2(DEPTH);
    if (DEPTH < 4 || DEPTH != 1 << ADDR_BITS) begin : depth_check
        $error("midi_port: DEPTH must be a power of two of at least 4");
    end

    // The FIFO in two banks by address parity: both writers can push in one
    // clock, to neighbouring entries, so each bank has one write port and
    // maps to distributed RAM.
    logic [7:0] queue_even [0:DEPTH/2-1], queue_odd [0:DEPTH/2-1];
    logic [ADDR_BITS-1:0] head, tail;
    logic [ADDR_BITS:0] count;
    assign ready = count <= (ADDR_BITS+1)'(DEPTH - 2);
    assign mpu_ready = count <= (ADDR_BITS+1)'(DEPTH - 4);

    logic [9:0] shifter;
    logic [3:0] bits_left;
    logic [$clog2(BIT_CLOCKS)-1:0] bit_timer;
    assign tx = shifter[0];
    wire start = bits_left == 0 && count != 0;
    wire [1:0] pushed = 2'(mpu_valid) + 2'(dsp_valid);
    // The MPU's byte goes to the tail, the DSP's after it.
    wire [ADDR_BITS-1:0] dsp_at = tail + ADDR_BITS'(mpu_valid);
    wire mpu_even = mpu_valid && !tail[0], mpu_odd = mpu_valid && tail[0];
    wire [ADDR_BITS-2:0] even_at = mpu_even ? tail[ADDR_BITS-1:1] : dsp_at[ADDR_BITS-1:1];
    wire [ADDR_BITS-2:0] odd_at = mpu_odd ? tail[ADDR_BITS-1:1] : dsp_at[ADDR_BITS-1:1];
    wire [7:0] head_byte = head[0] ? queue_odd[head[ADDR_BITS-1:1]] : queue_even[head[ADDR_BITS-1:1]];

    always_ff @(posedge clk)
        if (mpu_even || dsp_valid && !dsp_at[0]) queue_even[even_at] <= mpu_even ? mpu_data : dsp_data;
    always_ff @(posedge clk)
        if (mpu_odd || dsp_valid && dsp_at[0]) queue_odd[odd_at] <= mpu_odd ? mpu_data : dsp_data;

    always_ff @(posedge clk) begin
        byte_valid <= 1'b0;
        if (reset) begin
            {head, tail, count, bits_left, bit_timer} <= '0;
            shifter <= '1;
        end else begin
            tail <= tail + ADDR_BITS'(pushed);
            count <= count + (ADDR_BITS+1)'(pushed) - (ADDR_BITS+1)'(start);
            if (start) begin
                shifter <= {1'b1, head_byte, 1'b0};
                bits_left <= 4'd10;
                bit_timer <= '0;
                head <= head + 1'b1;
                byte_valid <= 1'b1;
                byte_data <= head_byte;
            end else if (bits_left != 0) begin
                if (bit_timer == $bits(bit_timer)'(BIT_CLOCKS - 1)) begin
                    bit_timer <= '0;
                    shifter <= {1'b1, shifter[9:1]};
                    bits_left <= bits_left - 1'b1;
                end else bit_timer <= bit_timer + 1'b1;
            end
        end
    end
endmodule
