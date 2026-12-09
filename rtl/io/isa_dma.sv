// Both AT DMA controllers: the byte controller with channels 0-3 at 00h-0Fh
// and the word controller with channels 4-7 at C0h-DEh (even ports), and the
// page registers at 81h-83h, 87h, 89h-8Bh and 8Fh.
//
// Memory moves in 16-byte lines through one shared line port. Each
// controller keeps one line buffer: a transfer from memory is served from the
// buffered line, and a transfer to memory is merged into it under a byte
// mask. Only a line change, a write back or a fetch takes the memory port, so
// the CPU is held and snooped once per line instead of once per transfer.
//
// A dirty line is written back when a transfer leaves it, at terminal count,
// on a register write that changes the owning channel, when a program reads
// that channel's address or count or the status register, and after
// IDLE_FLUSH_US without a new byte. A register write that changes the owning
// channel also drops a fetched line, so newly programmed transfers see memory
// as it is. Memory changed by others inside a fetched line is seen only after
// the next fetch.
//
// Devices raise dreq and receive a one-clock dack per transfer unit, with
// read_data valid in that clock and write_data sampled in it. A device drops
// dreq on its dack; dreq is ignored for a few clocks after each dack, so a
// request that falls a clock late does not start another transfer. At most
// one dack is high in any clock.
module isa_dma #(
    parameter int WB_HZ = 100_000_000,
    parameter int IDLE_FLUSH_US = 4
) (
    input  wire          clk, reset, cyc, stb, we,
    input  wire  [7:2]   addr,
    input  wire  [3:0]   sel,
    input  wire  [31:0]  wdata,
    output logic         ack = 1'b0,
    output logic [31:0]  rdata,
    input  wire  [7:0]   dreq,
    output wire  [7:0]   dack, terminal,
    // A byte in [7:0] for channels 0-3, a word for channels 5-7.
    output wire  [15:0]  read_data,
    input  wire  [15:0]  write_data,
    // Line port to wb_ram_arbiter: held from mem_req until mem_ack.
    output logic         mem_req = 1'b0,
    output wire          mem_we,
    output wire  [23:4]  mem_addr,
    output wire  [127:0] mem_wdata,
    output wire  [15:0]  mem_sel,
    input  wire          mem_ack,
    input  wire  [127:0] mem_rdata
);
    localparam int IDLE_FLUSH_CLOCKS = WB_HZ / 1_000_000 * IDLE_FLUSH_US;

    // I/O cycles carry up to four bytes. Each selected byte is handled as its
    // own register access, lowest port first, as an 8-bit ISA bus would.
    logic pending = 1'b0;
    logic [3:0] lanes = '0;
    logic io_we;
    logic [7:2] io_addr;
    logic [31:0] io_wdata;
    wire [1:0] merging, flush_pending;
    wire [1:0] lane = lanes[0] ? 2'd0 : lanes[1] ? 2'd1 : lanes[2] ? 2'd2 : 2'd3;
    wire [7:0] port = {io_addr, lane};
    wire step = lanes != 0 && merging == 0;
    wire [7:0] byte_out = io_wdata[8 * lane +: 8];

    wire primary_port = port[7:4] == 4'h0;
    wire secondary_port = port[7:5] == 3'b110 && !port[0];
    wire page_port = port[7:4] == 4'h8 && (port[2:0] == 3'd7 || (port[2] == 1'b0 && port[1:0] != 2'd0));
    // 87h/8Fh, 83h/8Bh, 81h/89h and 82h/8Ah hold the pages of channels 0-3
    // and 4-7.
    wire [1:0] page_channel = port[2] ? 2'd0 : port[1:0] == 2'd3 ? 2'd1 : port[1:0] == 2'd1 ? 2'd2 : 2'd3;
    wire [1:0] reg_write = {2{step && io_we}} & {secondary_port, primary_port};
    wire [1:0] reg_read = {2{step && !io_we}} & {secondary_port, primary_port};
    wire [1:0] page_write = {2{step && io_we && page_port}} & {port[3], !port[3]};
    wire [3:0] reg_index = secondary_port ? port[4:1] : port[3:0];
    wire [7:0] reg_rdata [2], page_rdata [2];
    wire [7:0] byte_in = primary_port ? reg_rdata[0] : secondary_port ? reg_rdata[1] :
                         page_port ? page_rdata[port[3]] : 8'hff;

    always_ff @(posedge clk) begin
        ack <= 1'b0;
        if (reset) begin
            pending <= 1'b0;
            lanes <= '0;
        end else if (pending) begin
            if (step) begin
                lanes[lane] <= 1'b0;
                if (!io_we) rdata[8 * lane +: 8] <= byte_in;
            end else if (lanes == 0 && flush_pending == 0) begin
                // A program that polls the address, count or status finds
                // the line written back, or its snoop requested, by then.
                pending <= 1'b0;
                ack <= 1'b1;
            end
        end else if (cyc && stb && !ack) begin
            pending <= 1'b1;
            lanes <= sel;
            io_we <= we;
            io_addr <= addr;
            io_wdata <= wdata;
            rdata <= '1;
        end
    end

    // The controllers complete transfers in alternate clocks, so DACKs never
    // coincide. A controller needs two clocks per transfer anyway.
    logic slot = 1'b0;
    always_ff @(posedge clk)
        slot <= !slot;

    // The memory port serves one controller's line from request to ACK.
    wire [1:0] line_req, line_we;
    wire [23:4] line_addr [2];
    wire [127:0] line_wdata [2];
    wire [15:0] line_sel [2];
    logic port_owner = 1'b0;
    assign mem_we = line_we[port_owner];
    assign mem_addr = line_addr[port_owner];
    assign mem_wdata = line_wdata[port_owner];
    assign mem_sel = line_sel[port_owner];
    wire [1:0] line_ack = {2{mem_ack && mem_req}} & {port_owner, !port_owner};
    always_ff @(posedge clk) begin
        if (reset || mem_ack) begin
            mem_req <= 1'b0;
        end else if (!mem_req && line_req != 0) begin
            mem_req <= 1'b1;
            port_owner <= line_req[1] && (!line_req[0] || !port_owner);
        end
    end

    wire [15:0] unit_data [2];
    for (genvar c = 0; c < 2; c++) begin : controller
        isa_dma_controller #(.WORD(c == 1), .IDLE_FLUSH_CLOCKS(IDLE_FLUSH_CLOCKS)) dma (
            .clk, .reset,
            .reg_write(reg_write[c]), .reg_read(reg_read[c]), .page_write(page_write[c]),
            .reg_index, .page_channel, .reg_wdata(byte_out), .reg_rdata(reg_rdata[c]), .page_rdata(page_rdata[c]),
            .hold(pending), .slot(slot == c), .merging(merging[c]),
            .flush_pending(flush_pending[c]),
            .dreq(dreq[4 * c +: 4]), .dack(dack[4 * c +: 4]), .terminal(terminal[4 * c +: 4]),
            .read_data(unit_data[c]), .write_data(write_data[8 * c + 7:0]),
            .mem_req(line_req[c]), .mem_we(line_we[c]), .mem_addr(line_addr[c]), .mem_wdata(line_wdata[c]),
            .mem_sel(line_sel[c]), .mem_ack(line_ack[c]), .mem_rdata
        );
    end
    assign read_data = |dack[7:4] ? unit_data[1] : unit_data[0];
endmodule

// One 8237A as PCs use it, with its four page registers and its line buffer.
// The word controller (WORD) counts 16-bit units: a channel's byte address is
// {page[7:1], address, 0}, and its first channel is the cascade input, which
// never transfers. Memory-to-memory transfers, rotating priority and the DREQ
// and DACK sense bits are not modelled.
module isa_dma_controller #(
    parameter bit WORD = 1'b0,
    parameter int IDLE_FLUSH_CLOCKS = 400
) (
    input  wire          clk, reset,
    // Single-byte register accesses from the I/O sequence.
    input  wire          reg_write, reg_read, page_write,
    input  wire  [3:0]   reg_index,
    input  wire  [1:0]   page_channel,
    input  wire  [7:0]   reg_wdata,
    output logic [7:0]   reg_rdata, page_rdata,
    // An I/O access is in progress: start no transfer or line operation.
    input  wire          hold,
    // This controller may complete a transfer in this clock.
    input  wire          slot,
    // A completed transfer's DACK clock, in which write_data is merged.
    output wire          merging,
    // A write back is due and not yet requested from the memory port.
    output wire          flush_pending,
    input  wire  [3:0]   dreq,
    output wire  [3:0]   dack, terminal,
    output logic [15:0]  read_data,
    input  wire  [(WORD ? 15 : 7):0] write_data,
    output logic         mem_req = 1'b0,
    output logic         mem_we,
    output logic [23:4]  mem_addr,
    output logic [127:0] mem_wdata,
    output wire  [15:0]  mem_sel,
    input  wire          mem_ack,
    input  wire  [127:0] mem_rdata
);
    localparam int IDLE_BITS = $clog2(IDLE_FLUSH_CLOCKS + 1);
    localparam logic [1:0] VERIFY = 2'b00, TO_MEMORY = 2'b01, FROM_MEMORY = 2'b10;
    localparam logic [1:0] BLOCK = 2'b10, CASCADE = 2'b11;

    logic [15:0] base_addr [4], base_count [4], current_addr [4], current_count [4];
    // Mode register bits 7:2: [5:4] mode, [3] decrement, [2] auto-init,
    // [1:0] transfer type.
    logic [5:0] mode [4];
    logic [7:0] page [4];
    logic [3:0] masked = '1, software_request = '0, tc = '0, block_active = '0;
    logic disabled = 1'b0, high_byte = 1'b0;
    // The word controller's channel 0 never transfers and has no holdoff.
    localparam int FIRST = WORD ? 1 : 0;
    logic [2:0] holdoff [4];

    // The line buffer. mem_addr is its line and mem_wdata its bytes; dirty
    // marks bytes written by transfers and not yet written back. A fetched
    // line is valid for its owner channel only.
    logic [15:0] dirty = '0;
    logic valid = 1'b0, flush_request = 1'b0;
    logic [1:0] owner = '0;
    logic [IDLE_BITS-1:0] idle_left = '0;
    assign mem_sel = mem_we ? dirty : 16'hffff;

    // The completed transfer, in its DACK clock.
    logic done = 1'b0, done_write, done_tc;
    logic [1:0] done_channel;
    logic [3:0] done_offset;
    assign merging = done;
    assign dack = {4{done}} & (4'b0001 << done_channel);
    assign terminal = {4{done_tc}} & dack;

    logic [3:0] eligible;
    always_comb
        for (int i = 0; i < 4; i++) begin
            automatic logic block = mode[i][5:4] == BLOCK;
            eligible[i] = !disabled && mode[i][5:4] != CASCADE && mode[i][1:0] != 2'b11 && !(WORD && i == 0) &&
                          ((!masked[i] && ((dreq[i] && holdoff[i] == 0) || (block && block_active[i]))) ||
                           (block && software_request[i]));
        end
    // The requesting channel with the highest priority, channel 0 first,
    // chosen a clock ahead and served while it still requests.
    logic [1:0] channel = '0;
    always_ff @(posedge clk)
        channel <= eligible[0] ? 2'd0 : eligible[1] ? 2'd1 : eligible[2] ? 2'd2 : 2'd3;
    wire requested = eligible[channel];
    wire [15:0] address = current_addr[channel];
    wire [15:0] count = current_count[channel];
    wire [5:0] channel_mode = mode[channel];
    wire [23:4] target = WORD ? {page[channel][7:1], address[15:3]} : {page[channel], address[15:4]};
    wire [3:0] offset = WORD ? {address[2:0], 1'b0} : address[3:0];
    wire same_line = mem_addr == target && owner == channel;
    wire [1:0] kind = channel_mode[1:0];
    wire ready = kind == VERIFY || (kind == FROM_MEMORY ? valid && same_line : dirty == 0 || same_line);
    // A requested write back also starts during an I/O access, which waits
    // for it to reach the memory port.
    wire free = !done && !mem_req;
    assign flush_pending = flush_request && dirty != 0;
    wire transfer = slot && free && !hold && !flush_pending && requested && ready;
    wire start_flush = free && dirty != 0 && (flush_request || (!hold && requested && !ready));
    wire start_fetch = free && !hold && dirty == 0 && requested && !ready;

    // Register writes that change a channel's transfer, per channel.
    logic [3:0] affected;
    always_comb begin
        affected = '0;
        if (page_write)
            affected[page_channel] = 1'b1;
        if (reg_write)
            if (!reg_index[3])
                affected[reg_index[2:1]] = 1'b1;
            else if (reg_index[2:0] == 3'd2 || reg_index[2:0] == 3'd3)
                affected[reg_wdata[1:0]] = 1'b1;
            else if (reg_index[2:0] >= 3'd5)
                affected = '1;
    end
    // Reading the owner's address or count, or the status, publishes the line.
    wire publish = reg_read && (reg_index[3] ? reg_index[2:0] == 3'd0 : reg_index[2:1] == owner);

    always_comb begin
        reg_rdata = 8'hff;
        if (!reg_index[3])
            reg_rdata = reg_index[0] ? current_count[reg_index[2:1]][8 * high_byte +: 8] :
                                       current_addr[reg_index[2:1]][8 * high_byte +: 8];
        else if (reg_index[2:0] == 3'd0)
            reg_rdata = {dreq | software_request, tc};
        else if (reg_index[2:0] == 3'd5)
            reg_rdata = 8'h00;  // The temporary register serves memory-to-memory transfers.
        else if (reg_index[2:0] == 3'd7)
            reg_rdata = {4'hf, masked};
        page_rdata = page[page_channel];
    end

    always_ff @(posedge clk) begin
        for (int i = FIRST; i < 4; i++)
            if (holdoff[i] != 0)
                holdoff[i] <= holdoff[i] - 1'b1;

        // Transfers never share a clock with a register access.
        if (transfer) begin
            if (count == 0) begin
                tc[channel] <= 1'b1;
                software_request[channel] <= 1'b0;
                block_active[channel] <= 1'b0;
                if (!channel_mode[2])
                    masked[channel] <= 1'b1;
            end else if (channel_mode[5:4] == BLOCK) begin
                block_active[channel] <= 1'b1;
            end
        end
        // Each channel's address, count and holdoff as registers, written
        // by its transfers and register writes.
        for (int i = 0; i < 4; i++) begin
            if (transfer && channel == 2'(i)) begin
                current_addr[i] <= count == 0 && channel_mode[2] ? base_addr[channel] :
                                   channel_mode[3] ? address - 1'b1 : address + 1'b1;
                current_count[i] <= count == 0 && channel_mode[2] ? base_count[channel] : count - 1'b1;
                if (i >= FIRST) holdoff[i] <= 3'd4;
            end
            if (reg_write && !reg_index[3] && reg_index[2:1] == 2'(i)) begin
                if (reg_index[0])
                    current_count[i][8 * high_byte +: 8] <= reg_wdata;
                else
                    current_addr[i][8 * high_byte +: 8] <= reg_wdata;
            end
        end
        if (page_write)
            page[page_channel] <= reg_wdata;
        if (reg_write) begin
            if (!reg_index[3]) begin
                if (reg_index[0])
                    base_count[reg_index[2:1]][8 * high_byte +: 8] <= reg_wdata;
                else
                    base_addr[reg_index[2:1]][8 * high_byte +: 8] <= reg_wdata;
                high_byte <= !high_byte;
            end else begin
                case (reg_index[2:0])
                    3'd0: disabled <= reg_wdata[2];
                    3'd1: software_request[reg_wdata[1:0]] <= reg_wdata[2];
                    3'd2: masked[reg_wdata[1:0]] <= reg_wdata[2];
                    3'd3: begin
                        mode[reg_wdata[1:0]] <= reg_wdata[7:2];
                        block_active[reg_wdata[1:0]] <= 1'b0;
                    end
                    3'd4: high_byte <= 1'b0;
                    3'd5: begin  // Master clear.
                        masked <= '1;
                        software_request <= '0;
                        tc <= '0;
                        block_active <= '0;
                        disabled <= 1'b0;
                        high_byte <= 1'b0;
                    end
                    3'd6: masked <= '0;
                    3'd7: masked <= reg_wdata[3:0];
                endcase
            end
        end
        if (reg_read) begin
            if (!reg_index[3])
                high_byte <= !high_byte;
            else if (reg_index[2:0] == 3'd0)
                tc <= '0;
        end

        // Reset masks every channel; addresses, counts, modes and pages
        // keep their values, as on an 8237A.
        if (reset) begin
            for (int i = FIRST; i < 4; i++)
                holdoff[i] <= '0;
            masked <= '1;
            software_request <= '0;
            tc <= '0;
            block_active <= '0;
            disabled <= 1'b0;
            high_byte <= 1'b0;
        end
    end

    // The line buffer, its memory operations and the DACK clock.
    wire [15:0] unit_mask = WORD ? 16'b11 << done_offset : 16'b1 << done_offset;
    // A write back in progress covers every dirty byte, since no transfer
    // completes during it.
    wire unflushed = dirty != 0 && !(mem_req && mem_we);
    always_ff @(posedge clk) begin
        done <= 1'b0;
        if (dirty != 0 && idle_left != 0)
            idle_left <= idle_left - 1'b1;
        else if (unflushed)
            flush_request <= 1'b1;

        if (reset) begin
            dirty <= '0;
            valid <= 1'b0;
            flush_request <= 1'b0;
            mem_req <= 1'b0;
        end else begin
            if (transfer) begin
                done <= 1'b1;
                done_write <= kind == TO_MEMORY;
                done_tc <= count == 0;
                done_channel <= channel;
                done_offset <= offset;
                read_data <= WORD ? mem_wdata[8 * offset +: 16] : {8'h00, mem_wdata[8 * offset +: 8]};
                // A write into a clean buffer takes it over for its line.
                if (kind == TO_MEMORY && !same_line) begin
                    mem_addr <= target;
                    owner <= channel;
                    valid <= 1'b0;
                end
            end
            if (done && done_write) begin
                for (int i = 0; i < 16; i++)
                    if (unit_mask[i])
                        mem_wdata[8 * i +: 8] <= write_data[8 * (WORD ? i % 2 : 0) +: 8];
                dirty <= dirty | unit_mask;
                idle_left <= IDLE_BITS'(IDLE_FLUSH_CLOCKS);
                if (done_tc) flush_request <= 1'b1;
            end

            if (mem_ack) begin
                mem_req <= 1'b0;
                if (mem_we) begin
                    dirty <= '0;
                end else begin
                    mem_wdata <= mem_rdata;
                    valid <= 1'b1;
                end
            end

            // A fetch still in flight stays valid: its snoop and read follow
            // the end of this I/O cycle, so they see memory as the program
            // left it.
            if (affected[owner]) begin
                valid <= 1'b0;
                if (unflushed) flush_request <= 1'b1;
            end
            if (publish && unflushed)
                flush_request <= 1'b1;

            // A write back covers every dirty byte.
            if (start_flush) begin
                mem_req <= 1'b1;
                mem_we <= 1'b1;
                flush_request <= 1'b0;
            end else if (start_fetch) begin
                mem_req <= 1'b1;
                mem_we <= 1'b0;
                mem_addr <= target;
                owner <= channel;
                valid <= 1'b0;
            end
        end
    end
endmodule
