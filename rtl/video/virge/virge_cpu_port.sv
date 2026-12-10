// The CPU's path to video memory. Posted line writes with byte enables
// from the graphics controller collect in a write-combining line. The
// line goes to memory when a write leaves it, when it is fully written, after
// IDLE_FLUSH clocks without a write, or before a read. Reads go through a
// one-line read buffer. The CPU's own writes update it; another client's
// write to the buffered line drops it.
module virge_cpu_port #(
    parameter int IDLE_FLUSH = 16
) (
    input  wire clk, reset,
    input  wire wr_valid,
    output wire wr_ready,
    input  virge_pkg::line_t wr_line,
    input  wire [15:0] wr_line_sel,
    input  wire [127:0] wr_line_data,
    // Reads arrive only when the command FIFO has drained.
    input  wire rd_valid,
    input  virge_pkg::line_t rd_line,
    output logic rd_done,
    output logic [127:0] rd_data,
    // No CPU write is buffered or in flight.
    output wire idle,
    output logic req_valid,
    input  wire req_ready,
    output virge_pkg::mem_request_t req,
    input  wire rsp_valid,
    input  wire [127:0] rsp_data,
    input  wire write_done,
    input  wire snoop_valid,
    input  virge_pkg::client_t snoop_client,
    input  virge_pkg::line_t snoop_line
);
    import virge_pkg::*;

    function automatic logic [127:0] merge_line(input logic [127:0] old, input logic [127:0] data,
                                                input logic [15:0] sel);
        logic [127:0] merged;
        merged = old;
        for (int lane = 0; lane < 16; lane++)
            if (sel[lane]) merged[lane*8 +: 8] = data[lane*8 +: 8];
        return merged;
    endfunction

    // Write-combining line and the flushed line waiting for the MIU.
    logic wc_valid, out_valid;
    line_t wc_line, out_line;
    logic [15:0] wc_sel, out_sel;
    logic [127:0] wc_data, out_data;
    logic [$clog2(IDLE_FLUSH+1)-1:0] wc_age;
    logic [5:0] writes_in_flight;

    typedef enum logic [1:0] {READ_IDLE, READ_FLUSH, READ_REQUEST, READ_WAIT} read_state_t;
    read_state_t read_state;
    logic rb_valid, read_snooped;
    line_t rb_line, read_line;
    logic [127:0] rb_data;

    wire wc_same_line = wc_valid && wc_line == wr_line;
    assign wr_ready = read_state == READ_IDLE && (!wc_valid || wc_same_line || !out_valid);
    wire write_accept = wr_valid && wr_ready;
    wire [15:0] merged_sel = wc_sel | wr_line_sel;
    wire wc_complete = wc_valid && &wc_sel;
    wire wc_flush = wc_valid && (wc_complete || wc_age == ($bits(wc_age))'(IDLE_FLUSH) ||
                                 read_state == READ_FLUSH);

    wire out_issue = out_valid && req_ready;
    wire read_issue = read_state == READ_REQUEST && !out_valid && req_ready;
    always_comb begin
        req_valid = out_valid || (read_state == READ_REQUEST);
        req = '{we: out_valid, line: out_valid ? out_line : read_line, count: 5'd1,
                sel: out_sel, data: out_data};
    end

    always_ff @(posedge clk) begin
        if (reset) begin
            wc_valid <= 1'b0;
            out_valid <= 1'b0;
            wc_age <= '0;
        end else begin
            if (out_issue)
                out_valid <= 1'b0;
            if (write_accept) begin
                wc_age <= '0;
                if (wc_same_line) begin
                    wc_sel <= merged_sel;
                    wc_data <= merge_line(wc_data, wr_line_data, wr_line_sel);
                end else begin
                    if (wc_valid) begin
                        out_valid <= 1'b1;
                        {out_line, out_sel, out_data} <= {wc_line, wc_sel, wc_data};
                    end
                    wc_valid <= 1'b1;
                    wc_line <= wr_line;
                    wc_sel <= wr_line_sel;
                    wc_data <= merge_line('0, wr_line_data, wr_line_sel);
                end
            end else if (wc_flush && (!out_valid || out_issue)) begin
                out_valid <= 1'b1;
                {out_line, out_sel, out_data} <= {wc_line, wc_sel, wc_data};
                wc_valid <= 1'b0;
            end else if (wc_valid && wc_age != ($bits(wc_age))'(IDLE_FLUSH))
                wc_age <= wc_age + 1'b1;
        end
    end

    always_ff @(posedge clk) begin
        if (reset)
            writes_in_flight <= '0;
        else
            writes_in_flight <= writes_in_flight + 6'(out_issue) - 6'(write_done);
    end
    assign idle = !wc_valid && !out_valid && writes_in_flight == 0;

    // Reads.
    always_ff @(posedge clk) begin
        rd_done <= 1'b0;
        if (reset) begin
            read_state <= READ_IDLE;
            rb_valid <= 1'b0;
        end else begin
            if (write_accept && rb_valid && rb_line == wr_line)
                rb_data <= merge_line(rb_data, wr_line_data, wr_line_sel);
            if (snoop_valid && snoop_client != CLIENT_CPU && snoop_line == rb_line)
                rb_valid <= 1'b0;
            // Another client wrote the line while this read was in flight:
            // return the data, but don't keep it.
            if (snoop_valid && snoop_client != CLIENT_CPU && snoop_line == read_line)
                read_snooped <= 1'b1;
            case (read_state)
                READ_IDLE: if (rd_valid) begin
                    read_line <= rd_line;
                    if (rb_valid && rb_line == rd_line && !(snoop_valid && snoop_client != CLIENT_CPU &&
                                                           snoop_line == rb_line)) begin
                        rd_data <= rb_data;
                        rd_done <= 1'b1;
                    end else
                        read_state <= READ_FLUSH;
                end
                READ_FLUSH: if (!wc_valid && !out_valid) begin
                    read_state <= READ_REQUEST;
                    read_snooped <= 1'b0;
                end
                READ_REQUEST: if (read_issue) read_state <= READ_WAIT;
                READ_WAIT: if (rsp_valid) begin
                    rb_valid <= !read_snooped && !(snoop_valid && snoop_client != CLIENT_CPU &&
                                                   snoop_line == read_line);
                    rb_line <= read_line;
                    rb_data <= rsp_data;
                    rd_data <= rsp_data;
                    rd_done <= 1'b1;
                    read_state <= READ_IDLE;
                end
                default: read_state <= READ_IDLE;
            endcase
        end
    end
endmodule
