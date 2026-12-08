// A stand-in for sd_host in sd_ide_tb: the card is the C++ bench's image,
// reached through DPI. Transfers start after a random delay, stream with
// random gaps, and may fail when the bench asks for it. Like sd_link, the
// buffer address is registered and a write samples buffer_rdata one cycle
// after the buffer saw the address.
module sd_host #(
    parameter int WB_HZ = 100_000_000
) (
    input  wire         clk, reset,
    output wire         sd_clk,
    inout  wire         sd_cmd, sd_dat0,
    output logic        ready,
    output logic [31:0] last_sector,
    output wire [31:0]  clock_hz,
    input  wire         start, write,
    input  wire [31:0]  sector,
    input  wire [5:0]   count,
    output logic        done,
    output logic [7:0]  error,
    output logic [11:0] buffer_addr,
    output logic        buffer_we,
    output logic [31:0] buffer_wdata,
    input  wire [31:0]  buffer_rdata
);
    import "DPI-C" function int unsigned card_sectors();
    import "DPI-C" function int unsigned card_read(input int unsigned sector, input int unsigned word);
    import "DPI-C" function void card_write(input int unsigned sector, input int unsigned word,
                                            input int unsigned value);
    import "DPI-C" function int unsigned card_start(input int unsigned sector, input int unsigned count,
                                                    input bit write);
    import "DPI-C" function bit card_gap();
    import "DPI-C" function int unsigned card_finish(input bit write);

    assign sd_clk = 0;
    assign clock_hz = 32'(WB_HZ / 4);

    typedef enum logic [1:0] {IDLE, WAIT, STREAM, DRAIN} state_t;
    state_t state;
    logic write_r;
    logic [31:0] base;
    logic [12:0] index, words;
    logic [15:0] delay;
    logic [2:0] sample_valid;
    logic [12:0] sample_index [0:1];

    always_ff @(posedge clk) begin
        done <= 0;
        buffer_we <= 0;
        if (reset) begin
            state <= IDLE;
            ready <= 0;
            error <= 0;
            sample_valid <= 0;
        end else begin
            ready <= 1;
            last_sector <= card_sectors() - 1;
            // Address at edge n, buffer output at n+1, sampled at n+2.
            sample_valid <= {sample_valid[1:0], 1'b0};
            sample_index[1] <= sample_index[0];
            if (sample_valid[1] && write_r)
                card_write(base + 32'(sample_index[1][12:7]), 32'(sample_index[1][6:0]), buffer_rdata);
            case (state)
                IDLE: if (start) begin
                    base <= sector;
                    write_r <= write;
                    words <= {count, 7'b0};
                    index <= 0;
                    delay <= 16'(card_start(sector, 32'(count), write));
                    error <= 0;
                    state <= WAIT;
                end
                WAIT: begin
                    if (delay == 0)
                        state <= STREAM;
                    else
                        delay <= delay - 1'b1;
                end
                STREAM: if (!card_gap()) begin
                    buffer_addr <= index[11:0];
                    if (write_r) begin
                        sample_valid[0] <= 1;
                        sample_index[0] <= index;
                    end else begin
                        buffer_we <= 1;
                        buffer_wdata <= card_read(base + 32'(index[12:7]), 32'(index[6:0]));
                    end
                    index <= index + 1'b1;
                    if (index + 1'b1 == words)
                        state <= DRAIN;
                end
                DRAIN: if (sample_valid == 0) begin
                    error <= 8'(card_finish(write_r));
                    done <= 1;
                    state <= IDLE;
                end
                default: ;
            endcase
        end
    end
endmodule
