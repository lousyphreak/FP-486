// A deep first-word-fall-through FIFO: block RAM behind a short virge_fifo.
//
// Entries go straight to the short FIFO while it has room and nothing waits
// in the block RAM, so an almost empty queue is as quick as a virge_fifo.
// Later ones pass through the block RAM, which refills the short FIFO at one
// entry per clock. The reader only ever sees the short FIFO, so `empty` can be
// high for a few clocks while entries are on their way; `count` has them all.
//
// DEPTH is a power of two. With 16 or less there is no block RAM.
module virge_queue #(
    parameter int WIDTH = 32,
    parameter int DEPTH = 4096
) (
    input  wire              clk, reset,
    input  wire              push,
    input  wire [WIDTH-1:0]  push_data,
    output wire              full,
    input  wire              pop,
    output wire [WIDTH-1:0]  pop_data,
    output wire              empty,
    output wire [$clog2(DEPTH+1)-1:0] count
);
    generate
        if (DEPTH <= 16) begin : short_only
            virge_fifo #(.WIDTH(WIDTH), .DEPTH(DEPTH)) entries (
                .clk, .reset, .push, .push_data, .full, .pop, .pop_data, .empty, .count
            );
        end else begin : deep
            localparam int AW = $clog2(DEPTH);
            localparam int FRONT = 16;

            // Everything stored, wherever it is. The block RAM alone holds
            // DEPTH, so it never overflows.
            logic [AW:0] total;
            assign count = total;
            assign full = total[AW];
            wire do_push = push && !full;
            wire do_pop = pop && !empty;

            // Entries in the short FIFO or on their way to it.
            logic [$clog2(FRONT+1)-1:0] front_used;
            wire front_room = front_used != ($bits(front_used))'(FRONT);

            logic [AW:0] write_ptr, read_ptr;
            wire back_empty = write_ptr == read_ptr;
            wire fetch = !back_empty && front_room;
            // Two clocks from the fetch to the short FIFO.
            logic fetch_1, fetch_2;
            wire direct = do_push && back_empty && !fetch_1 && !fetch_2 && front_room;
            wire store = do_push && !direct;

            (* ram_style = "block" *) logic [WIDTH-1:0] memory [DEPTH];
            logic [WIDTH-1:0] read_data, read_data_q;
            always_ff @(posedge clk) begin
                if (store) memory[write_ptr[AW-1:0]] <= push_data;
                if (fetch) read_data <= memory[read_ptr[AW-1:0]];
                read_data_q <= read_data;
            end

            always_ff @(posedge clk) begin
                if (reset) begin
                    total <= '0;
                    front_used <= '0;
                    write_ptr <= '0;
                    read_ptr <= '0;
                    {fetch_1, fetch_2} <= '0;
                end else begin
                    total <= total + (AW+1)'(do_push) - (AW+1)'(do_pop);
                    front_used <= front_used + ($bits(front_used))'(direct || fetch) - ($bits(front_used))'(do_pop);
                    if (store) write_ptr <= write_ptr + 1'b1;
                    if (fetch) read_ptr <= read_ptr + 1'b1;
                    fetch_1 <= fetch;
                    fetch_2 <= fetch_1;
                end
            end

            virge_fifo #(.WIDTH(WIDTH), .DEPTH(FRONT)) front (
                .clk, .reset, .push(direct || fetch_2), .push_data(fetch_2 ? read_data_q : push_data), .full(),
                .pop, .pop_data, .empty, .count()
            );
        end
    endgenerate
endmodule
