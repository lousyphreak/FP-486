// An ATAPI CD-ROM drive on the secondary IDE channel, with the secondary
// channel of the PIIX3's SFF-8038i bus master, backed by the disc image that
// sd_disk mounts in slot 2: the whole card, with the disc's files where the
// BIOS's track list says.
//
// The drive is a picorv32 running firmware/cdrom: a port of 86Box's IDE
// channel, ATAPI CD-ROM and bus master code (hdc_ide.c, scsi_cdrom.c,
// cdrom.c and hdc_ide_sff8038i.c at v6.0), which the test bench compares
// the drive against. The firmware answers every host access except PIO data
// reads inside a DRQ block, which this module serves at full speed from the
// data buffer. The hardware also reads the card and moves DMA data.
//
// Host ports (cyc with region and addr):
//   region 0: the task file at 170h-177h (addr 0 = 170h, 1 = 174h)
//   region 1: device control / alternate status at 376h (dword 374h, lane 2)
//   region 2: the bus master's secondary channel at BMIBA+8 (addr 0) and +Ch
//   region 3: configuration at 560h-567h for the BIOS's mount code
// A host access is held (no ack) while the firmware handles it, which takes
// a few microseconds. Should the firmware stop (a trap) or not answer within
// about 40 ms, the hardware answers instead (reads FFFFFFFFh), so that a
// firmware fault cannot hang the PC.
//
// Firmware memory map:
//   0000_0000  firmware RAM (code, data, stack), FIRMWARE_KIB
//   1000_0000  data buffer, 64 KiB: what the host reads by PIO or DMA, at
//              (PIO position mod 64 KiB)
//   2000_0000  sector cache, 32 KiB: card reads land here
//   3000_0000  registers (see the register map below)
//   3000_0080  the audio output's registers (cd_audio), passed on through
//              the audio_* ports
module cdrom_drive #(
    parameter int CLOCK_HZ = 100_000_000,
    parameter int FIRMWARE_KIB = 64,
    parameter FIRMWARE = "cdrom_firmware.mem"
) (
    input  wire         clk, reset,
    input  wire         cyc, stb, we,
    input  wire [1:0]   region,
    input  wire         addr,
    input  wire [3:0]   sel,
    input  wire [31:0]  wdata,
    output logic        ack,
    output logic [31:0] rdata,
    output logic        irq,
    // Card reads (see sd_disk) from slot 2. mount pulses when the slot is
    // mounted, with its size in sectors.
    output logic        sd_req,
    output logic [31:0] sd_lba,
    output logic [5:0]  sd_count,
    input  wire         sd_accept, sd_done,
    input  wire [7:0]   sd_error,
    input  wire [11:0]  sd_buf_addr,
    input  wire         sd_buf_we,
    input  wire [31:0]  sd_buf_wdata,
    input  wire         mount,
    input  wire [31:0]  image_sectors,
    // DMA line port, held from mem_req until mem_ack; master_enable (PCI
    // command bit 2) holds it.
    input  wire         master_enable,
    output logic        mem_req, mem_we,
    output logic [31:4] mem_addr,
    output logic [127:0] mem_wdata,
    output logic [15:0] mem_sel,
    input  wire         mem_ack,
    input  wire [127:0] mem_rdata,
    // For the test bench: stop the microsecond counter, so that no timer
    // expires by itself; fire the firmware's device (bit 0) or board (bit 1)
    // timer now; which timers are armed; the firmware is working on
    // something the host has not asked for (a timer callback).
    input  wire         freeze_usec,
    input  wire [1:0]   timer_fire,
    output logic [1:0]  timers_armed,
    output logic        firmware_busy,
    // The audio output's registers (cd_audio): writes, and the read data
    // for the register index on audio_raddr (looked up a clock early).
    output wire         audio_we,
    output wire [2:0]   audio_waddr, audio_raddr,
    output wire [31:0]  audio_wdata,
    input  wire [31:0]  audio_rdata,
    output wire         trap,
    output logic        watchdog            // pulses when the hardware answered
                                            // for the firmware
);
    localparam int FW_WORDS = FIRMWARE_KIB * 256;
    localparam int FW_BITS = $clog2(FW_WORDS);
    localparam int USEC_DIV = CLOCK_HZ / 1_000_000;

    // ---- Register map (offsets from 3000_0000) --------------------------
    localparam logic [7:0] R_HOST_REQ = 8'h00,   // R: [31] pending, [30] write, [29:28] region,
                                                 //    [27] addr, [19:16] byte lanes
                           R_HOST_WDATA = 8'h04, // R: the write data
                           R_HOST_REPLY = 8'h08, // W: the read data; ends the access
                           R_PIO_CTRL = 8'h0c,   // RW: [0] serve PIO reads in hardware
                           R_PIO_POS = 8'h10,    // RW: byte position (86Box tf->pos)
                           R_PIO_RPOS = 8'h14,   // RW: bytes into the DRQ block (request_pos)
                           R_PIO_MAX = 8'h18,    // RW: DRQ block size (max_transfer_len)
                           R_PIO_LEN = 8'h1c,    // RW: transfer length (packet_len)
                           R_IRQ = 8'h20,        // RW: [0] the interrupt line
                           R_USEC = 8'h24,       // R: microseconds since reset
                           R_BENCH = 8'h28,      // R: [1:0] timer_fire; W: [1:0] timers_armed, [2] busy
                           R_MOUNT = 8'h2c,      // R: [0] mounted since cleared; W: 1 clears
                           R_IMAGE = 8'h30,      // R: slot 2 sectors
                           R_SD_LBA = 8'h38,     // W: first sector of a card read
                           R_SD_CMD = 8'h3c,     // W: [5:0] count, [28:16] cache dword; starts
                                                 // R: [0] busy, [15:8] error
                           R_DMA_MEM = 8'h40,    // RW: memory byte address
                           R_DMA_BUF = 8'h44,    // RW: data buffer byte offset
                           R_DMA_LEN = 8'h48,    // RW: bytes
                           R_DMA_OP = 8'h4c,     // W: [0] memory to buffer, [1] read one line; starts
                                                 // R: [0] busy, [1] master_enable
                           R_DMA_LINE = 8'h50;   // R: 50h-5Ch the line read

    // ---- CPU ----------------------------------------------------------
    wire cpu_valid, cpu_instr, cpu_la_read, cpu_la_write;
    wire [31:0] cpu_addr, cpu_wdata, cpu_la_addr, cpu_la_wdata;
    wire [3:0] cpu_wstrb, cpu_la_wstrb;
    logic cpu_ready;
    logic [31:0] cpu_rdata;
    picorv32 #(
        .ENABLE_COUNTERS(1), .ENABLE_COUNTERS64(0), .ENABLE_REGS_16_31(1), .ENABLE_REGS_DUALPORT(1),
        .LATCHED_MEM_RDATA(0), .TWO_STAGE_SHIFT(1), .BARREL_SHIFTER(1), .TWO_CYCLE_COMPARE(0),
        .TWO_CYCLE_ALU(0), .COMPRESSED_ISA(1), .CATCH_MISALIGN(0), .CATCH_ILLINSN(1), .ENABLE_PCPI(0),
        .ENABLE_MUL(0), .ENABLE_FAST_MUL(1), .ENABLE_DIV(1), .ENABLE_IRQ(0), .ENABLE_TRACE(0),
        .REGS_INIT_ZERO(1), .PROGADDR_RESET(32'h0), .STACKADDR(32'(FIRMWARE_KIB * 1024))
    ) cpu (
        .clk, .resetn(!reset), .trap,
        .mem_valid(cpu_valid), .mem_instr(cpu_instr), .mem_ready(cpu_ready), .mem_addr(cpu_addr),
        .mem_wdata(cpu_wdata), .mem_wstrb(cpu_wstrb), .mem_rdata(cpu_rdata),
        .mem_la_read(cpu_la_read), .mem_la_write(cpu_la_write), .mem_la_addr(cpu_la_addr),
        .mem_la_wdata(cpu_la_wdata), .mem_la_wstrb(cpu_la_wstrb),
        .pcpi_valid(), .pcpi_insn(), .pcpi_rs1(), .pcpi_rs2(), .pcpi_wr(1'b0), .pcpi_rd(32'h0),
        .pcpi_wait(1'b0), .pcpi_ready(1'b0), .irq(32'h0), .eoi(), .trace_valid(), .trace_data()
    );

    // Firmware RAM and registers answer in the cycle of mem_valid: they are
    // read on the look-ahead address one cycle earlier. The data buffer and
    // the sector cache take two cycles.
    wire [3:0] cpu_region = cpu_addr[31:28];
    wire la_fast = cpu_la_addr[31:28] == 4'h0 || cpu_la_addr[31:28] == 4'h3;
    logic la_done;
    logic [31:0] fw_q, reg_q;
    logic slow_done;

    (* ram_style = "block" *) logic [31:0] fw_ram [0:FW_WORDS-1];
    initial $readmemh(FIRMWARE, fw_ram);
    wire fw_write = cpu_valid && cpu_region == 4'h0 && cpu_wstrb != 0;
    always_ff @(posedge clk) begin
        if (cpu_la_read)
            fw_q <= fw_ram[cpu_la_addr[FW_BITS+1:2]];
        for (int b = 0; b < 4; b++)
            if (fw_write && cpu_wstrb[b])
                fw_ram[cpu_addr[FW_BITS+1:2]][8*b +: 8] <= cpu_wdata[8*b +: 8];
    end

    // ---- Host access mailbox ----------------------------------------
    logic req_pending, req_we, req_addr;
    logic [21:0] req_wait;
    logic [1:0] req_region;
    logic [3:0] req_sel;
    logic [31:0] req_wdata;
    logic pio_on;
    logic [31:0] pio_pos, pio_rpos, pio_max, pio_len;
    // A data read the hardware serves: 16 or 32 bits at 170h that ends
    // before the DRQ block and the transfer do (86Box's ide_atapi_packet_read
    // without its ide_atapi_pio_request). The limits are compared a cycle
    // ahead; fast_quiet keeps a following access off stale comparisons.
    logic fit16, fit32, fast_quiet;
    always_ff @(posedge clk) begin
        fit16 <= {1'b0, pio_pos} + 33'd2 < {1'b0, pio_len} && {1'b0, pio_rpos} + 33'd2 < {1'b0, pio_max};
        fit32 <= {1'b0, pio_pos} + 33'd4 < {1'b0, pio_len} && {1'b0, pio_rpos} + 33'd4 < {1'b0, pio_max};
    end
    wire access = cyc && stb && !reset;
    wire data_read = access && !we && region == 2'd0 && !addr && (sel == 4'b0011 || sel == 4'b1111);
    wire fast = data_read && pio_on && fast_quiet && !req_pending && (sel[3] ? fit32 : fit16);

    // The data buffer: two 16-bit banks, so that a 32-bit read may start on
    // any word. The CPU (or the DMA engine) uses one port, host reads the
    // other. Word w of the buffer is bank w[0], entry w[15:1].
    (* ram_style = "block" *) logic [15:0] buf_even [0:16383];
    (* ram_style = "block" *) logic [15:0] buf_odd [0:16383];
    logic [15:0] host_even_q, host_odd_q;
    wire [14:0] host_word = pio_pos[15:1];
    always_ff @(posedge clk) begin
        host_even_q <= buf_even[14'(host_word[14:1] + 14'(host_word[0]))];
        host_odd_q <= buf_odd[host_word[14:1]];
    end
    logic fast_read, fast_wide, fast_odd;

    always_comb begin
        rdata = req_wdata;            // the reply, held in req_wdata
        if (fast_read) begin
            rdata[15:0] = fast_odd ? host_odd_q : host_even_q;
            rdata[31:16] = fast_wide ? (fast_odd ? host_even_q : host_odd_q) : 16'hffff;
        end
    end

    // ---- Registers written by the firmware ----------------------------
    wire reg_write = cpu_valid && cpu_region == 4'h3 && cpu_wstrb != 0;
    wire [7:0] reg_offset = {cpu_addr[7:2], 2'b00};
    assign audio_we = reg_write && cpu_addr[7];
    assign audio_waddr = cpu_addr[4:2];
    assign audio_wdata = cpu_wdata;
    assign audio_raddr = cpu_la_addr[4:2];
    logic [6:0] usec_div;
    logic [31:0] usec;
    logic mount_seen;
    logic sd_busy;
    logic [7:0] sd_error_q;
    logic [12:0] sd_base;
    logic [31:0] dma_mem, dma_buf_addr, dma_len;
    logic dma_busy, dma_to_buf;
    logic [127:0] dma_line;

    always_ff @(posedge clk) begin
        ack <= 0;
        fast_read <= 0;
        watchdog <= 0;
        if (reset) begin
            req_pending <= 0;
            req_wait <= 0;
            pio_on <= 0;
            pio_pos <= 0;
            pio_rpos <= 0;
            pio_max <= 0;
            pio_len <= 0;
            fast_quiet <= 1;
            irq <= 0;
            timers_armed <= 0;
            firmware_busy <= 0;
            usec_div <= 0;
            usec <= 0;
            mount_seen <= 0;
        end else begin
            if (freeze_usec)
                ;
            else if (usec_div == 7'(USEC_DIV - 1)) begin
                usec_div <= 0;
                usec <= usec + 1'b1;
            end else
                usec_div <= usec_div + 1'b1;
            if (mount)
                mount_seen <= 1;

            fast_quiet <= !fast;
            if (fast) begin
                ack <= 1;
                fast_read <= 1;
                fast_wide <= sel[3];
                fast_odd <= pio_pos[1];
                pio_pos <= pio_pos + (sel[3] ? 32'd4 : 32'd2);
                pio_rpos <= pio_rpos + (sel[3] ? 32'd4 : 32'd2);
            end else if (access) begin
                req_pending <= 1;
                req_wait <= 0;
                req_we <= we;
                req_region <= region;
                req_addr <= addr;
                req_sel <= sel;
                req_wdata <= wdata;
            end

            if (req_pending) begin
                req_wait <= req_wait + 1'b1;
                if (trap || &req_wait) begin
                    req_pending <= 0;
                    req_wdata <= '1;
                    ack <= 1;
                    watchdog <= 1;
                end
            end

            if (reg_write) begin
                case (reg_offset)
                    R_HOST_REPLY: if (req_pending) begin
                        req_pending <= 0;
                        req_wdata <= cpu_wdata;
                        ack <= 1;
                    end
                    R_PIO_CTRL: pio_on <= cpu_wdata[0];
                    R_PIO_POS: pio_pos <= cpu_wdata;
                    R_PIO_RPOS: pio_rpos <= cpu_wdata;
                    R_PIO_MAX: pio_max <= cpu_wdata;
                    R_PIO_LEN: pio_len <= cpu_wdata;
                    R_IRQ: irq <= cpu_wdata[0];
                    R_BENCH: begin
                        timers_armed <= cpu_wdata[1:0];
                        firmware_busy <= cpu_wdata[2];
                    end
                    R_MOUNT: if (cpu_wdata[0]) mount_seen <= mount;
                    default: ;
                endcase
            end
        end
    end

    always_ff @(posedge clk)
        if (cpu_la_read) case ({cpu_la_addr[7:2], 2'b00})
            R_HOST_REQ: reg_q <= {req_pending, req_we, req_region, req_addr, 7'b0, req_sel, 16'b0};
            R_HOST_WDATA: reg_q <= req_wdata;
            R_PIO_CTRL: reg_q <= {31'b0, pio_on};
            R_PIO_POS: reg_q <= pio_pos;
            R_PIO_RPOS: reg_q <= pio_rpos;
            R_PIO_MAX: reg_q <= pio_max;
            R_PIO_LEN: reg_q <= pio_len;
            R_IRQ: reg_q <= {31'b0, irq};
            R_USEC: reg_q <= usec;
            R_BENCH: reg_q <= {30'b0, timer_fire};
            R_MOUNT: reg_q <= {31'b0, mount_seen};
            R_IMAGE: reg_q <= image_sectors;
            R_SD_CMD: reg_q <= {16'b0, sd_error_q, 7'b0, sd_busy};
            R_DMA_MEM: reg_q <= dma_mem;
            R_DMA_BUF: reg_q <= dma_buf_addr;
            R_DMA_LEN: reg_q <= dma_len;
            R_DMA_OP: reg_q <= {30'b0, master_enable, dma_busy};
            8'h50: reg_q <= dma_line[31:0];
            8'h54: reg_q <= dma_line[63:32];
            8'h58: reg_q <= dma_line[95:64];
            8'h5c: reg_q <= dma_line[127:96];
            default: reg_q <= cpu_la_addr[7] ? audio_rdata : 32'h0;
        endcase

    // ---- Card reads into the sector cache ---------------------------
    (* ram_style = "block" *) logic [31:0] cache [0:8191];
    logic [31:0] cache_q;
    wire cache_read = cpu_valid && cpu_region == 4'h2 && cpu_wstrb == 0 && !slow_done;
    always_ff @(posedge clk) begin
        if (sd_buf_we && sd_busy)
            cache[13'(sd_base + 13'(sd_buf_addr))] <= sd_buf_wdata;
        if (cache_read)
            cache_q <= cache[cpu_addr[14:2]];
    end
    always_ff @(posedge clk) begin
        if (reset) begin
            sd_req <= 0;
            sd_busy <= 0;
            sd_error_q <= 0;
        end else begin
            if (sd_accept)
                sd_req <= 0;
            if (sd_done && sd_busy) begin
                sd_busy <= 0;
                sd_error_q <= sd_error;
            end
            if (reg_write && reg_offset == R_SD_LBA)
                sd_lba <= cpu_wdata;
            if (reg_write && reg_offset == R_SD_CMD && !sd_busy) begin
                sd_count <= cpu_wdata[5:0];
                sd_base <= cpu_wdata[28:16];
                sd_req <= 1;
                sd_busy <= 1;
                sd_error_q <= 0;
            end
        end
    end

    // ---- DMA engine ---------------------------------------------------
    // Copies dma_len bytes between the data buffer at dma_buf_addr and
    // memory at dma_mem, a byte at a time through a line: writes to memory
    // carry a byte mask, reads from memory fetch the line first. It owns the
    // buffer's CPU port while busy.
    typedef enum logic [2:0] {D_IDLE, D_FETCH, D_READ, D_TAKE, D_FLUSH, D_LINE} dma_state_t;
    dma_state_t dma_state;
    logic [15:0] dma_mask;
    logic line_loaded;
    logic [15:0] buf_word_q_even, buf_word_q_odd;
    // The buffer's CPU port: the DMA engine's byte, or the CPU's word.
    wire [14:0] dma_word = dma_buf_addr[15:1];
    wire cpu_buf = cpu_valid && cpu_region == 4'h1 && !dma_busy;
    wire cpu_buf_write = cpu_buf && cpu_wstrb != 0;
    wire cpu_buf_read = cpu_buf && cpu_wstrb == 0 && !slow_done;
    wire dma_buf_write = dma_state == D_TAKE && dma_to_buf;
    wire [7:0] mem_byte = dma_line[8*dma_mem[3:0] +: 8];
    wire [13:0] port_entry = dma_busy ? dma_word[14:1] : cpu_addr[15:2];
    wire [31:0] dma_last = dma_mem - 1'b1;
    always_ff @(posedge clk) begin
        if (dma_busy) begin
            if (dma_buf_write) begin
                if (!dma_word[0]) begin
                    if (!dma_buf_addr[0]) buf_even[port_entry][7:0] <= mem_byte;
                    else buf_even[port_entry][15:8] <= mem_byte;
                end else begin
                    if (!dma_buf_addr[0]) buf_odd[port_entry][7:0] <= mem_byte;
                    else buf_odd[port_entry][15:8] <= mem_byte;
                end
            end
        end else if (cpu_buf_write) begin
            if (cpu_wstrb[0]) buf_even[port_entry][7:0] <= cpu_wdata[7:0];
            if (cpu_wstrb[1]) buf_even[port_entry][15:8] <= cpu_wdata[15:8];
            if (cpu_wstrb[2]) buf_odd[port_entry][7:0] <= cpu_wdata[23:16];
            if (cpu_wstrb[3]) buf_odd[port_entry][15:8] <= cpu_wdata[31:24];
        end
        buf_word_q_even <= buf_even[port_entry];
        buf_word_q_odd <= buf_odd[port_entry];
    end
    wire [15:0] dma_word_q = dma_word[0] ? buf_word_q_odd : buf_word_q_even;
    wire [7:0] buf_byte = dma_buf_addr[0] ? dma_word_q[15:8] : dma_word_q[7:0];

    always_ff @(posedge clk) begin
        if (reset) begin
            dma_state <= D_IDLE;
            dma_busy <= 0;
            mem_req <= 0;
            dma_mask <= 0;
            line_loaded <= 0;
        end else begin
            if (mem_ack)
                mem_req <= 0;
            if (reg_write && !dma_busy) case (reg_offset)
                R_DMA_MEM: dma_mem <= cpu_wdata;
                R_DMA_BUF: dma_buf_addr <= cpu_wdata;
                R_DMA_LEN: dma_len <= cpu_wdata;
                R_DMA_OP: begin
                    dma_busy <= 1;
                    dma_to_buf <= cpu_wdata[0];
                    dma_mask <= 0;
                    line_loaded <= 0;
                    dma_state <= cpu_wdata[1] ? D_LINE : D_FETCH;
                end
                default: ;
            endcase
            case (dma_state)
                // One line into dma_line.
                D_LINE: if (!mem_req) begin
                    if (line_loaded) begin
                        dma_busy <= 0;
                        dma_state <= D_IDLE;
                    end else if (master_enable) begin
                        mem_req <= 1;
                        mem_we <= 0;
                        mem_addr <= dma_mem[31:4];
                        line_loaded <= 1;
                    end
                end
                // The next byte: done, or fetch the line it reads from
                // memory, or read it from the buffer.
                D_FETCH: if (!mem_req) begin
                    if (dma_len == 0) begin
                        if (dma_mask != 0)
                            dma_state <= D_FLUSH;
                        else begin
                            dma_busy <= 0;
                            dma_state <= D_IDLE;
                        end
                    end else if (dma_to_buf && !line_loaded) begin
                        if (master_enable) begin
                            mem_req <= 1;
                            mem_we <= 0;
                            mem_addr <= dma_mem[31:4];
                            line_loaded <= 1;
                        end
                    end else
                        dma_state <= D_READ;
                end
                D_READ: dma_state <= D_TAKE;   // the buffer word is read
                D_TAKE: begin
                    if (!dma_to_buf) begin
                        dma_line[8*dma_mem[3:0] +: 8] <= buf_byte;
                        dma_mask[dma_mem[3:0]] <= 1;
                    end
                    dma_mem <= dma_mem + 1'b1;
                    dma_buf_addr <= dma_buf_addr + 1'b1;
                    dma_len <= dma_len - 1'b1;
                    if (dma_mem[3:0] == 4'hf) begin
                        line_loaded <= 0;
                        dma_state <= dma_to_buf ? D_FETCH : D_FLUSH;
                    end else
                        dma_state <= D_FETCH;
                end
                // Write the bytes collected for the line.
                D_FLUSH: if (!mem_req && master_enable) begin
                    mem_req <= 1;
                    mem_we <= 1;
                    mem_addr <= dma_mem[3:0] == 0 ? dma_last[31:4] : dma_mem[31:4];
                    mem_wdata <= dma_line;
                    mem_sel <= dma_mask;
                    dma_mask <= 0;
                    dma_state <= D_FETCH;
                end
                default: ;
            endcase
            if (mem_ack && !mem_we)
                dma_line <= mem_rdata;
        end
    end

    // ---- CPU read data and ready --------------------------------------
    always_ff @(posedge clk) begin
        la_done <= cpu_la_read && la_fast;
        slow_done <= (cache_read || cpu_buf_read) && !slow_done;
    end
    always_comb begin
        cpu_rdata = cpu_region == 4'h0 ? fw_q : cpu_region == 4'h3 ? reg_q :
                    cpu_region == 4'h2 ? cache_q : {buf_word_q_odd, buf_word_q_even};
        if (cpu_wstrb != 0)
            cpu_ready = cpu_valid && (cpu_region != 4'h1 || !dma_busy);
        else if (cpu_region == 4'h0 || cpu_region == 4'h3)
            cpu_ready = cpu_valid && la_done;
        else
            cpu_ready = cpu_valid && slow_done;
    end
endmodule
