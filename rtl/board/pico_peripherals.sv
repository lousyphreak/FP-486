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
    // The Pico's calendar bytes, 7 bits each, seconds first.
    output logic [55:0] rtc_calendar,
    // 55Ch-55Fh: EDID data at 55Ch; 55Dh and 55Eh the WLAN control
    // channel (see below).
    input  wire        io_cyc, io_stb, io_we, io_data_port,
    input  wire [3:0]  io_sel,
    input  wire [23:0] io_wdata,
    output logic       io_ack,
    output logic [31:0] io_rdata,
    // The RTL8029 (rtl8029): the WLAN station address, the frame waiting
    // to go, the receive ring, and the NIC's buffer RAM in ref_clk.
    output logic [47:0] wlan_mac = '0,
    input  wire        nic_tx_request,
    input  wire [6:0]  nic_tx_page,
    input  wire [10:0] nic_tx_length,
    output logic       nic_tx_done = 0, nic_tx_carrier,
    input  wire        nic_rx_enabled, nic_rx_room, nic_rx_busy,
    input  wire [7:0]  nic_rx_page, nic_rx_start, nic_rx_stop,
    output logic       nic_rx_frame = 0,
    output logic [7:0] nic_rx_frame_page,
    output logic [10:0] nic_rx_length,
    output logic [47:0] nic_rx_destination,
    output wire [14:0] nic_ram_addr,
    output wire        nic_ram_we,
    output wire [7:0]  nic_ram_wdata,
    input  wire [7:0]  nic_ram_rdata
);
    // Byte offsets in the FPGA/Pico mailbox. A word of ones marks turnaround.
    localparam int FRAME_BYTES = 256, UART_BYTES = 64, CONSOLE_BYTES = 32;
    localparam logic [7:0] FLAGS = 4, UART_COUNT = 5, UART_CREDIT = 6,
        KBD_TOKEN = 7, KBD_BYTE = 8, AUX_TOKEN = 9, AUX_BYTE = 10,
        RTC_TOKEN = 11, RTC = 12, EDID_TOKEN = 20, EDID_BLOCK = 21,
        RESET_TOKEN = 22, UART = 24, EDID = 88, CONSOLE_COUNT = 216,
        CONSOLE_CREDIT = 217, CONSOLE = 220;
    localparam logic [31:0] REQUEST_MAGIC = 32'h31515046, REPLY_MAGIC = 32'h31525046;
    // The network fields. A request carries the WLAN command token and,
    // while it is set, the command at 88-215; FLAGS bit 6 grants the Pico
    // one Ethernet frame. NET_LENGTH gives the length of the frame that
    // follows the request. A reply carries the WLAN state in NET_STATE and
    // announces at NET_LENGTH the packet that follows the next reply: type
    // in bits 15:12, bytes with its four-byte header in 11:0.
    localparam logic [7:0] NET_STATE = 23, NET_COMMAND = 88, NET_LENGTH = 218;
    localparam int COMMAND_BYTES = 128, CONTROL_BYTES = 1024;
    localparam logic [3:0] PACKET_ETH = 1, PACKET_INFO = 2, PACKET_REPLY = 3;
    typedef enum logic [2:0] {PREPARE, PACK, SEND, WAIT_REPLY, UNPACK, APPLY} state_t;
    state_t state = PREPARE;
    logic [7:0] frame_offset = 0, send_byte;
    wire [7:0] reply_byte;
    wire frame_busy, frame_done, frame_received;

    // The packets of this exchange, set in PREPARE.
    logic [10:0] send_length = '0;
    logic [6:0] send_page;
    logic [7:0] ring_page, ring_start, ring_stop;
    logic [3:0] carry_type = '0, announce_type = '0;
    logic [11:0] carry_length = '0, announce_length = '0;
    logic carry_ring = 0, carry_control = 0;
    wire [7:0] packet_head [0:9];
    wire [9:0] control_addr;
    wire control_we;
    wire [7:0] control_wdata;
    pico_frame_io #(.BYTES(FRAME_BYTES)) transport (
        .clk, .reset, .ref_clk, .write_byte(state == PACK), .start(state == SEND),
        .offset(frame_offset), .write_data(send_byte), .read_data(reply_byte),
        .busy(frame_busy), .done(frame_done), .received(frame_received),
        .tx_length(send_length), .tx_page(send_page), .rx_length(carry_length),
        .rx_to_ring(carry_ring), .rx_to_control(carry_control),
        .rx_page(ring_page), .rx_start(ring_start), .rx_stop(ring_stop), .rx_head(packet_head),
        .ram_addr(nic_ram_addr), .ram_we(nic_ram_we), .ram_wdata(nic_ram_wdata), .ram_rdata(nic_ram_rdata),
        .control_addr, .control_we, .control_wdata,
        .pico_sck, .pico_cs_n, .pico_data
    );

    // WLAN control. The guest writes a command to 55Dh, after 01h to 55Eh
    // has rewound it, and submits it with 02h to 55Eh. The Pico answers with
    // a reply packet into the control buffer, read from 55Dh from the start.
    // 55Eh reads bit 0 command pending, 1 reply ready, 2 WLAN link up,
    // 3 WLAN available, 6 station address known, 7 Pico link up.
    logic [7:0] command_ram [0:COMMAND_BYTES-1];
    logic [7:0] command_count, command_token;
    logic command_pending, reply_ready;
    // The last connect, kept for a Pico that restarts: it comes back knowing
    // no network, and neither the BIOS nor a driver would name it again. A
    // new session sends it ahead of the guest's commands, under a token of
    // its own. A disconnect forgets it.
    localparam logic [7:0] OP_CONNECT = 2, OP_DISCONNECT = 3, JOIN_TOKEN = 255;
    logic [7:0] join_ram [0:COMMAND_BYTES-1];
    logic [7:0] command_op;
    logic join_kept, join_pending, send_join;
    logic [9:0] reply_read;
    logic [7:0] control_ram [0:CONTROL_BYTES-1];
    logic [7:0] control_byte;
    always_ff @(posedge ref_clk)
        if (control_we)
            control_ram[control_addr] <= control_wdata;
    always_ff @(posedge clk)
        control_byte <= control_ram[reply_read];
    logic wlan_link, wlan_tx_room, wlan_available, mac_valid;
    logic granted, tx_sent;
    logic [7:0] reply_net;
    logic [15:0] reply_announce;
    logic online = 0;
    wire [7:0] wlan_status = {online, mac_valid, 2'b0, wlan_available, wlan_link, reply_ready, command_pending};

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

    function automatic logic [7:0] next_command(input logic [7:0] token);
        return token == JOIN_TOKEN - 1 ? 8'd1 : token + 1'b1;
    endfunction

    function automatic logic [7:0] next_token(input logic [7:0] token);
        return token == 255 ? 8'd1 : token + 1'b1;
    endfunction

    logic [31:0] reply_magic;
    wire [2:0] rtc_index = frame_offset[2:0] - RTC[2:0];
    wire io_access = io_cyc && io_stb && |io_sel;
    wire reply_ok = state == APPLY && reply_magic == REPLY_MAGIC;
    wire link_lost = (state == WAIT_REPLY && frame_done && !frame_received) ||
                     (state == APPLY && reply_magic != REPLY_MAGIC);

    wire prepare = state == PREPARE && !frame_busy && !nic_rx_busy;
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
        else if (frame_offset >= NET_COMMAND && frame_offset < 8'(NET_COMMAND + COMMAND_BYTES))
            send_byte = send_join ? join_ram[7'(frame_offset - NET_COMMAND)] :
                        command_pending ? command_ram[7'(frame_offset - NET_COMMAND)] : 8'h00;
        else if (frame_offset == NET_LENGTH)
            send_byte = send_length[7:0];
        else if (frame_offset == NET_LENGTH + 1)
            send_byte = {5'b0, send_length[10:8]};
        else if (frame_offset >= 8'(FRAME_BYTES-4))
            send_byte = 8'hff;
    end

    always_ff @(posedge clk) begin
        ps2_tx_done <= 0;
        ps2_tx_failed <= 0;
        rtc_seed <= 0;
        io_ack <= io_access;
        nic_tx_done <= 0;
        nic_rx_frame <= 0;
        if (io_access && !io_we)
            io_rdata <= io_data_port ? {8'hff, wlan_status, control_byte, edid_ram[edid_index]} :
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
            command_count <= 0;
            command_token <= 0;
            command_pending <= 0;
            join_kept <= 0;
            join_pending <= 0;
            send_join <= 0;
            reply_ready <= 0;
            reply_read <= 0;
            wlan_link <= 0;
            wlan_tx_room <= 0;
            wlan_available <= 0;
            mac_valid <= 0;
            granted <= 0;
            tx_sent <= 0;
            send_length <= 0;
            carry_type <= 0;
            carry_length <= 0;
            carry_ring <= 0;
            carry_control <= 0;
            announce_type <= 0;
            announce_length <= 0;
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
            if (io_access && !io_we && io_data_port && io_sel[1])
                reply_read <= reply_read + 1'b1;
            if (io_access && io_we && io_data_port) begin
                if (io_sel[1] && command_count != 8'(COMMAND_BYTES)) begin
                    command_ram[7'(command_count)] <= io_wdata[15:8];
                    command_count <= command_count + 1'b1;
                    if (command_count == 0)
                        command_op <= io_wdata[15:8];
                    if (command_count == 0 ? io_wdata[15:8] == OP_CONNECT : command_op == OP_CONNECT) begin
                        join_ram[7'(command_count)] <= io_wdata[15:8];
                        join_kept <= 0;
                        join_pending <= 0;
                    end
                end
                if (io_sel[2] && io_wdata[16]) begin
                    command_count <= 0;
                    reply_read <= 0;
                end
                if (io_sel[2] && io_wdata[17]) begin
                    command_token <= next_command(command_token);
                    command_pending <= 1;
                    if (command_op == OP_CONNECT || command_op == OP_DISCONNECT) begin
                        join_kept <= command_op == OP_CONNECT;
                        join_pending <= 0;
                    end
                    reply_ready <= 0;
                    reply_read <= 0;
                end
            end
            // A frame with nowhere to go completes at once, carrier lost.
            if (nic_tx_request && !nic_tx_done && !tx_sent && (!online || !wlan_link)) begin
                nic_tx_done <= 1;
                nic_tx_carrier <= 0;
            end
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
                PREPARE: if (!frame_busy && !nic_rx_busy) begin
                    send_join <= join_pending;
                    header <= {
                        join_pending ? JOIN_TOKEN : command_pending ? command_token : 8'b0,
                        reset_pending ? reset_token : 8'b0, edid_block, edid_busy ? edid_token : 8'b0,
                        rtc_output, rtc_pending ? rtc_token : 8'b0,
                        ps2_output[1], ps2_pending[1] ? ps2_token[1] : 8'b0,
                        ps2_output[0], ps2_pending[0] ? ps2_token[0] : 8'b0,
                        16'b0,
                        1'b0, online && nic_rx_room, !online, rtc_seed_pending, ps2_enabled,
                        ps2_enabled & ~ps2_rx_valid, REQUEST_MAGIC
                    };
                    // The packet the last reply announced follows this
                    // reply. An Ethernet frame goes into the ring if it was
                    // granted and the 8390 still receives; room for it was
                    // kept with the grant.
                    granted <= online && nic_rx_room;
                    carry_type <= online ? announce_type : 4'd0;
                    carry_length <= online ? announce_length : 12'd0;
                    carry_ring <= online && announce_type == PACKET_ETH && granted && nic_rx_enabled;
                    carry_control <= online && announce_type == PACKET_REPLY;
                    ring_page <= nic_rx_page;
                    ring_start <= nic_rx_start;
                    ring_stop <= nic_rx_stop;
                    tx_sent <= online && wlan_link && wlan_tx_room && nic_tx_request && !nic_tx_done;
                    send_length <= online && wlan_link && wlan_tx_room && nic_tx_request && !nic_tx_done ?
                                   nic_tx_length : 11'd0;
                    send_page <= nic_tx_page;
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
                            rtc_calendar[7 * rtc_index +: 7] <= reply_byte[6:0];
                        EDID_TOKEN: reply_edid <= reply_byte;
                        RESET_TOKEN: reply_reset <= reply_byte;
                        NET_STATE: reply_net <= reply_byte;
                        NET_LENGTH: reply_announce[7:0] <= reply_byte;
                        NET_LENGTH + 1: reply_announce[15:8] <= reply_byte;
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
                        if (!online)
                            join_pending <= join_kept;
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
                        wlan_link <= reply_net[0];
                        wlan_tx_room <= reply_net[1];
                        wlan_available <= reply_net[2];
                        // Longer than any packet: the Pico would not send it.
                        announce_type <= reply_announce[11:0] > 12'd1520 ? 4'd0 : reply_announce[15:12];
                        announce_length <= reply_announce[11:0] > 12'd1520 ? 12'd0 : reply_announce[11:0];
                        if (tx_sent) begin
                            nic_tx_done <= 1;
                            nic_tx_carrier <= 1;
                        end
                        tx_sent <= 0;
                        if (carry_ring && carry_length >= 12'd18) begin
                            nic_rx_frame <= 1;
                            nic_rx_frame_page <= ring_page;
                            nic_rx_length <= 11'(carry_length - 12'd4);
                            nic_rx_destination <= {packet_head[4], packet_head[5], packet_head[6],
                                                   packet_head[7], packet_head[8], packet_head[9]};
                        end
                        if (carry_type == PACKET_INFO && carry_length >= 12'd10) begin
                            wlan_mac <= {packet_head[4], packet_head[5], packet_head[6],
                                         packet_head[7], packet_head[8], packet_head[9]};
                            mac_valid <= 1;
                        end
                        if (carry_control && packet_head[1] == JOIN_TOKEN)
                            join_pending <= 0;
                        if (carry_control && command_pending && packet_head[1] == command_token) begin
                            command_pending <= 0;
                            reply_ready <= 1;
                        end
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
                wlan_link <= 0;
                announce_type <= 0;
                announce_length <= 0;
                if (tx_sent) begin
                    nic_tx_done <= 1;
                    nic_tx_carrier <= 0;
                end
                tx_sent <= 0;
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
