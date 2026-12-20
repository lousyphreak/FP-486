// Passive tap on the same accepted VGA aperture writes as vga_pacer.
// Arm before launching the game, freeze during play. Read the last 512
// completed runs from (head - 1) backwards, modulo 512. Read head entries
// before wrap, 512 thereafter. Reads are synchronous.
module vga_capture (
    input  wire clk, reset, arm, freeze,
    input  wire accepted, origin_changed, hold,
    input  wire [3:0] sel,
    input  wire [8:0] index,
    output logic [31:0] data,
    output logic [8:0] head,
    output logic wrapped, running
);
    // Keep the entire measurement path downstream of registered taps.
    logic write_q, flip_q, hold_q;
    logic [3:0] lanes;
    always_ff @(posedge clk) begin
        {write_q, flip_q, hold_q, lanes} <= {accepted, origin_changed, hold, sel};
    end

    // A fixed 81.92 us tick at 100 MHz. Segment at four quiet ticks, well
    // below the usual rearm setting, so software can merge runs afterwards.
    logic [12:0] phase;
    logic [10:0] interval;
    logic [6:0] quiet;
    logic [18:0] size;
    logic flipped, waited;
    wire tick = &phase;
    wire [2:0] bytes = {2'b0, lanes[0]} + {2'b0, lanes[1]} +
                       {2'b0, lanes[2]} + {2'b0, lanes[3]};
    wire [19:0] total = {1'b0, size} + {17'b0, bytes};
    wire boundary = flipped || flip_q || quiet >= 4;
    wire record = running && write_q && boundary && size != 0;

    // Run size in 128-byte units, start-to-start interval and trailing
    // silence in ticks. All three saturate. Flags refer to the outgoing run.
    logic [31:0] history [0:511];
    always_ff @(posedge clk) begin
        if (record)
            history[head] <= {waited, flipped || flip_q, quiet, interval, size[18:7]};
        data <= history[index];
    end

    always_ff @(posedge clk) begin
        if (reset || arm) begin
            running <= arm && !reset;
            head <= 0;
            wrapped <= 0;
            phase <= 0;
            interval <= 0;
            quiet <= 0;
            size <= 0;
            flipped <= 0;
            waited <= 0;
        end else if (running) begin
            if (freeze)
                running <= 0;
            if (record) begin
                head <= head + 1'b1;
                if (&head) wrapped <= 1;
            end
            phase <= phase + 1'b1;
            if (tick && !(&interval))
                interval <= interval + 1'b1;
            if (flip_q)
                flipped <= 1;
            if (hold_q)
                waited <= 1;
            if (write_q) begin
                quiet <= 0;
                if (boundary || size == 0) begin
                    size <= {16'b0, bytes};
                    interval <= 0;
                    flipped <= 0;
                    waited <= 0;
                end else
                    size <= total[19] ? '1 : total[18:0];
            end else if (tick && !(&quiet))
                quiet <= quiet + 1'b1;
        end
    end
endmodule
