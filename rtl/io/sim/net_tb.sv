// The RTL8029 and the Pico link as on the board, for net_tb.cpp: the NIC's
// block at C100h, the Pico's ports at 558h-55Fh, and the link's pins,
// which net_tb.cpp drives as the Pico firmware does. The data lines idle
// high, as the board leaves them after each word of ones.
module net_tb (
    input  wire         clk, ref_clk, reset, nic_reset,
    input  wire         cyc, stb, we,
    input  wire [15:2]  addr,
    input  wire [3:0]   sel,
    input  wire [31:0]  wdata,
    output wire         ack,
    output wire [31:0]  rdata,
    output wire         irq,
    output wire         pico_sck, pico_cs_n,
    input  wire         pico_drive_d0, pico_drive_all,
    input  wire [3:0]   pico_out,
    output wire [3:0]   bus,
    output wire         online,
    output wire [47:0]  mac,
    output wire [11:0]  carry
);
    wire [3:0] pico_data;
    assign pico_data[0] = pico_drive_d0 || pico_drive_all ? pico_out[0] : 1'bz;
    assign pico_data[3:1] = pico_drive_all ? pico_out[3:1] : 3'bz;
    pullup (pico_data[0]);
    pullup (pico_data[1]);
    pullup (pico_data[2]);
    pullup (pico_data[3]);
    assign bus = pico_data;

    wire nic_cyc = cyc && addr[15:5] == 11'(16'hc100 >> 5);
    wire pico_cyc = cyc && addr[15:3] == 13'(16'h0558 >> 3);
    wire nic_ack, pico_ack;
    wire [31:0] nic_rdata, pico_rdata;
    assign ack = nic_ack || pico_ack;
    assign rdata = nic_cyc ? nic_rdata : pico_rdata;
    assign online = pico.online;
    assign mac = wlan_mac;
    assign carry = pico.carry_length;

    wire [47:0] wlan_mac, nic_rx_destination;
    wire nic_tx_request, nic_tx_done, nic_tx_carrier, nic_rx_enabled, nic_rx_room, nic_rx_busy, nic_rx_frame;
    wire [6:0] nic_tx_page;
    wire [7:0] nic_rx_page, nic_rx_start, nic_rx_stop, nic_rx_frame_page;
    wire [10:0] nic_tx_length, nic_rx_length;
    wire [14:0] nic_ram_addr;
    wire nic_ram_we;
    wire [7:0] nic_ram_wdata, nic_ram_rdata;
    rtl8029 nic (
        .clk, .reset(nic_reset), .cyc(nic_cyc), .stb, .we, .addr(addr[4:2]), .sel, .wdata,
        .ack(nic_ack), .rdata(nic_rdata), .irq, .station(wlan_mac),
        .tx_request(nic_tx_request), .tx_page(nic_tx_page), .tx_length(nic_tx_length),
        .tx_done(nic_tx_done), .tx_carrier(nic_tx_carrier),
        .rx_enabled(nic_rx_enabled), .rx_room(nic_rx_room), .rx_page(nic_rx_page), .rx_start(nic_rx_start),
        .rx_stop(nic_rx_stop), .rx_frame(nic_rx_frame), .rx_frame_page(nic_rx_frame_page),
        .rx_length(nic_rx_length), .rx_destination(nic_rx_destination), .rx_busy(nic_rx_busy),
        .link_clk(ref_clk), .link_addr(nic_ram_addr), .link_we(nic_ram_we), .link_wdata(nic_ram_wdata),
        .link_rdata(nic_ram_rdata)
    );
    wire [7:0] ps2_rx_data [0:1];
    pico_peripherals #(.WB_HZ(100_000_000)) pico (
        .clk, .reset, .ref_clk, .pico_sck, .pico_cs_n, .pico_data, .boot_wait(),
        .uart_tx_valid(1'b0), .uart_rx_ready(1'b1), .uart_tx_data(8'h00), .uart_tx_ready(), .uart_rx_valid(),
        .uart_rx_data(), .ps2_enabled(2'b00), .ps2_tx_valid(2'b00), .ps2_rx_ready(2'b11), .ps2_tx_data(8'h00),
        .ps2_tx_done(), .ps2_tx_failed(), .ps2_rx_valid(), .ps2_rx_data,
        .rtc_write(1'b0), .rtc_set(1'b0), .rtc_current(64'h0), .rtc_seed(), .rtc_calendar(),
        .io_cyc(pico_cyc), .io_stb(stb), .io_we(we), .io_data_port(addr[2]), .io_sel(sel), .io_wdata(wdata[23:0]),
        .io_ack(pico_ack), .io_rdata(pico_rdata),
        .wlan_mac, .nic_tx_request, .nic_tx_page, .nic_tx_length, .nic_tx_done, .nic_tx_carrier,
        .nic_rx_enabled, .nic_rx_room, .nic_rx_busy, .nic_rx_page, .nic_rx_start, .nic_rx_stop,
        .nic_rx_frame, .nic_rx_frame_page, .nic_rx_length, .nic_rx_destination,
        .nic_ram_addr, .nic_ram_we, .nic_ram_wdata, .nic_ram_rdata
    );
endmodule
