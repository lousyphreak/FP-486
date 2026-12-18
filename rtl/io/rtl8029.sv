// Realtek RTL8029AS, the PCI NE2000: a DP8390 core with 32 KB of buffer RAM
// at 4000h-BFFFh and the station address PROM below it, in a 32-byte I/O
// block (pci_config places it). Frames leave and arrive through the Pico
// link, whose WLAN station is the network (pico_peripherals): the link reads
// a transmitted frame from the buffer RAM and writes a received one into the
// ring itself, through the RAM's second port in its own clock.
//
// Block layout, as on the card:
//   00h-0Fh  the 8390 registers in the page CR selects (0-3, page 3 the
//            RTL8029's own: 9346CR with a read-only 93C46, CONFIG0-3, IDs)
//   10h-17h  remote DMA data port: 8, 16 (DCR.WTS) or 32 bits per access
//   18h-1Fh  reset port: a read resets the 8390's interrupt status
//
// Behaviour follows 86Box's and QEMU's NE2000 models, which the RTL8029
// drivers for DOS and Windows run against. Received frames shorter than 60
// bytes are padded to 60, as a wire would deliver them, and carry no CRC.
// The link takes no frame that would not fit: the ring never overflows,
// so OVW, the tally counters and loopback stay idle (loopback transmits
// complete without data). With the WLAN down a transmit completes with
// carrier lost (TSR.CRS) and the frame goes nowhere.
module rtl8029 (
    input  wire         clk, reset,
    input  wire         cyc, stb, we,
    input  wire [4:2]   addr,
    input  wire [3:0]   sel,
    input  wire [31:0]  wdata,
    output logic        ack = 1'b0,
    output logic [31:0] rdata,
    output logic        irq = 1'b0,
    // The station address for the PROM and the EEPROM, first octet in 47:40.
    input  wire [47:0]  station,
    // A frame of tx_length bytes waits at tx_page (a page of the buffer RAM:
    // NIC page minus 40h) until tx_done; tx_carrier with it says whether the
    // WLAN took it.
    output logic        tx_request = 1'b0,
    output logic [6:0]  tx_page,
    output logic [10:0] tx_length,
    input  wire         tx_done, tx_carrier,
    // The receive ring: rx_enabled while the 8390 receives into a sane
    // ring, rx_room while that ring also has room for two full frames
    // (one may be on its way). The link writes a frame, with four header
    // bytes ahead of it, at rx_page and then reports it with rx_frame;
    // rx_busy holds until the 8390 has taken or dropped it.
    output logic        rx_enabled = 1'b0, rx_room = 1'b0,
    output wire  [7:0]  rx_page, rx_start, rx_stop,
    input  wire         rx_frame,
    input  wire [7:0]   rx_frame_page,
    input  wire [10:0]  rx_length,
    input  wire [47:0]  rx_destination,
    output wire         rx_busy,
    // The link's port into the buffer RAM: byte addresses from 4000h.
    input  wire         link_clk,
    input  wire [14:0]  link_addr,
    input  wire         link_we,
    input  wire [7:0]   link_wdata,
    output wire [7:0]   link_rdata
);
    // ---- Buffer RAM: four byte banks, so a word or dword at any address is
    // one access.
    logic [12:0] a_addr [4];
    logic [3:0]  a_we;
    logic [7:0]  a_wdata [4], a_rdata [4], b_rdata [4];
    logic [1:0]  b_bank = '0;
    always_ff @(posedge link_clk)
        b_bank <= link_addr[1:0];
    assign link_rdata = b_rdata[b_bank];
    for (genvar b = 0; b < 4; b++) begin : bank
        rtl8029_bank bank_ram (
            .a_clk(clk), .a_we(a_we[b]), .a_addr(a_addr[b]), .a_wdata(a_wdata[b]), .a_rdata(a_rdata[b]),
            .b_clk(link_clk), .b_we(link_we && link_addr[1:0] == 2'(b)), .b_addr(link_addr[14:2]),
            .b_wdata(link_wdata), .b_rdata(b_rdata[b])
        );
    end

    // ---- 8390 registers.
    logic       stp, sta, txp;
    logic [2:0] rd;
    logic [1:0] ps;
    logic [7:0] isr, imr, dcr, tcr, rcr, tsr, rsr;
    logic [7:0] pstart, pstop, bnry, tpsr, curr, rnpp, lnpp;
    logic [15:0] tbcr, rsar, rbcr, clda, addr_count;
    logic [7:0] par [6], mar [8];
    logic [7:0] eecr, config2, config3;

    // RTL8029AS CR (section 5.1.2.1). STA is readback only. A TXP-only
    // command (04h, used by OS/2 PCIND) must keep reception enabled.
    wire started = !stp;
    // The 93C46 sees CS, SK and DI while 9346CR selects programming mode.
    logic ee_sk, ee_do, ee_reading;
    logic [3:0] ee_count;
    logic [6:0] ee_command;
    logic [15:0] ee_shift;

    function automatic logic [7:0] prom_byte(input logic [4:0] i, input logic [47:0] mac);
        // QEMU's layout: the six octets, then 57h 57h at 14-15, each byte
        // doubled for word-mode drivers.
        logic [3:0] k = i[4:1];
        if (k < 6) return mac[47 - 8*k -: 8];
        return k >= 14 ? 8'h57 : 8'h00;
    endfunction

    function automatic logic [7:0] eeprom_byte(input logic [6:0] i, input logic [47:0] mac);
        // 86Box's RTL8029AS contents: CONFIG bytes, the station address,
        // and the PCI IDs at 76h-7Fh.
        if (i >= 2 && i < 8) return mac[47 - 8*(i - 2) -: 8];
        case (i)
            7'h76, 7'h7a, 7'h7e: return 8'h29;
            7'h77, 7'h7b, 7'h7f: return 8'h80;
            7'h78, 7'h7c: return 8'hec;
            7'h79, 7'h7d: return 8'h10;
            default: return 8'h00;
        endcase
    endfunction

    // Ring arithmetic as the 8390 sees it: free pages between CURR and BNRY.
    wire ring_sane = pstart >= 8'h40 && pstop <= 8'hc0 && pstart < pstop &&
                     curr >= pstart && curr < pstop && bnry >= pstart && bnry < pstop;
    wire [7:0] ring_free = curr < bnry ? bnry - curr : (pstop - pstart) - (curr - bnry);
    always_ff @(posedge clk) begin
        rx_enabled <= started && dcr[3] && tcr[2:1] == 0 && ring_sane;
        rx_room <= started && dcr[3] && tcr[2:1] == 0 && ring_sane && ring_free >= 8'd13;
        irq <= |(isr[6:0] & imr[6:0]);
    end
    assign rx_page = curr;
    assign rx_start = pstart;
    assign rx_stop = pstop;

    function automatic logic [7:0] read_register(input logic [3:0] r);
        if (r == 0) return {ps, rd, txp, sta, stp};
        case (ps)
            2'd0: case (r)
                4'h1: return clda[7:0];
                4'h2: return clda[15:8];
                4'h3: return bnry;
                4'h4: return tsr;
                4'h7: return isr;
                4'h8: return rsar[7:0];
                4'h9: return rsar[15:8];
                4'ha: return 8'h50;
                4'hb: return 8'h43;
                4'hc: return rsr;
                default: return 8'h00;
            endcase
            2'd1: case (r)
                4'h1, 4'h2, 4'h3, 4'h4, 4'h5, 4'h6: return par[r - 1];
                4'h7: return curr;
                default: return mar[r[2:0]];
            endcase
            2'd2: case (r)
                4'h1: return pstart;
                4'h2: return pstop;
                4'h3: return rnpp;
                4'h4: return tpsr;
                4'h5: return lnpp;
                4'h6: return addr_count[15:8];
                4'h7: return addr_count[7:0];
                4'hc: return {2'b0, rcr[5:0]};
                4'hd: return {3'b0, tcr[4:0]};
                4'he: return {1'b0, dcr[6:0]};
                4'hf: return {1'b0, imr[6:0]};
                default: return 8'hff;
            endcase
            default: case (r)
                4'h1: return {eecr[7:1], ee_do};
                4'h5: return config2 & 8'he0;
                4'h6: return config3 & 8'h46;
                4'h9, 4'ha, 4'hc: return 8'hff;
                4'he: return 8'h29;
                4'hf: return 8'h80;
                default: return 8'h00;
            endcase
        endcase
    endfunction

    // ---- The I/O request, held until served.
    logic req_valid = 1'b0, req_we;
    logic [4:2] req_addr;
    logic [3:0] req_sel, lanes;
    logic [31:0] req_wdata;
    // The lowest lane still to do, and the bytes of a data port access.
    wire [1:0] lane = lanes[0] ? 2'd0 : lanes[1] ? 2'd1 : lanes[2] ? 2'd2 : 2'd3;
    wire [1:0] first_lane = req_sel[0] ? 2'd0 : req_sel[1] ? 2'd1 : req_sel[2] ? 2'd2 : 2'd3;
    wire [2:0] width = 3'(req_sel[0]) + 3'(req_sel[1]) + 3'(req_sel[2]) + 3'(req_sel[3]);
    // 86Box: dword accesses move four bytes, the others the DCR word size.
    wire [2:0] step = width == 4 ? 3'd4 : dcr[0] ? 3'd2 : 3'd1;
    wire [7:0] lane_wdata = req_wdata[8*lane +: 8];

    function automatic logic in_ram(input logic [15:0] a);
        return a >= 16'h4000 && a < 16'hc000;
    endfunction
    function automatic logic [12:0] ram_word(input logic [15:0] a);
        logic [15:0] offset = a - 16'h4000;
        return offset[14:2];
    endfunction

    // ---- Receive: a frame the link wrote at rx_frame_page.
    logic commit = 1'b0;
    logic [7:0] commit_page;
    logic [10:0] commit_length;
    logic [47:0] commit_dest;
    logic [31:0] crc;
    logic [2:0] crc_count;
    logic [7:0] next_page;

    typedef enum logic [2:0] {IDLE, REGISTER, DATA_READ, DATA_DONE, SEND_READ, SEND_DONE,
                              FILTER, HASH} state_t;
    state_t state = IDLE;
    logic send_packet = 1'b0;
    // A clock more, until rx_room has seen the new CURR.
    logic settle = 1'b0;
    always_ff @(posedge clk)
        settle <= state == FILTER || state == HASH;
    assign rx_busy = rx_frame || commit || state == FILTER || state == HASH || settle;

    function automatic logic [31:0] crc_byte(input logic [31:0] crc_in, input logic [7:0] data);
        // The 8390 multicast hash: big-endian CRC-32, bits in wire order.
        logic [31:0] c = crc_in;
        for (int j = 0; j < 8; j++) begin
            logic carry = c[31] ^ data[j];
            c = {c[30:0], 1'b0};
            if (carry) c = c ^ 32'h04c11db7;
        end
        return c;
    endfunction

    wire [10:0] padded = commit_length < 11'd60 ? 11'd60 : commit_length;
    wire [15:0] total = 16'(padded) + 16'd4;
    wire [7:0]  pages = 8'((16'(padded) + 16'd8 + 16'd255) >> 8);
    wire [8:0]  pages_end = 9'(commit_page) + 9'(pages);
    wire [7:0]  wrapped = pages_end >= 9'(pstop) ? 8'(pages_end - 9'(pstop) + 9'(pstart)) : 8'(pages_end);
    wire        multicast = commit_dest[40];
    wire        broadcast = &commit_dest;
    wire        unicast = commit_dest == {par[0], par[1], par[2], par[3], par[4], par[5]};
    wire [5:0]  hash = crc[31:26];
    // The 8390 stores frames only while it receives into its ring.
    wire filter_open = started && dcr[3] && tcr[2:1] == 0 && !rcr[5] && commit_page == curr &&
                       commit_length >= 11'd14;
    wire needs_hash = !rcr[4] && multicast && !broadcast;
    wire receive = (state == FILTER && filter_open && !needs_hash &&
                    (rcr[4] || (broadcast ? rcr[2] : unicast))) ||
                   (state == HASH && crc_count == 6 && mar[hash[5:3]][hash[2:0]]);

    // A data port write lands byte j of the access at rsar + j.
    wire data_write = state == IDLE && !commit && !send_packet && req_valid && req_addr[4:3] == 2'b10 &&
                      req_we && |req_sel && (width == 1 || width == 4 || dcr[0]);

    always_comb begin
        for (int b = 0; b < 4; b++) begin
            automatic logic [1:0] j = 2'(b) - rsar[1:0];
            automatic logic [1:0] l = first_lane + j;
            automatic logic [15:0] at = rsar + 16'(j);
            a_addr[b] = ram_word(at);
            a_wdata[b] = req_wdata[8*l +: 8];
            a_we[b] = data_write && 3'(j) < width && in_ram(at);
        end
        if (state == SEND_READ)
            for (int b = 0; b < 4; b++)
                a_addr[b] = ram_word({bnry, 8'h00});
        if (state == FILTER || state == HASH) begin
            for (int b = 0; b < 4; b++)
                a_addr[b] = ram_word({commit_page, 8'h00});
            a_wdata[0] = 8'h01 | (multicast ? 8'h20 : 8'h00);
            a_wdata[1] = next_page;
            a_wdata[2] = total[7:0];
            a_wdata[3] = total[15:8];
            a_we = {4{receive}};
        end
    end

    always_ff @(posedge clk) begin
        ack <= 1'b0;
        if (cyc && stb) begin
            req_valid <= 1'b1;
            req_we <= we;
            req_addr <= addr;
            req_sel <= sel;
            lanes <= sel;
            req_wdata <= wdata;
        end
        if (rx_frame) begin
            commit <= 1'b1;
            commit_page <= rx_frame_page;
            commit_length <= rx_length;
            commit_dest <= rx_destination;
        end
        if (tx_done && tx_request) begin
            tx_request <= 1'b0;
            txp <= 1'b0;
            tsr <= tx_carrier ? 8'h01 : 8'h11;
            isr[1] <= 1'b1;
        end
        if (receive) begin
            curr <= next_page;
            rsr <= 8'h01 | (multicast ? 8'h20 : 8'h00);
            isr[0] <= 1'b1;
        end

        if (reset) begin
            state <= IDLE;
            req_valid <= 1'b0;
            commit <= 1'b0;
            send_packet <= 1'b0;
            tx_request <= 1'b0;
            {ps, rd, txp, sta, stp} <= 8'h21;
            isr <= 8'h80;
            imr <= '0;
            dcr <= 8'h04;
            tcr <= '0;
            rcr <= '0;
            tsr <= '0;
            rsr <= '0;
            {pstart, pstop, bnry, tpsr, curr, rnpp, lnpp} <= '0;
            {tbcr, rsar, rbcr, clda, addr_count} <= '0;
            for (int i = 0; i < 6; i++) par[i] <= '0;
            for (int i = 0; i < 8; i++) mar[i] <= '0;
            eecr <= '0;
            config2 <= 8'h40;
            config3 <= 8'h40;
            ee_sk <= 1'b0;
            ee_do <= 1'b0;
            ee_reading <= 1'b0;
            ee_count <= '0;
        end else case (state)
            IDLE:
                if (commit) begin
                    commit <= 1'b0;
                    state <= FILTER;
                    crc <= '1;
                    crc_count <= '0;
                    next_page <= wrapped;
                end else if (send_packet) begin
                    send_packet <= 1'b0;
                    state <= SEND_READ;
                end else if (req_valid) begin
                    req_valid <= 1'b0;
                    rdata <= '0;
                    if (!req_addr[4] && |req_sel)
                        state <= REGISTER;
                    else if (req_addr[4:3] == 2'b10 && !req_we && |req_sel)
                        state <= DATA_READ;
                    else
                        ack <= 1'b1;
                    // The reset port: a read resets the interrupt status.
                    if (req_addr[4:3] == 2'b11 && !req_we)
                        isr <= 8'h80;
                    // A remote DMA write; 86Box drops wide writes in byte mode.
                    if (data_write)
                        advance();
                end
            REGISTER: begin
                lanes[lane] <= 1'b0;
                if (lanes == (4'b0001 << lane)) begin
                    state <= IDLE;
                    ack <= 1'b1;
                end
                rdata[8*lane +: 8] <= read_register({req_addr[3:2], lane});
                if (req_we)
                    write_register({req_addr[3:2], lane}, lane_wdata);
            end
            DATA_READ:
                state <= DATA_DONE;
            DATA_DONE: begin
                for (int j = 0; j < 4; j++) begin
                    automatic logic [1:0] l = first_lane + 2'(j);
                    automatic logic [15:0] at = rsar + 16'(j);
                    automatic logic [7:0] value = in_ram(at) ? a_rdata[at[1:0]] :
                                        at < 16'h20 ? prom_byte(at[4:0], station) : 8'hff;
                    if (3'(j) < width)
                        rdata[8*l +: 8] <= value;
                end
                ack <= 1'b1;
                state <= IDLE;
                advance();
            end
            SEND_READ:
                state <= SEND_DONE;
            SEND_DONE: begin
                // Send packet: remote DMA reads the frame at BNRY, header first.
                rbcr <= {a_rdata[3], a_rdata[2]};
                state <= IDLE;
            end
            FILTER:
                state <= filter_open && needs_hash && rcr[3] ? HASH : IDLE;
            HASH:
                if (crc_count != 6) begin
                    crc <= crc_byte(crc, commit_dest[47 - 8*crc_count -: 8]);
                    crc_count <= crc_count + 1'b1;
                end else
                    state <= IDLE;
            default: state <= IDLE;
        endcase
    end

    // The remote DMA address and count after one data port access.
    task automatic advance();
        logic [15:0] next = rsar + 16'(step);
        rsar <= next == {pstop, 8'h00} ? {pstart, 8'h00} : next;
        if (rbcr <= 16'(step)) begin
            rbcr <= '0;
            isr[6] <= 1'b1;
        end else
            rbcr <= rbcr - 16'(step);
    endtask

    task automatic write_register(input logic [3:0] r, input logic [7:0] v);
        if (r == 0) begin
            logic [7:0] c = v[5:3] == 0 ? v | 8'h20 : v;
            stp <= c[0];
            if (c[0])
                isr[7] <= 1'b1;
            if (c[1] && !sta)
                isr[7] <= 1'b0;
            sta <= c[1];
            rd <= c[5:3];
            ps <= c[7:6];
            if (c[5:3] == 3'd3) begin
                rsar <= {bnry, 8'h00};
                send_packet <= 1'b1;
            end
            if (!c[0] && (c[5:3] == 3'd1 || c[5:3] == 3'd2) && rbcr == 0)
                isr[6] <= 1'b1;
            // A frame the link cannot carry completes unsent, as does a
            // zero-length one unless stopped (86Box's Solaris probe).
            if (c[2] && !tx_request && (tbcr != 0 || !c[0])) begin
                if (tcr[2:1] != 0 || tbcr == 0 || tbcr > 16'd1514) begin
                    tsr <= 8'h01;
                    isr[1] <= 1'b1;
                end else begin
                    txp <= 1'b1;
                    tx_request <= 1'b1;
                    tx_page <= 7'(tpsr - 8'h40);
                    tx_length <= tbcr[10:0];
                end
            end
        end else case (ps)
            2'd0: case (r)
                4'h1: pstart <= v;
                4'h2: pstop <= v;
                4'h3: bnry <= v;
                4'h4: tpsr <= v;
                4'h5: tbcr[7:0] <= v;
                4'h6: tbcr[15:8] <= v;
                4'h7: isr[6:0] <= isr[6:0] & ~v[6:0];
                4'h8: rsar[7:0] <= v;
                4'h9: rsar[15:8] <= v;
                4'ha: rbcr[7:0] <= v;
                4'hb: rbcr[15:8] <= v;
                4'hc: rcr <= v;
                4'hd: tcr <= v;
                4'he: dcr <= v;
                4'hf: imr <= v;
                default: ;
            endcase
            2'd1: case (r)
                4'h1, 4'h2, 4'h3, 4'h4, 4'h5, 4'h6: par[r - 1] <= v;
                4'h7: curr <= v;
                default: mar[r[2:0]] <= v;
            endcase
            2'd2: case (r)
                4'h1: clda[7:0] <= v;
                4'h2: clda[15:8] <= v;
                4'h3: rnpp <= v;
                4'h5: lnpp <= v;
                4'h6: addr_count[15:8] <= v;
                4'h7: addr_count[7:0] <= v;
                default: ;
            endcase
            default: case (r)
                4'h1: begin
                    eecr <= v[7:6] == 2'b01 ? 8'h00 : {v[7:1], 1'b0};
                    eeprom(v);
                end
                4'h5: if (eecr[7:6] == 2'b11) config2 <= v & 8'he0;
                4'h6: if (eecr[7:6] == 2'b11) config3 <= v & 8'h46;
                default: ;
            endcase
        endcase
    endtask

    // A read-only 93C46 in 16-bit organisation: READ (start bit, 10, six
    // address bits) answers with a dummy 0 and the word, MSB first.
    task automatic eeprom(input logic [7:0] v);
        logic cs = v[7:6] == 2'b10 && v[3], sk = v[2], di = v[1];
        ee_sk <= sk;
        if (!cs) begin
            ee_reading <= 1'b0;
            ee_count <= '0;
        end else if (sk && !ee_sk) begin
            if (ee_reading) begin
                ee_do <= ee_shift[15];
                ee_shift <= {ee_shift[14:0], 1'b0};
            end else if (ee_count == 0) begin
                if (di)
                    ee_count <= 4'd1;
            end else if (ee_count < 4'd9) begin
                logic [7:0] command = {ee_command[6:0], di};
                ee_command <= command[6:0];
                ee_count <= ee_count + 1'b1;
                if (ee_count == 4'd8 && command[7:6] == 2'b10) begin
                    ee_reading <= 1'b1;
                    ee_do <= 1'b0;
                    ee_shift <= {eeprom_byte({command[5:0], 1'b1}, station),
                                 eeprom_byte({command[5:0], 1'b0}, station)};
                end
            end
        end
    endtask
endmodule

// One byte bank of the buffer RAM, a true dual-port block RAM.
module rtl8029_bank (
    input  wire        a_clk, a_we,
    input  wire [12:0] a_addr,
    input  wire [7:0]  a_wdata,
    output logic [7:0] a_rdata,
    input  wire        b_clk, b_we,
    input  wire [12:0] b_addr,
    input  wire [7:0]  b_wdata,
    output logic [7:0] b_rdata
);
    // Vivado's true dual-port template: both ports write the one array.
    /* verilator lint_off MULTIDRIVEN */
    (* ram_style = "block" *) logic [7:0] ram [0:8191];
    /* verilator lint_on MULTIDRIVEN */
    always_ff @(posedge a_clk) begin
        if (a_we)
            ram[a_addr] <= a_wdata;
        a_rdata <= ram[a_addr];
    end
    always_ff @(posedge b_clk) begin
        if (b_we)
            ram[b_addr] <= b_wdata;
        b_rdata <= ram[b_addr];
    end
endmodule
