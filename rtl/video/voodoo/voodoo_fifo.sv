// What the CPU has written and the Voodoo has not worked off: 65,536 entries,
// as many as the chip's memory FIFO has. The first 512 are in block RAM.
// While they are full, further ones go through a ring in DDR3, two in a line,
// so that the CPU can go on while the card waits for a retrace. Writes and
// reads of the ring come in runs of 8 lines.
module voodoo_fifo #(
    parameter int W = 58,
    parameter logic [27:4] RING = 24'hf40000
) (
    input  wire clk, reset,
    input  wire push,                      // only while `room`
    input  wire [W-1:0] din,
    output logic room,
    input  wire pop,
    output wire valid,
    output wire [W-1:0] dout,
    output logic [16:0] count,             // entries, wherever they are
    // Lines of the ring; replies and acknowledgements come in order
    output wire wr_valid,
    output wire [27:4] wr_line,
    output wire [127:0] wr_data,
    input  wire wr_ready, wr_ack,
    output wire rd_valid,
    output wire [27:4] rd_line,
    input  wire rd_ready, rd_reply,
    input  wire [127:0] rd_data
);
    localparam int L = 15;                 // lines of the ring, log2
    wire in_valid, in_pop, near_full;
    wire [W-1:0] in_head;
    wire [4:0] in_count;
    g3d_fifo #(.W(W), .DEPTH(16)) entry (
        .clk, .reset, .push, .din, .pop(in_pop), .dout(in_head), .valid(in_valid), .full(), .count(in_count)
    );
    wire [9:0] near_count;
    logic near_push;
    logic [W-1:0] near_din;
    g3d_bfifo #(.W(W), .DEPTH(512)) near (
        .clk, .reset, .push(near_push), .din(near_din), .pop, .dout, .valid, .count(near_count)
    );
    assign near_full = near_count >= 10'd500;

    // Packed lines on their way out, and those that came back
    logic half;                            // an entry waits for its partner
    logic [W-1:0] first;
    wire away_valid, away_pop, back_valid, back_pop;
    wire [4:0] away_count, back_count;
    wire [2*W-1:0] away_line, back_line;
    logic away_push;
    logic [2*W-1:0] away_din;
    g3d_fifo #(.W(2*W), .DEPTH(16)) away (
        .clk, .reset, .push(away_push), .din(away_din), .pop(away_pop), .dout(away_line), .valid(away_valid), .full(), .count(away_count)
    );
    g3d_fifo #(.W(2*W), .DEPTH(16)) back (
        .clk, .reset, .push(rd_reply), .din({rd_data[64 +: W], rd_data[0 +: W]}), .pop(back_pop), .dout(back_line), .valid(back_valid), .full(),
        .count(back_count)
    );
    logic [L-1:0] written, landed, asked;
    logic [4:0] coming;                    // lines asked for that are not in `back`
    logic second;                          // of the line at the head of `back`
    logic empty;                           // nothing between `entry` and `near`
    always_comb
        empty = !half && !away_push && !away_valid && written == asked && coming == 0 && !back_valid;
    logic far;                             // entries take the long way
    wire take = in_valid && (far ? away_count < 5'd13 : !near_full);
    assign in_pop = take;
    wire flush = half && !away_push && !away_valid && written == asked && coming == 0 && !back_valid && !near_full && !in_valid;
    assign back_pop = back_valid && second && !near_full;

    // Runs
    logic [3:0] wr_run, rd_run;
    assign wr_valid = wr_run != 0;
    assign wr_line = RING + 24'(written);
    assign wr_data = {{(64 - W){1'b0}}, away_line[W +: W], {(64 - W){1'b0}}, away_line[0 +: W]};
    assign away_pop = wr_valid && wr_ready;
    assign rd_valid = rd_run != 0;
    assign rd_line = RING + 24'(asked);
    wire [L-1:0] there = landed - asked;
    always_ff @(posedge clk) begin
        near_push <= 1'b0;
        away_push <= 1'b0;
        if (take && !far) begin
            near_push <= 1'b1;
            near_din <= in_head;
        end
        if (take && far) begin
            half <= !half;
            first <= in_head;
            away_push <= half;
            away_din <= {in_head, first};
        end
        if (flush) begin
            half <= 1'b0;
            near_push <= 1'b1;
            near_din <= first;
        end
        if (back_valid && !near_full) begin
            second <= !second;
            near_push <= 1'b1;
            near_din <= back_line[second ? W : 0 +: W];
        end
        if (!far) far <= in_valid && near_full;
        else if (empty && !(take)) far <= 1'b0;

        if (wr_valid) wr_run <= wr_run - 4'(wr_ready);
        else if (away_count >= 5'd8) wr_run <= 4'd8;
        else if (away_valid && near_count < 10'd256) wr_run <= 4'(away_count);
        written <= written + L'(away_pop);
        landed <= landed + L'(wr_ack);
        if (rd_valid) rd_run <= rd_run - 4'(rd_ready);
        else if (coming + back_count <= 5'd8 && there != 0 && near_count < 10'd400) rd_run <= there >= L'(8) ? 4'd8 : 4'(there);
        asked <= asked + L'(rd_valid && rd_ready);
        coming <= coming + 5'(rd_valid && rd_ready) - 5'(rd_reply);
        count <= count + 17'(push) - 17'(pop && valid);
        room <= in_count < 5'd12 && count < 17'd65500;
        if (reset) begin
            {near_push, away_push, half, second, far, wr_run, rd_run, written, landed, asked, coming, count, room} <= '0;
        end
    end
endmodule
