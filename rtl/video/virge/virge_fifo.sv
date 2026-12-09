// Synchronous first-word-fall-through FIFO with a fill count. The head is
// read asynchronously, so the storage maps to distributed RAM; keep it shallow.
module virge_fifo #(
    parameter int WIDTH = 32,
    parameter int DEPTH = 16
) (
    input  wire              clk, reset,
    input  wire              push,
    input  wire [WIDTH-1:0]  push_data,
    output wire              full,
    input  wire              pop,
    output wire [WIDTH-1:0]  pop_data,
    output wire              empty,
    output logic [$clog2(DEPTH+1)-1:0] count
);
    localparam int AW = $clog2(DEPTH);
    localparam int CW = $clog2(DEPTH+1);
    logic [WIDTH-1:0] storage [DEPTH];
    logic [AW-1:0] read_ptr, write_ptr;

    assign full = count == ($clog2(DEPTH+1))'(DEPTH);
    assign empty = count == 0;
    assign pop_data = storage[read_ptr];

    wire do_push = push && !full;
    wire do_pop = pop && !empty;
    always_ff @(posedge clk) begin
        if (do_push)
            storage[write_ptr] <= push_data;
        if (reset) begin
            read_ptr <= '0;
            write_ptr <= '0;
            count <= '0;
        end else begin
            if (do_push)
                write_ptr <= write_ptr == AW'(DEPTH - 1) ? '0 : write_ptr + 1'b1;
            if (do_pop)
                read_ptr <= read_ptr == AW'(DEPTH - 1) ? '0 : read_ptr + 1'b1;
            count <= count + CW'(do_push) - CW'(do_pop);
        end
    end
endmodule
