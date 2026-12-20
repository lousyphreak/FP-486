// 100 MHz. One period or idle tick is 4096 clocks (40.96 us).
// Operate on accepted VGA aperture writes, before write combining.
module vga_pacer (
    input  wire clk, reset, io_we, capture_key,
    input  wire [1:0] addr,
    input  wire [28:0] wdata,
    output logic [31:0] rdata,
    input  wire accepted,
    input  wire [3:0] sel,
    input  wire [7:0] crtc_start_high,
    output wire hold
);
    logic [11:0] period;
    logic [7:0] seed, gap, last_start;
    logic flip_en;
    wire cfg_we = io_we && addr == 0;
    wire origin_changed = last_start != crtc_start_high;
    always_ff @(posedge clk) begin
        last_start <= crtc_start_high;
        if (reset) {flip_en, gap, seed, period} <= '0;
        else if (cfg_we) {flip_en, gap, seed, period} <= wdata;
    end

    wire [8:0] head;
    wire wrapped, running;
    wire [31:0] data;
    logic [8:0] index;
    wire control = io_we && addr == 1;
    vga_capture capture (
        .clk, .reset, .arm(control && wdata[0]), .freeze(capture_key || (control && !wdata[0])),
        .accepted, .origin_changed, .hold, .sel, .index, .data, .head, .wrapped, .running
    );

    always_ff @(posedge clk) begin
        if (io_we && addr == 2) index <= wdata[8:0];
        case (addr)
            0: rdata <= {3'b0, flip_en, gap, seed, period};
            1: rdata <= {16'h5043, 5'b0, running, wrapped, head};
            default: rdata <= data;
        endcase
    end

    // The DOS utility supplies -threshold in 256-byte units. The carry
    // into bit 16 marks the redraw, then bit 12 ends the 4 KiB wait window.
    logic [11:0] phase, remaining, slice;
    logic [7:0] idle;
    logic [16:0] volume;
    logic [13:0] delay;
    wire [2:0] bytes = {2'b0, sel[0]} + {2'b0, sel[1]} +
                       {2'b0, sel[2]} + {2'b0, sel[3]};
    wire [16:0] total = volume + {14'b0, bytes};
    wire tick = &phase;
    assign hold = delay != 0;

    always_ff @(posedge clk) begin
        if (reset || cfg_we || period == 0) begin
            phase <= 0;
            remaining <= 0;
            idle <= 0;
            delay <= 0;
            volume <= {1'b0, cfg_we ? wdata[19:12] : seed, 8'b0};
        end else if (hold) begin
            // Exclude the injected wait from the next render-time measurement.
            delay <= delay - 1'b1;
        end else begin
            phase <= phase + 1'b1;
            if (tick && remaining != 0)
                remaining <= remaining - 1'b1;
            if (accepted) begin
                idle <= gap;
                if (!volume[16] || !volume[12]) begin
                    volume <= total;
                    if (!volume[16] && total[16]) begin
                        slice <= remaining;
                        remaining <= period;
                    end
                    // One wait per four bytes. 1024 waits consume the shortfall.
                    if (volume[16] && volume[2] != total[2])
                        delay <= {slice, 2'b00};
                end
            end else if (tick && idle != 0) begin
                idle <= idle - 1'b1;
                if (idle == 1)
                    volume <= {1'b0, seed, 8'b0};
            end
        end
        if (origin_changed && flip_en && !cfg_we)
            volume <= {1'b0, seed, 8'b0};
    end
endmodule
