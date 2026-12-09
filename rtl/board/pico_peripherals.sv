module pico_peripherals #(
    parameter int WB_HZ = 100_000_000
) (
    input  wire        clk, reset, ref_clk,
    output wire        pico_sck, pico_cs_n,
    inout  wire [3:0]  pico_data,
    output wire        boot_wait,
    input  wire        uart_tx_valid, uart_rx_ready,
    input  wire [7:0]  uart_tx_data,
    output wire        uart_tx_ready, uart_rx_valid,
    output wire [7:0]  uart_rx_data,
    // The BIOS console stream. It is not a UART, the guest reads and writes it
    // directly: 55Ah is the data byte, 55Bh the status (bit 0 a received byte
    // waits, bit 1 the transmit queue has room, bit 7 the link is up).
    input  wire [1:0]  ps2_enabled, ps2_tx_valid, ps2_rx_ready,
    input  wire [7:0]  ps2_tx_data,
    output logic [1:0] ps2_tx_done, ps2_tx_failed, ps2_rx_valid,
    output logic [7:0] ps2_rx_data [0:1],
    input  wire        rtc_write, rtc_set,
    input  wire [63:0] rtc_current,
    output logic       rtc_seed,
    output logic [63:0] rtc_calendar,
    input  wire        io_cyc, io_stb, io_we, io_data_port,
    input  wire [3:0]  io_sel,
    input  wire [31:0] io_wdata,
    output logic       io_ack,
    output logic [31:0] io_rdata
);
    // Byte offsets in the FPGA/Pico mailbox. A word of ones marks turnaround.
    localparam int FRAME_BYTES = 256, UART_BYTES = 64, CONSOLE_BYTES = 32;
    localparam logic [7:0] FLAGS = 4, UART_COUNT = 5, UART_CREDIT = 6,
        KBD_TOKEN = 7, KBD_BYTE = 8, AUX_TOKEN = 9, AUX_BYTE = 10,
        RTC_TOKEN = 11, RTC = 12, EDID_TOKEN = 20, EDID_BLOCK = 21,
        RESET_TOKEN = 22, UART = 24, EDID = 88, CONSOLE_COUNT = 216,
        CONSOLE_CREDIT = 217, CONSOLE = 220;
    localparam logic [31:0] REQUEST_MAGIC = 32'h31515046, REPLY_MAGIC = 32'h31525046;
    typedef enum logic [2:0] {PREPARE, PACK, SEND, WAIT_REPLY, UNPACK, APPLY} state_t;
    state_t state = PREPARE;
    logic [7:0] frame_offset = 0, send_byte;
    wire [7:0] reply_byte;
    wire frame_busy, frame_done, frame_received;

    pico_frame_io #(.BYTES(FRAME_BYTES)) transport (
        .clk, .reset, .ref_clk, .write_byte(state == PACK), .start(state == SEND),
        .offset(frame_offset), .write_data(send_byte), .read_data(reply_byte),
        .busy(frame_busy), .done(frame_done), .received(frame_received),
        .pico_sck, .pico_cs_n, .pico_data
    );

    logic online = 0;
    localparam int BOOT_TICKS = WB_HZ / 4;
    localparam int BOOT_BITS = $clog2(BOOT_TICKS+1);
    logic [BOOT_BITS-1:0] boot_ticks = BOOT_BITS'(BOOT_TICKS);
    assign boot_wait = !online && boot_ticks != 0;
    logic rtc_seed_pending, rtc_valid, rtc_failed, rtc_pending;
    logic [$clog2(WB_HZ/50+1)-1:0] rtc_delay;
    logic [63:0] rtc_output;
    logic [7:0] rtc_token;
    logic [1:0] ps2_pending;
    logic [7:0] ps2_token [0:1], ps2_output [0:1];
    logic hdmi_present, edid_busy, edid_ok, reset_pending;
    logic [7:0] edid_block, edid_token, reset_token;
    logic [6:0] edid_index;
    logic [7:0] edid_ram [0:127];

    function automatic logic [7:0] next_token(input logic [7:0] token);
        return token == 255 ? 8'd1 : token + 1'b1;
    endfunction

    logic [31:0] reply_magic;
    wire [2:0] rtc_index = frame_offset[2:0] - RTC[2:0];
    wire io_access = io_cyc && io_stb && |io_sel;
    wire reply_ok = state == APPLY && reply_magic == REPLY_MAGIC;
    wire link_lost = (state == WAIT_REPLY && frame_done && !frame_received) ||
                     (state == APPLY && reply_magic != REPLY_MAGIC);

    wire prepare = state == PREPARE && !frame_busy;
    wire [1:0] stream_hit;
    wire [7:0] stream_byte [0:1];
    pico_stream #(.BYTES(UART_BYTES), .COUNT_AT(UART_COUNT), .CREDIT_AT(UART_CREDIT), .DATA_AT(UART)) uart (
        .clk, .reset, .online, .prepare, .send(state == SEND), .unpack(state == UNPACK),
        .reply_valid(reply_magic == REPLY_MAGIC), .link_lost, .frame_offset, .reply_byte,
        .frame_hit(stream_hit[0]), .frame_byte(stream_byte[0]),
        .tx_valid(uart_tx_valid), .tx_data(uart_tx_data), .tx_ready(uart_tx_ready),
        .rx_valid(uart_rx_valid), .rx_data(uart_rx_data), .rx_ready(uart_rx_ready)
    );

    wire console_port = io_access && !io_data_port && io_sel[2];
    wire console_tx_ready, console_rx_valid;
    wire [7:0] console_rx_data;
    pico_stream #(.BYTES(CONSOLE_BYTES), .COUNT_AT(CONSOLE_COUNT), .CREDIT_AT(CONSOLE_CREDIT),
                  .DATA_AT(CONSOLE)) console (
        .clk, .reset, .online, .prepare, .send(state == SEND), .unpack(state == UNPACK),
        .reply_valid(reply_magic == REPLY_MAGIC), .link_lost, .frame_offset, .reply_byte,
        .frame_hit(stream_hit[1]), .frame_byte(stream_byte[1]),
        .tx_valid(console_port && io_we), .tx_data(io_wdata[23:16]), .tx_ready(console_tx_ready),
        .rx_valid(console_rx_valid), .rx_data(console_rx_data), .rx_ready(console_port && !io_we)
    );

    logic [8*24-1:0] header;
    logic [7:0] reply_flags, reply_kbd, reply_aux, reply_rtc, reply_edid, reply_reset;
    wire expected_edid = edid_busy && reply_edid == edid_token && !reply_flags[7];
    wire complete_ps2 [0:1];
    assign complete_ps2[0] = ps2_pending[0] && reply_kbd == ps2_token[0];
    assign complete_ps2[1] = ps2_pending[1] && reply_aux == ps2_token[1];

    always_comb begin
        send_byte = 0;
        if (stream_hit[0])
            send_byte = stream_byte[0];
        else if (stream_hit[1])
            send_byte = stream_byte[1];
        else if (frame_offset < UART)
            send_byte = header[8*frame_offset[4:0] +: 8];
        else if (frame_offset >= 8'(FRAME_BYTES-4))
            send_byte = 8'hff;
    end

    always_ff @(posedge clk) begin
        ps2_tx_done <= 0;
        ps2_tx_failed <= 0;
        rtc_seed <= 0;
        io_ack <= io_access;
        if (io_access && !io_we)
            io_rdata <= io_data_port ? {24'hffffff, edid_ram[edid_index]} :
                        {online, 5'b0, console_tx_ready, console_rx_valid,
                         console_rx_valid ? console_rx_data : 8'h00,
                         8'hff, 1'b0, reset_pending, rtc_failed, rtc_valid, edid_ok,
                         edid_busy, hdmi_present, online};
        if (reset) begin
            state <= PREPARE;
            online <= 0;
            boot_ticks <= $bits(boot_ticks)'(BOOT_TICKS);
            rtc_seed_pending <= 1;
            rtc_valid <= 0;
            rtc_failed <= 0;
            rtc_pending <= 0;
            rtc_token <= 0;
            rtc_delay <= 0;
            ps2_pending <= 0;
            ps2_rx_valid <= 0;
            ps2_token[0] <= 0;
            ps2_token[1] <= 0;
            hdmi_present <= 0;
            edid_busy <= 0;
            edid_ok <= 0;
            edid_index <= 0;
            edid_token <= 0;
            reset_pending <= 0;
            reset_token <= 0;
        end else begin
            if (boot_ticks != 0)
                boot_ticks <= boot_ticks - 1'b1;

            for (int port = 0; port < 2; port++) begin
                if (ps2_rx_ready[port])
                    ps2_rx_valid[port] <= 0;
                if (ps2_tx_valid[port] && !ps2_pending[port] && !ps2_tx_done[port]) begin
                    if (online) begin
                        ps2_token[port] <= next_token(ps2_token[port]);
                        ps2_output[port] <= ps2_tx_data;
                        ps2_pending[port] <= 1;
                    end else begin
                        ps2_tx_done[port] <= 1;
                        ps2_tx_failed[port] <= 1;
                    end
                end
                if (reply_ok && complete_ps2[port]) begin
                    ps2_pending[port] <= 0;
                    ps2_tx_done[port] <= 1;
                    ps2_tx_failed[port] <= reply_flags[4+port];
                end
            end

            if (rtc_write) begin
                rtc_delay <= $bits(rtc_delay)'(WB_HZ / 50);
                rtc_seed_pending <= 0;
            end else if (rtc_delay > 1) begin
                rtc_delay <= rtc_delay - 1'b1;
            end else if (rtc_delay == 1 && !rtc_set && !rtc_pending && online) begin
                rtc_delay <= 0;
                rtc_output <= rtc_current;
                rtc_token <= next_token(rtc_token);
                rtc_pending <= 1;
            end

            if (io_access && !io_we && io_data_port && io_sel[0])
                edid_index <= edid_index + 1'b1;
            if (io_access && io_we && !io_data_port) begin
                if (io_sel[0] && !edid_busy) begin
                    edid_index <= 0;
                    edid_ok <= 0;
                    edid_busy <= online && hdmi_present;
                    edid_block <= io_wdata[7:0];
                    edid_token <= next_token(edid_token);
                end
                if (io_sel[1] && io_wdata[8] && online && !reset_pending) begin
                    reset_pending <= 1;
                    reset_token <= next_token(reset_token);
                end
            end

            case (state)
                PREPARE: if (!frame_busy) begin
                    header <= {
                        8'b0, reset_pending ? reset_token : 8'b0, edid_block, edid_busy ? edid_token : 8'b0,
                        rtc_output, rtc_pending ? rtc_token : 8'b0,
                        ps2_output[1], ps2_pending[1] ? ps2_token[1] : 8'b0,
                        ps2_output[0], ps2_pending[0] ? ps2_token[0] : 8'b0,
                        16'b0,
                        2'b0, !online, rtc_seed_pending, ps2_enabled,
                        ps2_enabled & ~ps2_rx_valid, REQUEST_MAGIC
                    };
                    frame_offset <= 0;
                    state <= PACK;
                end
                PACK: begin
                    frame_offset <= frame_offset + 1'b1;
                    if (frame_offset == 8'(FRAME_BYTES-1))
                        state <= SEND;
                end
                SEND: state <= WAIT_REPLY;
                WAIT_REPLY: if (frame_done) begin
                    frame_offset <= 0;
                    state <= frame_received ? UNPACK : PREPARE;
                end
                UNPACK: begin
                    frame_offset <= frame_offset + 1'b1;
                    case (frame_offset)
                        0,1,2,3: reply_magic[8*frame_offset[1:0] +: 8] <= reply_byte;
                        FLAGS: reply_flags <= reply_byte;
                        KBD_TOKEN: reply_kbd <= reply_byte;
                        KBD_BYTE: if (reply_magic == REPLY_MAGIC && reply_flags[0]) begin
                            ps2_rx_data[0] <= reply_byte;
                            ps2_rx_valid[0] <= 1;
                        end
                        AUX_TOKEN: reply_aux <= reply_byte;
                        AUX_BYTE: if (reply_magic == REPLY_MAGIC && reply_flags[1]) begin
                            ps2_rx_data[1] <= reply_byte;
                            ps2_rx_valid[1] <= 1;
                        end
                        RTC_TOKEN: reply_rtc <= reply_byte;
                        RTC, RTC+1, RTC+2, RTC+3, RTC+4, RTC+5, RTC+6, RTC+7:
                            rtc_calendar[{rtc_index, 3'b000} +: 8] <= reply_byte;
                        EDID_TOKEN: reply_edid <= reply_byte;
                        RESET_TOKEN: reply_reset <= reply_byte;
                        default: ;
                    endcase
                    if (frame_offset >= EDID && frame_offset < EDID + 128 && expected_edid &&
                        reply_magic == REPLY_MAGIC)
                        edid_ram[7'(frame_offset - EDID)] <= reply_byte;
                    if (frame_offset == 8'(FRAME_BYTES-1))
                        state <= APPLY;
                end
                APPLY: begin
                    state <= PREPARE;
                    if (reply_ok) begin
                        online <= 1;
                        hdmi_present <= reply_flags[3];
                        if (!reply_flags[3])
                            edid_ok <= 0;
                        if (rtc_seed_pending && reply_flags[2] && !rtc_write && !rtc_set) begin
                            rtc_seed_pending <= 0;
                            rtc_seed <= 1;
                            rtc_valid <= 1;
                        end
                        if (rtc_pending && reply_rtc == rtc_token) begin
                            rtc_pending <= 0;
                            rtc_failed <= reply_flags[6];
                            rtc_valid <= !reply_flags[6];
                        end
                        if (edid_busy && reply_edid == edid_token) begin
                            edid_busy <= 0;
                            edid_ok <= expected_edid && reply_flags[3];
                        end
                        if (reset_pending && reply_reset == reset_token)
                            reset_pending <= 0;
                    end
                end
                default: state <= PREPARE;
            endcase

            if (link_lost) begin
                online <= 0;
                hdmi_present <= 0;
                edid_ok <= 0;
                edid_busy <= 0;
                reset_pending <= 0;
                ps2_tx_done <= ps2_pending;
                ps2_tx_failed <= ps2_pending;
                ps2_pending <= 0;
                ps2_rx_valid <= 0;
            end
        end
    end
endmodule

// One byte stream through the mailbox. Each direction has a count and a
// credit byte and a region of BYTES data bytes. The Pico grants the credit
// for the FPGA's next frame, and the FPGA grants room in its receive queue.
module pico_stream #(
    parameter int BYTES = 64,
    parameter logic [7:0] COUNT_AT = 5, CREDIT_AT = 6, DATA_AT = 24
) (
    input  wire        clk, reset, online,
    // prepare latches the request, send passes it to the link, and unpack
    // walks the reply. reply_valid holds once the reply's magic matched.
    input  wire        prepare, send, unpack, reply_valid, link_lost,
    input  wire [7:0]  frame_offset, reply_byte,
    output logic       frame_hit,
    output logic [7:0] frame_byte,
    input  wire        tx_valid, rx_ready,
    input  wire [7:0]  tx_data,
    output wire        tx_ready, rx_valid,
    output wire [7:0]  rx_data
);
    localparam int IB = $clog2(BYTES);
    logic [7:0] tx_ram [0:BYTES-1], rx_ram [0:BYTES-1];
    logic [IB-1:0] tx_head, tx_tail, rx_head, rx_tail;
    logic [IB:0] tx_count, rx_count, send_count, send_credit, receive_count, pico_credit;
    wire [8:0] data_offset = 9'(frame_offset) - 9'(DATA_AT);
    wire [IB-1:0] tx_index = tx_head + data_offset[IB-1:0];
    wire tx_push = online && tx_valid && tx_ready;
    wire rx_pop = rx_ready && rx_valid;
    wire rx_push = unpack && reply_valid && !data_offset[8] && data_offset < 9'(receive_count);
    assign tx_ready = !online || tx_count != (IB+1)'(BYTES);
    assign rx_valid = rx_count != 0;
    assign rx_data = rx_ram[rx_head];

    always_comb begin
        frame_hit = 1;
        frame_byte = 0;
        if (frame_offset == COUNT_AT)
            frame_byte = 8'(send_count);
        else if (frame_offset == CREDIT_AT)
            frame_byte = 8'(send_credit);
        else if (!data_offset[8] && data_offset < 9'(send_count))
            frame_byte = tx_ram[tx_index];
        else
            frame_hit = 0;
    end

    always_ff @(posedge clk) begin
        if (tx_push)
            tx_ram[tx_tail] <= tx_data;
        if (rx_push)
            rx_ram[rx_tail] <= reply_byte;
    end

    always_ff @(posedge clk) begin
        if (reset) begin
            tx_head <= 0;
            tx_tail <= 0;
            tx_count <= 0;
            rx_head <= 0;
            rx_tail <= 0;
            rx_count <= 0;
            pico_credit <= 0;
        end else begin
            if (tx_push)
                tx_tail <= tx_tail + 1'b1;
            if (send)
                tx_head <= tx_head + send_count[IB-1:0];
            tx_count <= tx_count + (IB+1)'(tx_push) - (send ? send_count : '0);
            if (rx_push)
                rx_tail <= rx_tail + 1'b1;
            if (rx_pop)
                rx_head <= rx_head + 1'b1;
            rx_count <= rx_count + (IB+1)'(rx_push) - (IB+1)'(rx_pop);
            if (prepare) begin
                send_count <= tx_count < pico_credit ? tx_count : pico_credit;
                send_credit <= (IB+1)'(BYTES) - rx_count;
            end
            if (unpack && frame_offset == COUNT_AT)
                receive_count <= reply_byte > 8'(send_credit) ? send_credit : reply_byte[IB:0];
            if (unpack && frame_offset == CREDIT_AT)
                pico_credit <= reply_byte > 8'(BYTES) ? (IB+1)'(BYTES) : reply_byte[IB:0];
            if (link_lost) begin
                pico_credit <= 0;
                tx_head <= tx_tail;
                tx_count <= 0;
            end
        end
    end
endmodule
