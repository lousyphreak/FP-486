// Board MIDI output shared by the Sound Blaster DSP and the MPU-401. Both
// write into one FIFO, which drains as 8N1 at 31,250 baud like a MIDI cable.
// byte_valid marks each byte as its start bit begins, for an internal synth.
// The I/O bus serializes the two writers, so at most one byte arrives per
// access. Each writer still sees ready only while two entries are free.
module midi_port #(
    parameter int WB_HZ = 100_000_000,
    parameter int DEPTH = 16
) (
    input  wire        clk, reset,
    input  wire        dsp_valid, mpu_valid,
    input  wire [7:0]  dsp_data, mpu_data,
    output wire        ready,
    output wire        tx,
    output logic       byte_valid,
    output logic [7:0] byte_data
);
    localparam int BIT_CLOCKS = (WB_HZ + 15_625) / 31_250;
    localparam int ADDR_BITS = $clog2(DEPTH);
    if (DEPTH < 2 || DEPTH != 1 << ADDR_BITS) begin : depth_check
        $error("midi_port: DEPTH must be a power of two of at least 2");
    end

    logic [7:0] queue [0:DEPTH-1];
    logic [ADDR_BITS-1:0] head, tail;
    logic [ADDR_BITS:0] count;
    assign ready = count <= (ADDR_BITS+1)'(DEPTH - 2);

    logic [9:0] shifter;
    logic [3:0] bits_left;
    logic [$clog2(BIT_CLOCKS)-1:0] bit_timer;
    assign tx = shifter[0];
    wire start = bits_left == 0 && count != 0;
    wire [1:0] pushed = 2'(mpu_valid) + 2'(dsp_valid);

    always_ff @(posedge clk) begin
        byte_valid <= 1'b0;
        if (mpu_valid) queue[tail] <= mpu_data;
        if (dsp_valid) queue[tail + ADDR_BITS'(mpu_valid)] <= dsp_data;
        if (reset) begin
            {head, tail, count, bits_left, bit_timer} <= '0;
            shifter <= '1;
        end else begin
            tail <= tail + ADDR_BITS'(pushed);
            count <= count + (ADDR_BITS+1)'(pushed) - (ADDR_BITS+1)'(start);
            if (start) begin
                shifter <= {1'b1, queue[head], 1'b0};
                bits_left <= 4'd10;
                bit_timer <= '0;
                head <= head + 1'b1;
                byte_valid <= 1'b1;
                byte_data <= queue[head];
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
