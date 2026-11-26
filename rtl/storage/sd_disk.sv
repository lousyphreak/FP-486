module sd_disk #(
    parameter int WB_HZ = 100_000_000
) (
    input  wire         clk, reset, cyc, stb, we,
    input  wire [4:2]   addr,
    input  wire [3:0]   sel,
    input  wire [31:0]  wdata,
    output logic        ack,
    output logic [31:0] rdata,
    output wire         sd_clk,
    inout  wire         sd_cmd, sd_dat0
);
    localparam logic [2:0] CONTROL = 0, LBA = 1, COUNT = 2, DATA = 3, LAST_LBA = 4, CLOCK_HZ = 5;
    localparam logic [2:0] READ_CARD = 1, READ_IMAGE = 2, MOUNT_IMAGE = 3, WRITE_IMAGE = 4;

    typedef enum logic [2:0] {IDLE, DISPATCH, LOOKUP, FETCH, LOAD_WRITE, PROGRAM} state_t;
    state_t state;
    logic [2:0] command;
    logic image_slot;
    logic [31:0] lba, count, physical_lba, cache_base;
    logic [31:0] image_base [0:1], image_count [0:1];
    logic [5:0] transfer_count, cache_count;
    logic [7:0] error;
    logic [11:0] cpu_ptr, card_ptr;
    logic [12:0] read_words;
    logic host_start;
    wire card_ready, host_done, card_buffer_we;
    wire [31:0] last_lba, sd_clock_hz, card_buffer_wdata;
    wire [7:0] host_error;
    wire access = cyc && stb && !reset && (&sel);
    wire busy = (!card_ready && host_error == 0) || (state != IDLE && state != LOAD_WRITE);
    wire mounted = image_count[image_slot] != 0;

    wire [32:0] request_end = {1'b0, lba} + {1'b0, count};
    wire card_range = request_end <= {1'b0, last_lba} + 33'd1;
    wire image_range = request_end <= {1'b0, image_count[image_slot]};
    wire [31:0] cache_offset = physical_lba - cache_base;
    wire [6:0] cache_end = {2'b0, cache_offset[4:0]} + {1'b0, transfer_count};
    wire cache_hit = cache_count != 0 && cache_offset[31:5] == 0 && cache_end <= {1'b0, cache_count};

    (* ram_style = "block" *) logic [31:0] buffer [0:4095];
    logic [31:0] cpu_buffer_rdata, card_buffer_rdata;
    wire cpu_read = access && addr == DATA && !we && read_words != 0;
    wire cpu_write = access && addr == DATA && we && state == LOAD_WRITE;
    always_ff @(posedge clk) begin
        if (card_buffer_we)
            buffer[card_ptr] <= card_buffer_wdata;
        card_buffer_rdata <= buffer[card_ptr];
    end
    always_ff @(posedge clk) begin
        if (cpu_write)
            buffer[cpu_ptr] <= wdata;
        if (cpu_read)
            cpu_buffer_rdata <= buffer[cpu_ptr];
    end

    sd_host #(.WB_HZ(WB_HZ)) host (
        .clk, .reset, .sd_clk, .sd_cmd, .sd_dat0, .ready(card_ready),
        .last_sector(last_lba), .clock_hz(sd_clock_hz),
        .start(host_start), .write(state == PROGRAM), .sector(physical_lba), .count(transfer_count),
        .done(host_done), .error(host_error), .buffer_addr(card_ptr), .buffer_we(card_buffer_we),
        .buffer_wdata(card_buffer_wdata), .buffer_rdata(card_buffer_rdata)
    );

    always_comb begin
        case (addr)
            CONTROL: rdata = {16'b0, card_ready ? error : host_error,
                              3'b0, mounted, state == LOAD_WRITE, read_words != 0, busy, card_ready};
            LBA: rdata = lba;
            COUNT: rdata = count;
            DATA: rdata = cpu_buffer_rdata;
            LAST_LBA: rdata = last_lba;
            CLOCK_HZ: rdata = sd_clock_hz;
            default: rdata = 32'hffff_ffff;
        endcase
    end

    always_ff @(posedge clk) begin
        ack <= cyc && stb && !reset;
        host_start <= 0;
        if (reset) begin
            state <= IDLE;
            lba <= 0;
            count <= 0;
            image_slot <= 0;
            image_count[0] <= 0;
            image_count[1] <= 0;
            cache_count <= 0;
            read_words <= 0;
            error <= 0;
        end else begin
            if (cpu_read) begin
                cpu_ptr <= cpu_ptr + 1'b1;
                read_words <= read_words - 1'b1;
            end
            if (cpu_write) begin
                cpu_ptr <= cpu_ptr + 1'b1;
                if (cpu_ptr == 127) begin
                    state <= PROGRAM;
                    host_start <= 1;
                end
            end
            if (host_done) begin
                state <= IDLE;
                error <= host_error;
                if (state == FETCH && host_error == 0) begin
                    cache_base <= physical_lba;
                    cache_count <= transfer_count;
                    cpu_ptr <= 0;
                    read_words <= {transfer_count, 7'b0};
                end
            end
            if (state == DISPATCH) begin
                state <= IDLE;
                case (command)
                    MOUNT_IMAGE: begin
                        if (count != 0 && card_range) begin
                            image_base[image_slot] <= lba;
                            image_count[image_slot] <= count;
                        end else begin
                            image_count[image_slot] <= 0;
                            error <= 8;
                        end
                    end
                    READ_CARD, READ_IMAGE: begin
                        if (count == 0 || count > 32 || !(command == READ_CARD ? card_range : image_range))
                            error <= 8;
                        else begin
                            physical_lba <= command == READ_CARD ? lba : image_base[image_slot] + lba;
                            transfer_count <= count[5:0];
                            state <= LOOKUP;
                        end
                    end
                    WRITE_IMAGE: begin
                        if (count != 1 || !image_range)
                            error <= 8;
                        else begin
                            cache_count <= 0;
                            physical_lba <= image_base[image_slot] + lba;
                            transfer_count <= 1;
                            cpu_ptr <= 0;
                            state <= LOAD_WRITE;
                        end
                    end
                    default: error <= 8;
                endcase
            end

            if (state == LOOKUP) begin
                if (cache_hit) begin
                    cpu_ptr <= {cache_offset[4:0], 7'b0};
                    read_words <= {transfer_count, 7'b0};
                    state <= IDLE;
                end else begin
                    cache_count <= 0;
                    state <= FETCH;
                    host_start <= 1;
                end
            end

            if (access && we && state == IDLE) begin
                case (addr)
                    LBA: lba <= wdata;
                    COUNT: count <= wdata;
                    CONTROL: if (card_ready) begin
                        command <= wdata[31:4] == 0 ? wdata[2:0] : 3'd0;
                        image_slot <= wdata[3];
                        state <= DISPATCH;
                        read_words <= 0;
                        error <= 0;
                    end
                    default: ;
                endcase
            end
        end
    end
endmodule
