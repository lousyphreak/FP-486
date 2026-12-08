module uart16550 #(
    parameter int WB_HZ = 100_000_000
) (
    input  wire        clk, reset, cyc, stb, we,
    input  wire        addr_high, baud_port,
    input  wire [3:0]  sel,
    input  wire [31:0] wdata,
    output logic       ack,
    output logic [31:0] rdata,
    input  wire        link_rx_valid, link_tx_ready,
    input  wire [7:0]  link_rx_data,
    output wire        link_rx_ready, link_tx_valid, irq,
    output wire [7:0]  link_tx_data
);
    wire access = cyc && stb && !reset;
    // COM1 registers are byte-wide. The lane supplies A1:A0 and the data byte.
    wire [1:0] lane = sel[0] ? 2'd0 : sel[1] ? 2'd1 : sel[2] ? 2'd2 : 2'd3;
    wire [2:0] reg_addr = {addr_high, lane};
    wire [7:0] reg_wdata = wdata[8 * lane +: 8];
    logic [7:0] reg_rdata;
    wire read_access = access && !we && |sel;
    wire read_reg = read_access && !baud_port;
    wire write_reg = access && we && |sel && !baud_port;

    logic [7:0] lcr, scratch;
    logic [4:0] mcr;
    logic [3:0] ier;
    logic [15:0] divisor;
    logic [1:0] fast_rate;
    wire write_baud = access && we && baud_port;
    logic fifo_enabled;
    logic [1:0] fifo_trigger;
    wire dlab = lcr[7];
    wire write_divisor = write_reg && dlab && (reg_addr == 0 || reg_addr == 1);
    wire [1:0] requested_rate = write_baud ? wdata[1:0] : 2'b00;
    wire change_rate = (write_baud || write_divisor) && requested_rate != fast_rate;
    wire write_fcr = write_reg && reg_addr == 2;
    wire fifo_mode_change = fifo_enabled != reg_wdata[0];
    wire rx_clear = change_rate || (write_fcr && (fifo_mode_change || reg_wdata[1]));
    wire tx_clear = change_rate || (write_fcr && (fifo_mode_change || reg_wdata[2]));
    wire read_lsr = read_reg && reg_addr == 5;
    wire read_msr = read_reg && reg_addr == 6;
    wire write_thr = write_reg && reg_addr == 0 && !dlab;

    // Fast mode selects the 16x sampling tick directly. Legacy mode
    // divides the emulated 1.8432 MHz reference with the PC divisor latch.
    localparam int BAUD_PHASE_BITS = $clog2(WB_HZ);
    typedef logic [BAUD_PHASE_BITS:0] phase_t;
    logic [BAUD_PHASE_BITS-1:0] baud_phase;
    phase_t tick_rate;
    always_comb
        case (fast_rate)
            2'd1: tick_rate = phase_t'(16_000_000);
            2'd2: tick_rate = phase_t'(32_000_000);
            2'd3: tick_rate = phase_t'(48_000_000);
            default: tick_rate = phase_t'(1_843_200);
        endcase
    wire phase_t next_phase = {1'b0, baud_phase} + tick_rate;
    wire crystal_tick = next_phase >= phase_t'(WB_HZ);
    logic [15:0] divisor_ticks;
    wire baud_tick = crystal_tick && (fast_rate != 0 || (divisor != 0 && divisor_ticks == 0));
    always_ff @(posedge clk) begin
        if (reset || change_rate) begin
            baud_phase <= '0;
            divisor_ticks <= '0;
        end else begin
            baud_phase <= crystal_tick ? BAUD_PHASE_BITS'(next_phase - phase_t'(WB_HZ))
                                       : BAUD_PHASE_BITS'(next_phase);
            if (write_divisor)
                divisor_ticks <= '0;
            else if (crystal_tick && fast_rate == 0 && divisor != 0)
                divisor_ticks <= baud_tick ? divisor - 1'b1 : divisor_ticks - 1'b1;
        end
    end

    localparam int FAST_FIFO_BYTES = 512;
    typedef logic [$clog2(FAST_FIFO_BYTES)-1:0] fifo_index_t;
    typedef logic [$clog2(FAST_FIFO_BYTES):0] fifo_count_t;
    logic [7:0] tx_fifo [0:FAST_FIFO_BYTES-1];
    logic [10:0] rx_fifo [0:FAST_FIFO_BYTES-1];
    fifo_index_t tx_head, tx_tail, rx_head, rx_tail;
    fifo_count_t tx_count, rx_count;
    wire fifo_count_t fifo_capacity = fifo_count_t'(!fifo_enabled ? 1 : fast_rate != 0 ? FAST_FIFO_BYTES : 16);
    wire tx_empty = tx_count == 0;
    wire rx_empty = rx_count == 0;
    wire rx_full = rx_count == fifo_capacity;
    wire serial_out, tx_take, tx_idle, loop_rx_valid;
    wire [7:0] loop_rx_byte, character_ticks;
    wire [2:0] loop_rx_errors;
    wire loopback = mcr[4];
    assign link_tx_valid = tx_take && !loopback;
    assign link_tx_data = tx_fifo[tx_head];
    logic [7:0] rx_ticks;
    assign link_rx_ready = !reset && !rx_clear && !loopback && baud_tick && rx_ticks == 0 && !rx_full;
    wire link_receive = link_rx_ready && link_rx_valid;
    wire rx_valid = loopback ? loop_rx_valid : link_receive;
    wire [7:0] rx_byte = loopback ? loop_rx_byte : link_rx_data;
    wire [2:0] rx_errors = loopback ? loop_rx_errors : 3'b000;
    always_ff @(posedge clk)
        if (reset || rx_clear || loopback)
            rx_ticks <= 0;
        else if (link_receive)
            rx_ticks <= character_ticks - 1'b1;
        else if (baud_tick && rx_ticks != 0)
            rx_ticks <= rx_ticks - 1'b1;

    uart16550_line serial_line (
        .clk, .reset(reset || change_rate), .baud_tick, .line_control(lcr[6:0]),
        .serial_in(loopback ? serial_out : 1'b1), .serial_out,
        .tx_valid(!tx_empty && !tx_clear && (loopback || link_tx_ready)), .tx_data(link_tx_data), .tx_take, .tx_idle,
        .rx_valid(loop_rx_valid), .rx_data(loop_rx_byte), .rx_errors(loop_rx_errors), .character_ticks
    );

    wire tx_push = write_thr && (tx_count != fifo_capacity || tx_take);
    wire rx_pop = read_reg && reg_addr == 0 && !dlab && !rx_empty;
    wire rx_push = rx_valid && (!rx_full || rx_pop || !fifo_enabled);
    wire rx_replace = rx_valid && rx_full && !rx_pop && !fifo_enabled;
    wire fifo_index_t rx_slot = rx_replace ? rx_head : rx_tail;
    logic rx_head_status_read;
    wire [2:0] head_errors = rx_empty || rx_head_status_read ? 3'b000 : rx_fifo[rx_head][10:8];
    fifo_count_t rx_error_count;
    wire enqueue_error = rx_push && |rx_errors;
    wire retire_error = (rx_pop || read_lsr || rx_replace) && |head_errors;
    logic rx_overrun;
    always_ff @(posedge clk) begin
        if (reset || tx_clear) begin
            tx_count <= '0;
            tx_head <= '0;
            tx_tail <= '0;
        end else begin
            tx_count <= tx_count + fifo_count_t'(tx_push) - fifo_count_t'(tx_take);
            if (tx_push) begin
                tx_fifo[tx_tail] <= reg_wdata;
                tx_tail <= tx_tail + 1'b1;
            end
            if (tx_take)
                tx_head <= tx_head + 1'b1;
        end

        if (reset || rx_clear) begin
            rx_count <= '0;
            rx_head <= '0;
            rx_tail <= '0;
            rx_head_status_read <= 1'b0;
            rx_error_count <= '0;
            rx_overrun <= 1'b0;
        end else begin
            rx_count <= rx_count + fifo_count_t'(rx_push && !rx_replace) - fifo_count_t'(rx_pop);
            rx_error_count <= rx_error_count + fifo_count_t'(enqueue_error) - fifo_count_t'(retire_error);
            if (rx_pop)
                rx_head <= rx_head + 1'b1;
            if (rx_pop || rx_replace)
                rx_head_status_read <= 1'b0;
            else if (read_lsr && !rx_empty)
                rx_head_status_read <= 1'b1;
            if (rx_push) begin
                rx_fifo[rx_slot] <= {rx_errors, rx_byte};
                if (!rx_replace)
                    rx_tail <= rx_tail + 1'b1;
            end
            if (read_lsr)
                rx_overrun <= 1'b0;
            if (rx_valid && rx_full && !rx_pop)
                rx_overrun <= 1'b1;
        end
    end

    wire [9:0] timeout_limit = {character_ticks, 2'b00};
    logic [9:0] idle_ticks;
    always_ff @(posedge clk) begin
        if (reset || rx_clear || rx_empty || rx_pop || rx_push)
            idle_ticks <= '0;
        else if (baud_tick && idle_ticks < timeout_limit)
            idle_ticks <= idle_ticks + 1'b1;
    end

    logic [4:0] rx_threshold;
    always_comb begin
        case (fifo_trigger)
            2'd0: rx_threshold = 5'd1;
            2'd1: rx_threshold = 5'd4;
            2'd2: rx_threshold = 5'd8;
            2'd3: rx_threshold = 5'd14;
        endcase
    end

    localparam logic [3:0] CONNECTED_MODEM = 4'b1011; // DCD, RI, DSR, CTS
    wire [3:0] modem_inputs = loopback ? {mcr[3], mcr[2], mcr[0], mcr[1]} : CONNECTED_MODEM;
    logic [3:0] last_modem_inputs, modem_delta;
    wire [3:0] modem_change = (modem_inputs ^ last_modem_inputs) & 4'b1011 |
                              {1'b0, last_modem_inputs[2] && !modem_inputs[2], 2'b00};

    wire fifo_error = fifo_enabled && rx_error_count != 0;
    wire [7:0] lsr = {fifo_error, tx_idle && tx_empty, tx_empty, head_errors, rx_overrun, !rx_empty};
    logic thre_pending;
    logic [3:0] interrupt_id;
    always_comb begin
        if (ier[2] && (rx_overrun || |head_errors))
            interrupt_id = 4'h6;
        else if (ier[0] && rx_count >= (fifo_enabled ? fifo_count_t'(rx_threshold) : fifo_count_t'(1)))
            interrupt_id = 4'h4;
        else if (ier[0] && fifo_enabled && !rx_empty && idle_ticks >= timeout_limit)
            interrupt_id = 4'hc;
        else if (ier[1] && thre_pending)
            interrupt_id = 4'h2;
        else if (ier[3] && |modem_delta)
            interrupt_id = 4'h0;
        else
            interrupt_id = 4'h1;
    end
    // On a PC serial adapter, OUT2 enables the request to the PIC.
    assign irq = mcr[3] && !interrupt_id[0];

    always_ff @(posedge clk) begin
        if (reset) begin
            thre_pending <= 1'b1;
            last_modem_inputs <= CONNECTED_MODEM;
            modem_delta <= '0;
        end else begin
            if (tx_clear || (tx_take && tx_count == 1 && !tx_push) ||
                (write_reg && reg_addr == 1 && !dlab && reg_wdata[1] && !ier[1] && tx_empty))
                thre_pending <= 1'b1;
            else if (write_thr || (read_reg && reg_addr == 2 && interrupt_id == 4'h2))
                thre_pending <= 1'b0;
            last_modem_inputs <= modem_inputs;
            modem_delta <= (read_msr ? 4'b0 : modem_delta) | modem_change;
        end
    end

    always_comb begin
        case (reg_addr)
            3'd0: reg_rdata = dlab ? divisor[7:0] : rx_empty ? 8'b0 : rx_fifo[rx_head][7:0];
            3'd1: reg_rdata = dlab ? divisor[15:8] : {4'b0, ier};
            3'd2: reg_rdata = {{2{fifo_enabled}}, 2'b00, interrupt_id};
            3'd3: reg_rdata = lcr;
            3'd4: reg_rdata = {3'b0, mcr};
            3'd5: reg_rdata = lsr;
            3'd6: reg_rdata = {modem_inputs, modem_delta};
            3'd7: reg_rdata = scratch;
        endcase
    end

    always_ff @(posedge clk) begin
        ack <= access;
        if (read_access) begin
            // Sample before the read pops a byte or clears a status bit.
            rdata <= 32'hffff_ffff;
            rdata[8 * lane +: 8] <= baud_port ? {6'b0, fast_rate} : reg_rdata;
        end
        if (reset)
            fast_rate <= '0;
        else if (write_baud || write_divisor)
            fast_rate <= requested_rate;
        if (reset) begin
            lcr <= '0;
            mcr <= '0;
            ier <= '0;
            scratch <= '0;
            divisor <= '0;
            fifo_enabled <= 1'b0;
            fifo_trigger <= '0;
        end else if (write_reg) begin
            case (reg_addr)
                3'd0: if (dlab) divisor[7:0] <= reg_wdata;
                3'd1: if (dlab) divisor[15:8] <= reg_wdata;
                      else ier <= reg_wdata[3:0];
                3'd2: begin
                    fifo_enabled <= reg_wdata[0];
                    fifo_trigger <= reg_wdata[7:6];
                end
                3'd3: lcr <= reg_wdata;
                3'd4: mcr <= reg_wdata[4:0];
                3'd7: scratch <= reg_wdata;
                default: begin end
            endcase
        end
    end
endmodule
