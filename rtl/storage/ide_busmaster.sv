// The SFF-8038i bus master of the PIIX3 IDE function (82371SB), as 86Box
// models it (hdc_ide_sff8038i.c at v6.0), for the primary channel's drive.
// rtl/storage/sim/ide_tb.cpp compares the two.
//
// Registers, 16 bytes at BMIBA (cyc, addr = dword within the block):
//   +0 command: bit 0 starts (0 -> 1) or stops the engine; the byte reads
//      back as written. +1 reads back bits 1:0 of what was written.
//   +2 status: bit 0 active, bit 1 error, bit 2 interrupt (both cleared by
//      writing 1), bits 6:5 drive DMA capable (read/write). +3 reads FFh.
//   +4 PRD table pointer, bits 31:2; the low byte reads back as written.
//   +8-+F the same for the secondary channel, which has no drive.
//
// Start loads the first descriptor from the PRD table: a word-aligned
// address and a byte count (0 = 64 KiB) with end-of-table in bit 31. While
// active, the engine moves the data of a DMA command (dma_pending) between
// the drive and memory, fetching the next descriptor when the drive wants
// more. As in 86Box:
//  - A command that ends inside a descriptor, or at the end of one without
//    end-of-table, clears the error bit and leaves the engine active.
//  - A command that ends exactly with the table clears active and error.
//  - A drive that wants data after the table has ended gets dma_abort and
//    the error bit is set; the engine stays active.
// The interrupt bit is set by each interrupt update of the drive (irq_event)
// that leaves its interrupt line asserted.
//
// Memory moves in 16-byte lines through the DMA line port (see
// wb_ram_arbiter): writes carry a byte mask, reads fill a one-line buffer
// that serves the transfers inside it. A line written to memory is complete
// before the drive's read command ends (dma_flushed). master_enable (PCI
// command bit 2) holds memory accesses.
module ide_busmaster (
    input  wire         clk, reset,
    input  wire         cyc, stb, we,
    input  wire [1:0]   addr,
    input  wire [3:0]   sel,
    input  wire [31:0]  wdata,
    output logic        ack,
    output logic [31:0] rdata,
    input  wire         master_enable,
    // The drive (ide_disk).
    input  wire         irq, irq_event, dmarq, dma_to_drive, dma_last_word, dma_pending, dma_ack,
    input  wire [31:0]  dma_rdata,
    output logic        dma_stb, dma_wide, dma_abort,
    output wire         dma_flushed,
    output logic [31:0] dma_wdata,
    // DMA line port, held from mem_req until mem_ack.
    output logic        mem_req, mem_we,
    output logic [31:4] mem_addr,
    output logic [127:0] mem_wdata,
    output logic [15:0] mem_sel,
    input  wire         mem_ack,
    input  wire [127:0] mem_rdata,
    // For the test bench: the engine has work it can do.
    output wire         busy
);
    // Registers of both channels.
    logic [7:0] command [2], dma_mode [2], ptr0 [2];
    logic [31:2] ptr [2];
    logic active [2], error [2], interrupt [2];
    logic [1:0] capable [2];

    // The primary channel's engine.
    typedef enum logic [3:0] {S_IDLE, S_PRD, S_WAIT, S_XFER, S_STROBE, S_ACK, S_FLUSH, S_FILL, S_ABORTED} state_t;
    state_t state;
    logic [31:2] ptr_cur;
    logic [31:1] mem_pos;             // the current descriptor's next byte
    logic [16:0] count;               // its bytes left
    logic eot;
    logic prd_half;                   // the descriptor's address dword is loaded
    logic xfer;                       // moving a command's data
    logic line_valid;                 // memory to drive: line holds mem_pos's line
    logic [31:4] line;
    logic [127:0] line_data;
    logic [15:0] line_mask;           // drive to memory: bytes waiting for the line write

    wire wide = count >= 17'd4 && !mem_pos[1] && !dma_last_word;
    // The width of the transfer in flight, as strobed.
    wire [3:0] step = dma_wide ? 4'd4 : 4'd2;
    wire [3:0] offset = {mem_pos[3:1], 1'b0};
    wire line_hit = line == mem_pos[31:4];
    wire run = active[0] && master_enable;
    wire [15:0] prd_count = line_data[32 * ptr_cur[3:2] +: 16] & 16'hfffe;
    assign dma_flushed = !xfer;
    assign busy = (state == S_PRD && run) || state == S_STROBE || state == S_ACK ||
                  ((state == S_FLUSH || state == S_FILL) && master_enable) ||
                  (state == S_XFER && (!dma_pending || (dmarq && run) || (count == 0 && line_mask != 0))) ||
                  (state == S_WAIT && dma_pending) || state == S_ABORTED;

    function automatic logic [7:0] register_byte(input logic [3:0] r);
        logic c;
        c = r[3];
        case (r[2:0])
            0: return command[c];
            1: return {6'b0, dma_mode[c][1:0]};
            2: return {1'b0, capable[c], 2'b0, interrupt[c], error[c], active[c]};
            4: return ptr0[c];
            5: return ptr[c][15:8];
            6: return ptr[c][23:16];
            7: return ptr[c][31:24];
            default: return 8'hff;
        endcase
    endfunction

    always_ff @(posedge clk) begin
        ack <= cyc && stb && !reset;
        dma_stb <= 1'b0;
        dma_abort <= 1'b0;
        if (reset) begin
            for (int c = 0; c < 2; c++) begin
                command[c] <= 8'h00;
                dma_mode[c] <= 8'h00;
                ptr0[c] <= 8'h00;
                ptr[c] <= '0;
                active[c] <= 1'b0;
                error[c] <= 1'b0;
                interrupt[c] <= 1'b0;
                capable[c] <= 2'b00;
            end
            state <= S_IDLE;
            xfer <= 1'b0;
            line_valid <= 1'b0;
            line_mask <= '0;
            mem_req <= 1'b0;
        end else begin
            if (irq && irq_event)
                interrupt[0] <= 1'b1;

            // ---- Engine ----
            case (state)
                S_IDLE: ;
                // Descriptor: the address dword, then the count dword,
                // reusing the line when both are in it.
                S_PRD: if (!mem_req && run) begin
                    if (prd_half && line_valid && line == ptr_cur[31:4]) begin
                        count <= {prd_count == 0, prd_count};
                        eot <= line_data[32 * ptr_cur[3:2] + 31];
                        ptr_cur <= ptr_cur + 1'b1;
                        line_valid <= 1'b0;
                        state <= xfer ? S_XFER : S_WAIT;
                    end else if (!prd_half && line_valid && line == ptr_cur[31:4]) begin
                        mem_pos <= line_data[32 * ptr_cur[3:2] + 1 +: 31];
                        ptr_cur <= ptr_cur + 1'b1;
                        prd_half <= 1'b1;
                    end else begin
                        mem_req <= 1'b1;
                        mem_we <= 1'b0;
                        mem_addr <= ptr_cur[31:4];
                        mem_sel <= 16'hffff;
                        line <= ptr_cur[31:4];
                    end
                end
                S_WAIT: if (dma_pending) begin
                    xfer <= 1'b1;
                    line_valid <= 1'b0;
                    state <= S_XFER;
                end
                S_XFER: begin
                    if (!dma_pending) begin
                        // The command's data has moved: write the last line,
                        // then end as 86Box does.
                        if (line_mask != 0)
                            state <= S_FLUSH;
                        else begin
                            error[0] <= 1'b0;
                            if (count == 0 && eot)
                                active[0] <= 1'b0;
                            xfer <= 1'b0;
                            line_valid <= 1'b0;
                            state <= count == 0 && eot ? S_IDLE : S_WAIT;
                        end
                    end else if (count == 0) begin
                        if (line_mask != 0)
                            state <= S_FLUSH;
                        else if (dmarq && eot) begin
                            error[0] <= 1'b1;
                            dma_abort <= 1'b1;
                            state <= S_ABORTED;
                        end else if (dmarq) begin
                            prd_half <= 1'b0;
                            state <= S_PRD;
                        end
                    end else if (dmarq && run) begin
                        if (dma_to_drive) begin
                            if (!line_valid || !line_hit) begin
                                line_valid <= 1'b0;
                                line <= mem_pos[31:4];
                                state <= S_FILL;
                            end else begin
                                dma_stb <= 1'b1;
                                dma_wide <= wide;
                                dma_wdata <= wide ? line_data[8 * offset +: 32]
                                                  : {16'h0000, line_data[8 * offset +: 16]};
                                state <= S_STROBE;
                            end
                        end else if (line_mask != 0 && !line_hit)
                            state <= S_FLUSH;
                        else begin
                            dma_stb <= 1'b1;
                            dma_wide <= wide;
                            state <= S_STROBE;
                        end
                    end
                end
                // The drive answers in the second clock after the strobe, or
                // not at all when it stopped asking in between.
                S_STROBE: state <= S_ACK;
                S_ACK: begin
                    if (dma_ack) begin
                        if (!dma_to_drive) begin
                            for (int b = 0; b < 4; b++)
                                if (b < 32'(step)) begin
                                    line_data[8 * (offset + 4'(b)) +: 8] <= dma_rdata[8 * b +: 8];
                                    line_mask[offset + 4'(b)] <= 1'b1;
                                end
                            line <= mem_pos[31:4];
                        end
                        mem_pos <= mem_pos + 31'(step >> 1);
                        count <= count - 17'(step);
                        // A completed line goes out at once.
                        if (!dma_to_drive && 4'(offset + step) == 4'd0)
                            state <= S_FLUSH;
                        else
                            state <= S_XFER;
                    end else
                        state <= S_XFER;
                end
                S_FLUSH: if (!mem_req && master_enable) begin
                    if (line_mask == 0)
                        state <= S_XFER;
                    else begin
                        mem_req <= 1'b1;
                        mem_we <= 1'b1;
                        mem_addr <= line;
                        mem_sel <= line_mask;
                        mem_wdata <= line_data;
                    end
                end
                S_FILL: if (!mem_req && master_enable) begin
                    if (line_valid)
                        state <= S_XFER;
                    else begin
                        mem_req <= 1'b1;
                        mem_we <= 1'b0;
                        mem_addr <= line;
                        mem_sel <= 16'hffff;
                    end
                end
                // The drive ends the command after dma_abort.
                S_ABORTED: if (!dma_pending) begin
                    xfer <= 1'b0;
                    state <= S_WAIT;
                end
                default: state <= S_IDLE;
            endcase

            if (mem_req && mem_ack) begin
                mem_req <= 1'b0;
                if (mem_we)
                    line_mask <= '0;
                else begin
                    line_data <= mem_rdata;
                    line_valid <= 1'b1;
                end
            end

            // ---- Register writes ----
            if (cyc && stb && we)
                for (int lane = 0; lane < 4; lane++)
                    if (sel[lane]) begin
                        automatic logic c = addr[1];
                        automatic logic [7:0] v = wdata[8 * lane +: 8];
                        case ({addr[0], 2'(lane)})
                            3'd0: begin
                                if (v[0] && !command[c][0]) begin
                                    active[c] <= 1'b1;
                                    if (!c) begin
                                        ptr_cur <= ptr[c];
                                        prd_half <= 1'b0;
                                        line_valid <= 1'b0;
                                        state <= S_PRD;
                                    end
                                end else if (!v[0] && command[c][0]) begin
                                    active[c] <= 1'b0;
                                    if (!c && !xfer)
                                        state <= S_IDLE;
                                end
                                command[c] <= v;
                            end
                            3'd1: dma_mode[c] <= v;
                            3'd2: begin
                                capable[c] <= v[6:5];
                                if (v[2]) interrupt[c] <= 1'b0;
                                if (v[1]) error[c] <= 1'b0;
                            end
                            3'd4: begin
                                ptr0[c] <= v;
                                ptr[c][7:2] <= v[7:2];
                            end
                            3'd5: ptr[c][15:8] <= v;
                            3'd6: ptr[c][23:16] <= v;
                            3'd7: ptr[c][31:24] <= v;
                            default: ;
                        endcase
                    end
            // Each byte of a read.
            if (cyc && stb && !we)
                for (int lane = 0; lane < 4; lane++)
                    rdata[8 * lane +: 8] <= register_byte({addr[1], addr[0], 2'(lane)});
        end
    end
endmodule
