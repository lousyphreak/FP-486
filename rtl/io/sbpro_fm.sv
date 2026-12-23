module sbpro_fm #(parameter int WB_HZ = 100_000_000) (
    input  wire clk, reset, opl_clk,
    input  wire cyc, stb, we,
    input  wire [3:0] sel,
    input  wire [31:0] wdata,
    output logic ack,
    output logic [31:0] rdata,
    output wire sample_valid,
    output wire signed [15:0] sample_pcm [1:0]
);
    import opl3_pkg::*;

    // ISA-speed cycles let legacy software wait for the timer by polling the
    // port. Back-to-back status reads take at least one microsecond each.
    localparam int IO_TICKS = (WB_HZ + 999_999) / 1_000_000;
    logic [$clog2(IO_TICKS + 1)-1:0] remaining;
    logic [35:0] write_packet;
    logic send_write = 1'b0;
    wire write_received;
    wire [1:0] timer_flags;
    wire [7:0] status = {|timer_flags, timer_flags, 5'b0};

    always_ff @(posedge clk) begin
        ack <= 1'b0;
        if (write_received)
            send_write <= 1'b0;
        if (reset)
            remaining <= '0;
        else if (cyc && stb) begin
            remaining <= $bits(remaining)'(IO_TICKS);
            if (we) begin
                write_packet <= {sel, wdata};
                send_write <= 1'b1;
            end
        end else if (remaining > 1)
            remaining <= remaining - 1'b1;
        else if (remaining == 1 && !send_write && !write_received) begin
            remaining <= '0;
            rdata <= {24'hffffff, status};
            ack <= 1'b1;
        end
    end

    wire [35:0] opl_packet;
    wire opl_request;
    logic [2:0] lane = '0;
    wire opl_ack = lane[2];
    xpm_cdc_handshake #(.WIDTH(36), .SRC_SYNC_FF(2), .DEST_SYNC_FF(2), .DEST_EXT_HSK(1)) writes (
        .src_clk(clk), .src_in(write_packet), .src_send(send_write), .src_rcv(write_received),
        .dest_clk(opl_clk), .dest_out(opl_packet), .dest_req(opl_request), .dest_ack(opl_ack)
    );

    wire opl_reset;
    reset_sync reset_crossing (.clk(opl_clk), .arst_n(!reset), .reset(opl_reset));
    wire [7:0] byte_data = opl_packet[8 * lane[1:0] +: 8];
    wire write_byte = opl_request && !opl_ack && opl_packet[32 + lane[1:0]];
    opl3_reg_wr_t reg_write;
    logic [8:0] index;
    wire is_new;
    always_ff @(posedge opl_clk) begin
        if (!opl_request)
            lane <= '0;
        else if (!opl_ack)
            lane <= lane + 1'b1;

        // In OPL2 mode both address ports select bank 0, except for NEW.
        if (opl_reset)
            index <= '0;
        else if (write_byte && !lane[0])
            index <= {lane[1] && (is_new || byte_data == 8'h05), byte_data};
    end
    assign reg_write = {write_byte && lane[0] && !opl_reset, index, byte_data};

    wire [7:0] opl_status;
    timers timer_registers (
        .clk(opl_clk), .reset(opl_reset), .opl3_reg_wr(reg_write), .status(opl_status), .irq_n()
    );
    synchronizer #(.DATA_WIDTH(2)) status_crossing (
        .clk, .in(opl_status[6:5]), .out(timer_flags)
    );

    logic sample_enable = 1'b0;
    logic [$clog2(SAMPLE_CLKS_X7)-1:0] sample_wait = '0;    // In sevenths of a clock
    always_ff @(posedge opl_clk) begin
        sample_enable <= sample_wait < 7;
        sample_wait <= sample_wait < 7 ? sample_wait + $bits(sample_wait)'(SAMPLE_CLKS_X7 - 7) : sample_wait - 3'd7;
    end
    channels synth (
        .clk(opl_clk), .reset(opl_reset), .clk_dac(clk), .opl3_reg_wr(reg_write),
        .sample_clk_en(sample_enable), .is_new, .sample_valid, .sample_l(sample_pcm[0]), .sample_r(sample_pcm[1])
    );
endmodule
