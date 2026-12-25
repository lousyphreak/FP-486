// The Voodoo's side towards the CPU: posts writes, answers reads, and has the
// registers that do not go through the FIFO: initialization, video timing,
// the DAC and the gamma table. Triangle registers at their second addresses
// (fbiInit3 bit 0, address bit 21) are put back in the usual order here.
module voodoo_host #(
    parameter int LINE_CLOCKS = 3175       // of a line of the vRetrace register
) (
    input  wire clk, reset,
    input  wire bus_valid, bus_we,
    input  wire [23:2] bus_addr,
    input  wire [3:0] bus_sel,
    input  wire [31:0] bus_wdata,
    output wire bus_ready,
    output logic host_rvalid,
    output logic [31:0] host_rdata,
    input  wire [31:0] init_enable,
    // Writes in order
    output logic push,
    output logic [23:2] push_addr,
    output logic [3:0] push_sel,
    output logic [31:0] push_data,
    input  wire room,
    input  wire [16:0] waiting,            // entries in the FIFO
    // Reads of the frame buffer and of registers that writes in the FIFO may
    // still change: the engine answers when it has done all of them
    output logic ask, ask_frame,
    output logic [21:2] ask_addr,
    input  wire answer,
    input  wire [31:0] answer_data,
    input  wire busy,                      // the engine or the core
    input  wire swapped,                   // a swapbufferCMD is through
    input  wire [1:0] displayed,           // buffer
    output logic buffers_reset,
    // Settings
    output logic triple, no_texture,
    output logic [9:0] origin,             // the row that is 0 when Y counts from the bottom
    output logic display_on,
    output logic [10:0] display_width, display_height,
    output logic gamma_we,
    output logic [5:0] gamma_addr,
    output logic [23:0] gamma_data,
    input  wire vblank
);
    logic second_order;                    // fbiInit3 bit 0
    logic [7:0] dac_read;

    // The bus has a long way behind it: everything starts from registers here.
    // `room` leaves space for the writes on their way.
    logic host_valid, host_we, reading;
    logic defaults;                        // the registers get their defaults
    logic [2:0] default_n;
    logic [23:2] host_addr;
    logic [3:0] host_sel;
    logic [31:0] host_wdata;
    assign bus_ready = bus_we ? room : !reading;
    always_ff @(posedge clk) begin
        host_valid <= bus_valid && bus_ready && !reset;
        {host_we, host_addr, host_sel, host_wdata} <= {bus_we, bus_addr, bus_sel, bus_wdata};
        if (bus_valid && bus_ready && !bus_we) reading <= 1'b1;
        else if (host_rvalid || (defaults && default_n == '1)) reading <= 1'b0;
        if (reset) reading <= 1'b1;        // until the defaults are there; `room` holds back writes for longer
    end

    // =============================================================== writes
    // The parameters' second order has R, dRdX, dRdY, G, ..., the usual one R, G, B, Z, ... first.
    function automatic logic [4:0] usual(input logic [4:0] n);
        logic [4:0] q;
        q = '0;
        for (int i = 0; i < 24; i++) if (n == 5'(i)) q = 5'(8 * (i % 3) + i / 3);
        return q;
    endfunction
    wire register = host_addr[23:22] == 0;
    wire [9:2] n = host_addr[9:2];
    wire remapped = register && second_order && host_addr[21] && !n[9] && !n[8] && n[6:5] != 0;      // 20h-7Fh, A0h-FFh
    wire [4:0] parameter_n = usual(5'(n[6:2] - 5'd8));
    // Those that are not posted
    wire init = n[9:2] >= 8'h80 && n[9:2] <= 8'h98;
    wire here = register && (init || n == 8'h00);
    wire write = host_valid && host_we;
    always_ff @(posedge clk) begin
        push <= write && !here;
        push_addr <= host_addr;
        if (remapped) push_addr[6:2] <= parameter_n + 5'd8;
        push_sel <= host_sel;
        push_data <= host_wdata;
        if (reset) push <= 1'b0;
    end

    // ====================================================== own registers
    // What the CPU reads back: 80h fbiInit4, 83h videoDimensions, 84h-87h
    // fbiInit0-3. After a reset the defaults are written.
    wire own_write = write && here && (n == 8'h83 || (init_enable[0] && (n == 8'h80 || n[9:4] == 6'h21)));
    logic [31:0] own_d;
    wire [31:0] own_q;
    always_comb begin
        own_d = host_wdata;
        case (n[4:2])
            3'd3: own_d[31:28] = '0;
            3'd5: {own_d[2], own_d[0]} = '0;
            3'd7: own_d[12:8] = '0;
            default: ;
        endcase
        if (defaults)
            case (default_n)
                3'd0: own_d = 32'h00000001;
                3'd4: own_d = 32'h00000410;
                3'd5: own_d = 32'h00201102;
                3'd6: own_d = 32'h80000040;
                3'd7: own_d = 32'h001e4000;
                default: own_d = '0;
            endcase
    end
    always_ff @(posedge clk) begin
        if (defaults) default_n <= default_n + 1'b1;
        if (default_n == '1) defaults <= 1'b0;
        if (reset) {defaults, default_n} <= {1'b1, 3'd0};
    end
    g3d_table #(.W(32), .DEPTH(8)) kept (.clk, .we(own_write || defaults), .wa(defaults ? default_n : n[4:2]), .d(own_d), .ra(rn[4:2]), .q(own_q));
    // The DAC is an ICS5342 as far as it can be told: Glide looks for its
    // PLL registers 1, 7 and Bh.
    logic [3:0] dac_index;
    logic dac_half;
    wire dac_write = write && here && n == 8'h8b;
    logic [9:0] height;
    always_ff @(posedge clk) begin
        buffers_reset <= 1'b0;
        gamma_we <= 1'b0;
        if (write && here)
            case (n)
                8'h83: begin
                    display_width <= 11'(host_wdata[9:0]) + 11'd1;
                    height <= host_wdata[25:16];
                end
                8'h84: if (init_enable[0]) {buffers_reset, display_on} <= host_wdata[1:0];
                8'h86: if (init_enable[0]) triple <= host_wdata[4];
                8'h87: if (init_enable[0]) {origin, no_texture, second_order} <= {host_wdata[31:22], host_wdata[6], host_wdata[0]};
                8'h8a: begin
                    gamma_we <= 1'b1;
                    gamma_addr <= host_wdata[29:24];
                    gamma_data <= host_wdata[29] ? 24'hffffff : host_wdata[23:0];
                end
                default: ;
            endcase
        if (dac_write)
            if (host_wdata[11]) begin
                dac_read <= 8'hff;
                if (host_wdata[10:8] == 3'd5)
                    case (dac_index)
                        4'h1: dac_read <= 8'h55;
                        4'h7: dac_read <= 8'h71;
                        4'hb: dac_read <= 8'h79;
                        default: ;
                    endcase
            end else if (host_wdata[10:8] == 3'd7) dac_index <= host_wdata[3:0];
        // Some modes are programmed with two more lines than they show
        display_height <= height == 10'd386 || height == 10'd402 || height == 10'd482 || height == 10'd602 ? 11'(height - 10'd2) : 11'(height);
        if (reset) begin
            {display_on, triple, no_texture, second_order, height, dac_index, dac_read} <= '0;
            display_width <= 11'd1;
            origin <= '0;
        end
    end

    // =============================================================== status
    logic [7:0] swaps;                     // swapbufferCMDs that wait
    logic vblank_q;
    logic [11:0] line;                     // lines to the next retrace, of 525
    logic [$clog2(LINE_CLOCKS)-1:0] line_clocks;
    logic busy_q, idle;
    logic [3:0] calm;
    wire register_q = push_addr[23:22] == 0;
    always_ff @(posedge clk) begin
        swaps <= swaps + 8'(push && register_q && push_addr[9:2] == 8'h4a) - 8'(swapped && swaps != 0);
        vblank_q <= vblank;
        line_clocks <= line_clocks == 0 ? $bits(line_clocks)'(LINE_CLOCKS - 1) : line_clocks - 1'b1;
        if (vblank && !vblank_q) line <= 12'd524;
        else if (line_clocks == 0 && line != 0) line <= line - 1'b1;
        // Work passes between units: what is idle for a moment may not be
        busy_q <= busy || push || waiting != 0;
        calm <= busy_q ? '0 : calm + 4'(calm != '1);
        idle <= calm == '1;
        if (reset) {swaps, line, line_clocks, calm, idle} <= '0;
    end

    // ================================================================ reads
    typedef enum logic [1:0] {SELECT, OWN, WAIT, DONE} state_t;
    state_t state;
    logic [9:2] rn;
    logic frame;
    logic [31:0] own;
    logic own_known;
    wire [15:0] free = 16'hffff - waiting[15:0];
    always_ff @(posedge clk) begin
        own_known <= 1'b1;
        case (rn)
            8'h00: own <= {1'b0, swaps > 8'd7 ? 3'd7 : swaps[2:0], free, displayed, {3{!idle || busy_q || push}}, !vblank_q, free < 16'd63 ? free[5:0] : 6'h3f};
            8'h81: own <= 32'(line);
            8'h80, 8'h83, 8'h84, 8'h85, 8'h86, 8'h87: own <= init_enable[2] && rn == 8'h86 ? 32'(dac_read) : own_q;
            // Nothing counts pixels
            8'h53, 8'h54, 8'h55, 8'h56, 8'h57: own <= '0;
            default: begin
                own <= 'x;
                own_known <= 1'b0;
            end
        endcase
        host_rvalid <= 1'b0;
        case (state)
            SELECT: if (host_valid && !host_we) begin
                rn <= host_addr[9:2];
                frame <= !register;
                ask_frame <= host_addr[23:22] == 2'b01;
                ask_addr <= host_addr[21:2];
                state <= OWN;
                if (host_addr[23]) begin           // texture memory cannot be read
                    rn <= 8'hff;
                    frame <= 1'b0;
                end
            end
            OWN: state <= DONE;
            DONE: if (own_known && !frame) begin
                host_rdata <= own;
                host_rvalid <= 1'b1;
                state <= SELECT;
            end else begin
                ask <= 1'b1;
                state <= WAIT;
            end
            WAIT: if (answer) begin
                ask <= 1'b0;
                host_rdata <= answer_data;
                host_rvalid <= 1'b1;
                state <= SELECT;
            end
        endcase
        if (reset) begin
            state <= SELECT;
            {ask, host_rvalid} <= '0;
        end
    end
endmodule
