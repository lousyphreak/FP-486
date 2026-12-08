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
    localparam int FRAME_BYTES = 224, UART_BYTES = 64;
    localparam logic [7:0] FLAGS = 4, UART_COUNT = 5, UART_CREDIT = 6,
        KBD_TOKEN = 7, KBD_BYTE = 8, AUX_TOKEN = 9, AUX_BYTE = 10,
        RTC_TOKEN = 11, RTC = 12, EDID_TOKEN = 20, EDID_BLOCK = 21,
        RESET_TOKEN = 22, UART = 24, EDID = 88;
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

    logic [7:0] uart_out [0:UART_BYTES-1], uart_in [0:UART_BYTES-1];
    logic [5:0] tx_head, tx_tail, rx_head, rx_tail;
    logic [6:0] tx_count, rx_count, send_count, send_credit, receive_count, pico_credit;
    logic [31:0] reply_magic;
    wire [5:0] tx_index = tx_head + frame_offset[5:0] - UART[5:0];
    wire [2:0] rtc_index = frame_offset[2:0] - RTC[2:0];
    wire tx_push = online && uart_tx_valid && uart_tx_ready;
    wire rx_pop = uart_rx_ready && uart_rx_valid;
    wire rx_push = state == UNPACK && reply_magic == REPLY_MAGIC &&
                   frame_offset >= UART && frame_offset < UART + {1'b0,receive_count};
    assign uart_tx_ready = !online || tx_count != 7'(UART_BYTES);
    assign uart_rx_valid = rx_count != 0;
    assign uart_rx_data = uart_in[rx_head];

    logic [8*24-1:0] header;
    logic [7:0] reply_flags, reply_kbd, reply_aux, reply_rtc, reply_edid, reply_reset;
    wire expected_edid = edid_busy && reply_edid == edid_token && !reply_flags[7];
    wire complete_ps2 [0:1];
    assign complete_ps2[0] = ps2_pending[0] && reply_kbd == ps2_token[0];
    assign complete_ps2[1] = ps2_pending[1] && reply_aux == ps2_token[1];

    always_comb begin
        send_byte = 0;
        if (frame_offset < UART)
            send_byte = header[8*frame_offset[4:0] +: 8];
        else if (frame_offset < UART + {1'b0,send_count})
            send_byte = uart_out[tx_index];
        else if (frame_offset >= 8'(FRAME_BYTES-4))
            send_byte = 8'hff;
    end

    wire io_access = io_cyc && io_stb && |io_sel;
    wire reply_ok = state == APPLY && reply_magic == REPLY_MAGIC;
    wire link_lost = (state == WAIT_REPLY && frame_done && !frame_received) ||
                     (state == APPLY && reply_magic != REPLY_MAGIC);
    always_ff @(posedge clk) begin
        ps2_tx_done <= 0;
        ps2_tx_failed <= 0;
        rtc_seed <= 0;
        io_ack <= io_access;
        if (io_access && !io_we)
            io_rdata <= io_data_port ? {24'hffffff, edid_ram[edid_index]} :
                        {24'hffffff, 1'b0, reset_pending, rtc_failed, rtc_valid, edid_ok,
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
            tx_head <= 0;
            tx_tail <= 0;
            tx_count <= 0;
            rx_head <= 0;
            rx_tail <= 0;
            rx_count <= 0;
            pico_credit <= 0;
        end else begin
            if (boot_ticks != 0)
                boot_ticks <= boot_ticks - 1'b1;
            if (tx_push) begin
                uart_out[tx_tail] <= uart_tx_data;
                tx_tail <= tx_tail + 1'b1;
            end
            if (state == SEND)
                tx_head <= tx_head + send_count[5:0];
            tx_count <= tx_count + 7'(tx_push) - (state == SEND ? send_count : 7'd0);
            if (rx_push) begin
                uart_in[rx_tail] <= reply_byte;
                rx_tail <= rx_tail + 1'b1;
            end
            if (rx_pop)
                rx_head <= rx_head + 1'b1;
            rx_count <= rx_count + 7'(rx_push) - 7'(rx_pop);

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
                    send_count <= tx_count < pico_credit ? tx_count : pico_credit;
                    send_credit <= 7'(UART_BYTES) - rx_count;
                    header <= {
                        8'b0, reset_pending ? reset_token : 8'b0, edid_block, edid_busy ? edid_token : 8'b0,
                        rtc_output, rtc_pending ? rtc_token : 8'b0,
                        ps2_output[1], ps2_pending[1] ? ps2_token[1] : 8'b0,
                        ps2_output[0], ps2_pending[0] ? ps2_token[0] : 8'b0,
                        8'(7'(UART_BYTES) - rx_count), 8'(tx_count < pico_credit ? tx_count : pico_credit),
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
                        UART_COUNT: receive_count <= reply_byte > {1'b0,send_credit} ? send_credit : reply_byte[6:0];
                        UART_CREDIT: pico_credit <= reply_byte > 8'(UART_BYTES) ? 7'(UART_BYTES) : reply_byte[6:0];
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
                pico_credit <= 0;
                ps2_tx_done <= ps2_pending;
                ps2_tx_failed <= ps2_pending;
                ps2_pending <= 0;
                ps2_rx_valid <= 0;
                tx_head <= tx_tail;
                tx_count <= 0;
            end
        end
    end
endmodule
