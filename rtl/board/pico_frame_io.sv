// One mailbox exchange with the Pico: a 256-byte request and reply, each
// optionally followed by a packet (pico_peripherals describes them).
//
// A request's packet is a frame of tx_length bytes that the link reads from
// the NIC's buffer RAM from page tx_page (of the RAM, not the NIC's). A reply's packet is rx_length bytes with
// a four-byte header; the link writes it into the NIC's receive ring at
// rx_page, wrapping from rx_stop to rx_start (rx_to_ring), or into the
// control buffer from offset 0 (rx_to_control), or nowhere, and keeps its
// first ten bytes in rx_head. Each packet is padded with zeros to a word
// and followed by a word of ones, so the bus idles high after it. All these
// inputs hold from start until done, and rx_head from done until the next
// start.
module pico_frame_io #(
    parameter int BYTES = 256
) (
    input  wire        clk, reset, ref_clk,
    input  wire        write_byte, start,
    input  wire [7:0]  offset, write_data,
    output wire [7:0]  read_data,
    output wire        busy, done, received,
    input  wire [10:0] tx_length,
    input  wire [6:0]  tx_page,
    input  wire [11:0] rx_length,
    input  wire        rx_to_ring, rx_to_control,
    input  wire [7:0]  rx_page, rx_start, rx_stop,
    output logic [7:0] rx_head [0:9],
    // The NIC's buffer RAM, byte addresses from 4000h, read data one clock
    // after the address.
    output logic [14:0] ram_addr,
    output logic        ram_we = 0,
    output logic [7:0]  ram_wdata,
    input  wire  [7:0]  ram_rdata,
    output logic [9:0]  control_addr,
    output logic        control_we = 0,
    output logic [7:0]  control_wdata,
    output wire        pico_sck,
    output logic       pico_cs_n = 1,
    inout  wire [3:0]  pico_data
);
    // Each RAM has one writer. The two toggles hand off the completed buffers
    // and keep both interfaces away from the same buffer during modification.
    logic [7:0] tx_ram [0:BYTES-1], rx_ram [0:BYTES-1];
    logic request = 0, reply = 0, result = 0;
    (* ASYNC_REG = "TRUE" *) logic [1:0] request_sync = '0, reply_sync = '0;
    (* ASYNC_REG = "TRUE" *) logic [1:0] ref_reset = '1;
    logic seen = 0;
    assign read_data = rx_ram[offset];
    assign busy = request != reply_sync[1];
    assign done = reply_sync[1] != seen;
    assign received = result;

    always_ff @(posedge clk) begin
        reply_sync <= {reply_sync[0], reply};
        seen <= reply_sync[1];
        if (write_byte)
            tx_ram[offset] <= write_data;
        if (start)
            request <= !request;
    end

    always_ff @(posedge ref_clk)
        ref_reset <= {ref_reset[0], reset};

    typedef enum logic [2:0] {RECOVER, IDLE, START_TX, TX, START_RX, RX} state_t;
    state_t state = RECOVER;
    localparam int TIMEOUT = 200_000_000 / 5;
    localparam int RESET_GAP = 200_000_000 / 50;
    logic [$clog2(TIMEOUT+1)-1:0] timer = 0;
    // The bytes on the wire: the mailbox, then the padded packet and its
    // word of ones.
    function automatic logic [10:0] padded(input logic [11:0] length);
        logic [11:0] words = (length + 12'd3) & ~12'd3;
        return length == 0 ? 11'd0 : 11'(words + 12'd4);
    endfunction
    wire [10:0] tx_padded = padded({1'b0, tx_length});
    wire [10:0] tx_pad_end = 11'((tx_length + 11'd3) & ~11'd3);
    wire [10:0] rx_padded = padded(rx_length);
    logic [11:0] nibble;
    logic [3:0] low_nibble;
    wire from_pico = state == START_RX || state == RX;
    wire tx_step, rx_step, phy_busy;
    wire [3:0] rx_data;
    wire [11:0] tx_nibbles = {BYTES[10:0] + tx_padded, 1'b0};
    wire [11:0] rx_nibbles = {BYTES[10:0] + rx_padded, 1'b0};
    // The nibble counter moves only on PHY steps, at least four ticks
    // apart. The next nibble comes from a three-tick pipeline: the RAM
    // address, the mailbox and RAM reads, then the nibble itself.
    logic [3:0] tx_nibble;
    pico_link_phy phy (
        .clk(ref_clk), .reset(ref_reset[1] || state == RECOVER),
        .start(state == START_TX || state == START_RX), .from_pico,
        .period_ticks(8'd4), .sample_delay(4'd8), .tx_phase(2'd1),
        .nibble_count(16'(from_pico ? rx_nibbles : tx_nibbles)),
        .tx_data(tx_nibble), .tx_step, .rx_step, .rx_data,
        .busy(phy_busy), .sck(pico_sck), .data(pico_data)
    );

    // Transmit pipeline. Byte b of the request is mailbox byte b below
    // BYTES, then frame byte b - BYTES, zero padding and ones.
    logic [11:0] s1_nibble, s2_nibble;
    logic [7:0] s2_mail;
    wire [10:0] s2_byte = s2_nibble[11:1];
    wire [10:0] s2_packet = s2_byte - 11'(BYTES);
    logic [7:0] tx_byte;
    always_comb begin
        if (s2_byte < 11'(BYTES))
            tx_byte = s2_mail;
        else if (s2_packet < tx_length)
            tx_byte = ram_rdata;
        else if (s2_packet < tx_pad_end)
            tx_byte = 8'h00;
        else
            tx_byte = 8'hff;
    end
    wire [10:0] next_packet = nibble[11:1] - 11'(BYTES);

    // Receive: byte k of the packet goes to ring page ring_page, offset
    // ring_offset, which wrap like the 8390's own writes.
    logic [7:0] ring_page, ring_offset;
    wire [10:0] rx_byte = nibble[11:1];
    wire [10:0] rx_packet = rx_byte - 11'(BYTES);
    wire [7:0] page_after = ring_page + 1'b1;

    always_ff @(posedge ref_clk) begin
        request_sync <= {request_sync[0], request};
        ram_we <= 0;
        control_we <= 0;
        s1_nibble <= nibble;
        s2_nibble <= s1_nibble;
        s2_mail <= tx_ram[s1_nibble[8:1]];
        tx_nibble <= s2_nibble[0] ? tx_byte[7:4] : tx_byte[3:0];
        if (!from_pico)
            ram_addr <= {tx_page, 8'h00} + 15'(next_packet);
        if (tx_step || rx_step)
            nibble <= nibble + 1'b1;
        if (rx_step) begin
            if (nibble[0]) begin
                if (rx_byte < 11'(BYTES))
                    rx_ram[rx_byte[7:0]] <= {rx_data, low_nibble};
                else if (rx_packet < 11'(rx_length)) begin
                    if (rx_packet < 10)
                        rx_head[rx_packet[3:0]] <= {rx_data, low_nibble};
                    if (rx_to_ring) begin
                        ram_addr <= {ring_page[6:0] - 7'h40, ring_offset};
                        ram_we <= ring_page >= 8'h40 && ring_page < 8'hc0;
                        ram_wdata <= {rx_data, low_nibble};
                        ring_offset <= ring_offset + 1'b1;
                        if (ring_offset == 8'hff)
                            ring_page <= page_after == rx_stop ? rx_start : page_after;
                    end
                    if (rx_to_control && rx_packet < 11'd1024) begin
                        control_addr <= rx_packet[9:0];
                        control_we <= 1;
                        control_wdata <= {rx_data, low_nibble};
                    end
                end
            end else
                low_nibble <= rx_data;
        end
        if (ref_reset[1]) begin
            state <= RECOVER;
            pico_cs_n <= 1;
            result <= 0;
            timer <= $bits(timer)'(RESET_GAP);
        end else if ((state == TX || state == RX) && phy_busy && timer == 0) begin
            state <= RECOVER;
            pico_cs_n <= 1;
            result <= 0;
            reply <= request_sync[1];
            timer <= $bits(timer)'(RESET_GAP);
        end else begin
            if (timer != 0)
                timer <= timer - 1'b1;
            case (state)
                RECOVER: if (timer == 0)
                    state <= IDLE;
                IDLE: if (request_sync[1] != reply) begin
                    pico_cs_n <= 0;
                    state <= START_TX;
                end
                START_TX: begin
                    nibble <= 0;
                    timer <= $bits(timer)'(TIMEOUT);
                    state <= TX;
                end
                TX: if (!phy_busy) begin
                    pico_cs_n <= 1;
                    state <= START_RX;
                end
                START_RX: begin
                    nibble <= 0;
                    ring_page <= rx_page;
                    ring_offset <= 0;
                    timer <= $bits(timer)'(TIMEOUT);
                    state <= RX;
                end
                RX: if (!phy_busy) begin
                    result <= 1;
                    reply <= request_sync[1];
                    state <= IDLE;
                end
                default: state <= RECOVER;
            endcase
        end
    end
endmodule
