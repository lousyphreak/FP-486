// An ATA hard disk on the primary IDE channel, backed by the SD card image
// that sd_disk mounts in slot 0 (HDD.IMG).
//
// Ports: the task file at 1F0h-1F7h (cmd_cyc, dwords 1F0h and 1F4h) and the
// device control / alternate status register at 3F6h (ctrl_cyc, lane 2 of the
// dword 3F4h). Interrupts go to IRQ 14.
//
// The drive behaves like 86Box's IDE hard disk on a 32-bit channel with an
// SFF-8038i bus master (hdc_ide.c and hdc_ide_sff8038i.c at v6.0), which
// rtl/storage/sim/ide_tb.cpp compares it against: the master is the image,
// and an absent slave reads as the master's shadow (status 00h, data FF7Fh).
// Without an image every register reads 7Fh. The test bench lists where the
// drive deliberately differs from 86Box. With the bus master the drive is an
// ATA-4 device: IDENTIFY offers multiword DMA 0-2 and Ultra DMA 0-5, and
// READ DMA and WRITE DMA move their data through ide_busmaster. As in 86Box,
// a DMA command leaves the task file registers as they were.
//
// Geometry: 16 heads and 63 sectors per track, with as many cylinders as fit
// in the image (at most 65,535). LBA is always offered; capacity in IDENTIFY
// is cylinders x 1008, so trailing sectors past the last whole cylinder are
// reachable by LBA only. Images under 1008 sectors leave the drive absent.
//
// Reads go through a 32-sector ring that also serves as a read cache: sector
// x lives in slot x mod 32, the window [win_lo, win_hi) holds valid sectors,
// and the fetch engine reads ahead up to READAHEAD sectors past a command's
// end. Any write invalidates the ring.
//
// Writes collect in a 32-sector buffer and reach the card as one multiple
// block transfer when it fills or the command's data ends; the command ends
// once the card has them. Between commits the drive takes the next sector
// at once, so a PIO write's sectors are reported done (an interrupt, the next
// DRQ) before they are on the card, as with a drive's write cache. A failed
// commit ends the command with UNC. A soft reset during a PIO write still
// commits the sectors already reported done; an aborted WRITE DMA drops its
// uncommitted ones, since none of them was reported.
module ide_disk #(
    parameter int CLOCK_HZ = 100_000_000,
    parameter int READAHEAD = 8
) (
    input  wire         clk, reset,
    input  wire         cmd_cyc, ctrl_cyc, stb, we,
    input  wire         addr,              // cmd_cyc: 0 = 1F0h-1F3h, 1 = 1F4h-1F7h
    input  wire [3:0]   sel,
    input  wire [31:0]  wdata,
    output logic        ack,
    output logic [31:0] rdata,
    output wire         irq,
    // The image: mount samples image_sectors (0 = none); invalidate drops the
    // read cache after the image changed behind the drive's back.
    input  wire         mount, invalidate,
    input  wire [31:0]  image_sectors,
    // Card transfers (see sd_disk): sd_req stays up until sd_accept; then
    // sd_done ends the transfer. lba is relative to the image. The card side
    // addresses the transfer's dwords with sd_buf_addr; sd_buf_rdata follows
    // one cycle after the address.
    output logic        sd_req, sd_write,
    output logic [31:0] sd_lba,
    output logic [5:0]  sd_count,
    input  wire         sd_accept, sd_done,
    input  wire [7:0]   sd_error,
    input  wire [11:0]  sd_buf_addr,
    input  wire         sd_buf_we,
    input  wire [31:0]  sd_buf_wdata,
    output logic [31:0] sd_buf_rdata,
    // Bus master DMA (ide_busmaster). dmarq asks for a transfer in the
    // command's direction (dma_to_drive for WRITE DMA). dma_stb moves 16
    // bits, or 32 with dma_wide (never with dma_last_word), in a clock without
    // a register access; dma_ack follows one clock later, with read data in
    // rdata. dma_pending stays up until the command's last word has moved; a
    // read then completes once dma_flushed shows that the bus master holds
    // none of its data. dma_abort, while dmarq is up, ends the command with
    // ABRT: the PRD table ended first.
    output wire         dmarq, dma_to_drive, dma_last_word, dma_pending,
    input  wire         dma_stb, dma_wide, dma_abort, dma_flushed,
    input  wire [31:0]  dma_wdata,
    output logic        dma_ack,
    // An interrupt update as 86Box makes them: a raise, nIEN cleared, or the
    // other drive selected. The bus master samples irq with it.
    output logic        irq_event,
    // For the test bench: a command step is pending, or a reset is running.
    output wire         busy, resetting
);
    localparam logic [7:0] ERR = 8'h01, DRQ = 8'h08, DSC = 8'h10, DRDY = 8'h40, BSY = 8'h80;
    localparam logic [7:0] ABRT_ERR = 8'h04, IDNF_ERR = 8'h10, UNC_ERR = 8'h40;
    localparam logic [7:0] SRST_CMD = 8'h08, READ = 8'h20, READ_NORETRY = 8'h21, WRITE = 8'h30,
                           WRITE_NORETRY = 8'h31, VERIFY = 8'h40, VERIFY_ONCE = 8'h41, FORMAT = 8'h50,
                           DIAGNOSTICS = 8'h90, SPECIFY = 8'h91, PACKET = 8'ha0, IDENTIFY_PACKET = 8'ha1,
                           READ_MULTIPLE = 8'hc4, WRITE_MULTIPLE = 8'hc5, SET_MULTIPLE = 8'hc6,
                           READ_DMA = 8'hc8, READ_DMA_ALT = 8'hc9, WRITE_DMA = 8'hca, WRITE_DMA_ALT = 8'hcb,
                           STANDBY_NOW = 8'he0, IDLE_NOW = 8'he1, SET_IDLE = 8'he3, CHECK_POWER = 8'he5,
                           SLEEP = 8'he6, IDENTIFY = 8'hec, SET_FEATURES = 8'hef, READ_NATIVE_MAX = 8'hf8;
    localparam int MAX_MULTIPLE = 16;
    localparam int WRITE_BATCH = 32;  // sectors in the write buffer
    localparam logic [26:0] CHS_LIMIT = 27'd16_514_064;      // 16383 x 16 x 63
    // Command steps: a few cycles for the address pipeline, 2 us for the
    // others, 1 ms for a soft reset and 2 ms for diagnostics, as in 86Box.
    localparam int MIN_DELAY = 8;
    localparam int SHORT_DELAY = CLOCK_HZ / 500_000;
    localparam int SRST_DELAY = int'(64'(CLOCK_HZ) * 10_004 / 10_000_000);
    localparam int DIAG_DELAY = CLOCK_HZ / 500;
    localparam logic [8*40-1:0] MODEL = {"FP-486 SD HDD.IMG", {23{" "}}};
    localparam logic [8*8-1:0] FIRMWARE = {"FP486", {3{" "}}};

    // ---- Drive state ---------------------------------------------------
    logic present;                    // an image is mounted (master present)
    logic [31:0] capacity;            // image sectors
    logic [15:0] tracks;
    logic [26:0] full_size;           // tracks x 1008
    logic [7:0] features, secount, sector, status, error, command;
    logic [15:0] cylinder;
    logic [3:0] head;
    logic lba_mode;
    logic [27:0] lba_addr;
    logic cur_dev, irqstat, nien, srst, diag, reset_pending;
    logic [7:0] pos;                  // word in the sector
    logic [1:0] xfer_mode;            // SET FEATURES transfer mode: PIO, -, multiword DMA, Ultra DMA
    logic [2:0] xfer_sub;
    logic [4:0] blocksize, blockcount;
    logic [8:0] cfg_spt;
    logic [4:0] cfg_hpc;
    logic params_specified;
    logic [15:0] spec_cyl;
    logic [27:0] spec_cap;

    // Command steps.
    typedef enum logic [2:0] {P_IDLE, P_DELAY, P_READ_WAIT, P_WRITE, P_FORMAT, P_DIVIDE, P_MOUNT,
                              P_DMA_END} phase_t;
    phase_t phase;
    logic [15:0] delay;
    logic first_sector;
    logic [23:0] reset_count;
    logic cmd_pending;
    logic [7:0] cmd_value;
    assign busy = phase != P_IDLE || cmd_pending;
    assign resetting = reset_count != 0;
    assign irq = present && !cur_dev && irqstat && !nien;

    wire is_read_cmd = command == READ || command == READ_NORETRY || command == READ_MULTIPLE;
    wire is_write_cmd = command == WRITE || command == WRITE_NORETRY || command == WRITE_MULTIPLE;
    wire is_dma_write = command == WRITE_DMA || command == WRITE_DMA_ALT;
    wire is_dma = command == READ_DMA || command == READ_DMA_ALT || is_dma_write;
    // A DMA command's sectors still to move, including the current one, and
    // whether words remain.
    logic [8:0] dma_left;
    logic dma_phase;
    assign dmarq = present && status[3] && is_dma && dma_phase && phase == P_IDLE && !cmd_pending;
    assign dma_to_drive = is_dma_write;
    assign dma_pending = dma_phase;
    wire read_drq = present && !cur_dev && status[3] && (is_read_cmd || command == IDENTIFY);
    wire write_drq = present && !cur_dev && status[3] && (is_write_cmd || command == FORMAT);
    wire regs_writable = present && !status[7] && !status[3];

    // ---- Sector address ------------------------------------------------
    // ((cylinder x heads + head) x sectors + sector - 1), or the LBA register,
    // three cycles after the task file settles.
    logic [20:0] chs_cyl_heads;
    logic [29:0] chs_track;
    logic [7:0] sector_offset_q;
    logic lba_mode_q, lba_mode_qq;
    logic [27:0] lba_q, lba_qq;
    logic [31:0] cur_lba, track_lba;
    always_ff @(posedge clk) begin
        chs_cyl_heads <= cylinder * cfg_hpc + 21'(head);
        sector_offset_q <= sector == 0 ? 8'd0 : sector - 8'd1;
        lba_mode_q <= lba_mode;
        lba_q <= lba_addr;
        chs_track <= chs_cyl_heads * cfg_spt;
        lba_mode_qq <= lba_mode_q;
        lba_qq <= lba_q;
        cur_lba <= lba_mode_qq ? {4'b0, lba_qq} : {2'b0, chs_track} + 32'(sector_offset_q);
        track_lba <= lba_mode_qq ? {4'b0, lba_qq} : {2'b0, chs_track};
    end
    wire [8:0] count = secount == 0 ? 9'd256 : {1'b0, secount};
    wire range_bad = {1'b0, cur_lba} + 33'(count) > {1'b0, capacity};

    // ---- Divider (cylinders at mount and after SPECIFY) -----------------
    logic [31:0] div_quotient, div_remainder;
    logic [12:0] div_divisor;
    logic [5:0] div_step;
    wire [32:0] div_trial = {div_remainder, div_quotient[31]} - {20'b0, div_divisor};

    // ---- Ring and write buffer ------------------------------------------
    // Two 16-bit banks so that a 32-bit access may start on any word.
    (* ram_style = "block" *) logic [15:0] ring_even [0:4095];
    (* ram_style = "block" *) logic [15:0] ring_odd [0:4095];
    logic [15:0] ring_even_q, ring_odd_q;
    // The write buffer is a ring of 32 sectors too: the sectors waiting
    // for the card are wb_count from slot wb_lo on, for LBA wb_lba on, and
    // the host writes the slot after them.
    (* ram_style = "block" *) logic [15:0] wbuf_even [0:4095];
    (* ram_style = "block" *) logic [15:0] wbuf_odd [0:4095];
    logic [4:0] wb_lo, write_from;
    logic [5:0] wb_count, write_count;
    logic [31:0] wb_lba;
    logic wb_recheck;
    logic [31:0] data_lba;            // sector the host transfers
    logic [31:0] win_lo, win_hi, target;
    // win_hi - win_lo, at most 32, kept separately to spare the window
    // checks their 32-bit subtractions.
    logic [5:0] win_size;
    logic [4:0] fetch_lo;
    logic [4:0] fetch_k;
    logic inflight, stale, read_fault, active_read, drop_pending;
    logic [31:0] drop_at;
    logic port_busy, port_write, write_owned, write_want, write_zero;
    logic [31:0] write_lba, format_lba;
    logic [8:0] format_left;
    logic format_failed;
    logic [1:0] div_post;
    wire [31:0] into_window = data_lba - win_lo;
    // READ MULTIPLE commits a whole block to the host on one DRQ. A
    // partial cache hit must wait for the rest before raising IRQ14.
    wire [31:0] ahead = win_hi - data_lba;
    wire [4:0] read_block = command != READ_MULTIPLE ? 5'd1 :
                            count < 9'(blocksize) ? count[4:0] : blocksize;
    wire available = into_window < 32'(win_size) && ahead[5:0] >= 6'(read_block);
    wire in_reach = into_window <= 32'(win_size) + (inflight && !stale ? 32'(fetch_k) : 32'd0);

    // Host side: read the word at pos and the one after it.
    wire [6:0] host_index = pos[7:1];
    wire [11:0] ring_even_addr = {data_lba[4:0], host_index + 7'(pos[0])};
    wire [11:0] ring_odd_addr = {data_lba[4:0], host_index};
    always_ff @(posedge clk) begin
        ring_even_q <= ring_even[ring_even_addr];
        ring_odd_q <= ring_odd[ring_odd_addr];
    end
    // Card side: fetch_lo is the first slot of the transfer, read or write.
    wire [11:0] ring_fill_addr = {fetch_lo, 7'b0} + sd_buf_addr;
    always_ff @(posedge clk) begin
        if (sd_buf_we && port_busy && !port_write) begin
            ring_even[ring_fill_addr] <= sd_buf_wdata[15:0];
            ring_odd[ring_fill_addr] <= sd_buf_wdata[31:16];
        end
        if (write_zero)
            sd_buf_rdata <= 32'd0;
        else
            sd_buf_rdata <= {wbuf_odd[ring_fill_addr], wbuf_even[ring_fill_addr]};
    end

    // ---- Fetch engine --------------------------------------------------
    wire [5:0] room = !active_read ? 6'd32 : ahead <= 32 ? 6'd32 - 6'(ahead) : 6'd0;
    wire [31:0] want = target > win_hi ? target - win_hi : 32'd0;
    wire [5:0] want16 = want >= 16 ? 6'd16 : 6'(want);
    wire [5:0] fetch_now = room < want16 ? room : want16;
    // Fetch as much as wanted, up to 16 sectors, once the ring has room for
    // it. (A read waiting for win_hi always finds room: nothing is ahead.)
    wire fetch_go = !port_busy && !write_want && !read_fault && fetch_now != 0 && fetch_now == want16;

    // ---- Identify ------------------------------------------------------
    wire [15:0] default_cyl = full_size <= CHS_LIMIT ? tracks : 16'd16383;
    wire [26:0] default_cap = full_size <= CHS_LIMIT ? full_size : CHS_LIMIT;
    function automatic logic [15:0] identify_word(input logic [7:0] w);
        case (w)
            0: return 16'h0040;
            1: return default_cyl;
            3: return 16'd16;
            6: return 16'd63;
            10, 11, 12, 13, 14, 15, 16, 17, 18, 19: return 16'h2020;
            20: return 16'd3;
            21: return 16'd32;
            23, 24, 25, 26: return FIRMWARE[16*(26 - w) +: 16];
            27, 28, 29, 30, 31, 32, 33, 34, 35, 36, 37, 38, 39, 40, 41, 42, 43, 44, 45, 46:
                return MODEL[16*(46 - w) +: 16];
            47: return 16'h8000 | 16'(MAX_MULTIPLE);
            48: return 16'h0001;
            49: return 16'h0f00;
            50: return 16'h4000;
            51: return 16'h0200;
            52: return 16'd120;
            53: return 16'h0007;
            54: return params_specified ? spec_cyl : default_cyl;
            55: return params_specified ? 16'(cfg_hpc) : 16'd16;
            56: return params_specified ? 16'(cfg_spt) : 16'd63;
            57: return params_specified ? spec_cap[15:0] : default_cap[15:0];
            58: return params_specified ? {4'b0, spec_cap[27:16]} : {5'b0, default_cap[26:16]};
            59: return blocksize != 0 ? 16'h0100 | 16'(blocksize) : 16'h0000;
            60: return full_size[15:0];
            61: return {5'b0, full_size[26:16]};
            63: return {xfer_mode == 2'd2 ? 8'(1 << xfer_sub) : 8'h00, 8'h07};
            64: return 16'h0003;
            65, 66, 67, 68: return 16'd120;
            80: return 16'h007e;
            81: return 16'h0019;
            83, 84, 87: return 16'h4000;
            88: return {xfer_mode == 2'd3 ? 8'(1 << xfer_sub) : 8'h00, 8'h3f};
            93: return 16'h601b;
            default: return 16'h0000;
        endcase
    endfunction

    // ---- Register reads ------------------------------------------------
    wire [7:0] drive_head = {1'b1, lba_mode, 1'b1, cur_dev, head};
    wire [7:0] shown_status = !present ? 8'h7f : cur_dev ? 8'h00 : status;
    function automatic logic [7:0] register_byte(input logic [2:0] r);
        if (!present)
            return 8'h7f;
        case (r)
            1: return error;
            2: return secount;
            3: return sector;
            4: return cylinder[7:0];
            5: return cylinder[15:8];
            6: return drive_head;
            7: return shown_status;
            default: return 8'hff;
        endcase
    endfunction

    // A bus master transfer takes the data path of a register access at
    // 1F0h, in a clock without one.
    wire cpu_access = (cmd_cyc || ctrl_cyc) && stb;
    wire dma_go = dma_stb && dmarq && !cpu_access;
    wire host_ctrl = ctrl_cyc && !dma_go;
    wire host_addr = !dma_go && addr;
    wire host_we = dma_go ? dma_to_drive : we;
    wire [3:0] host_sel = !dma_go ? sel : dma_wide ? 4'b1111 : 4'b0011;
    wire [31:0] host_wdata = dma_go ? dma_wdata : wdata;
    assign dma_last_word = pos == 8'd255;

    // Data lanes of an access at 1F0h: 32 bits for all lanes, else 16 or 8.
    wire data_access = (cmd_cyc && stb && !addr && sel[0]) || dma_go;
    wire [3:0] data_lanes = !data_access ? 4'b0000 : &host_sel ? 4'b1111 : host_sel[1] ? 4'b0011 : 4'b0001;
    wire two_words = data_lanes == 4'b1111;
    wire [8:0] pos_next = {1'b0, pos} + (two_words ? 9'd2 : 9'd1);
    logic ring_read, ring_wide, ring_odd_start;
    logic [31:0] read_hold;
    always_comb begin
        rdata = read_hold;
        if (ring_read) begin
            rdata[15:0] = ring_odd_start ? ring_odd_q : ring_even_q;
            if (ring_wide)
                rdata[31:16] = ring_odd_start ? ring_even_q : ring_odd_q;
        end
    end

    // Host writes: a 16-bit access, or a 32-bit one on either word.
    wire wbuf_write = !reset && (cpu_access || dma_go) && !host_ctrl && host_we && !host_addr &&
                      data_access && (write_drq || dma_go);
    wire [4:0] wb_slot = wb_lo + wb_count[4:0];
    wire [15:0] wb_word = data_lanes[1] ? host_wdata[15:0] : {2{host_wdata[7:0]}};
    wire [6:0] wb_even_index = two_words && pos[0] ? host_index + 1'b1 : host_index;
    always_ff @(posedge clk) begin
        if (wbuf_write && (two_words || !pos[0]))
            wbuf_even[{wb_slot, wb_even_index}] <= two_words && pos[0] ? host_wdata[31:16] :
                                                   two_words ? host_wdata[15:0] : wb_word;
        if (wbuf_write && (two_words || pos[0]))
            wbuf_odd[{wb_slot, host_index}] <= two_words && !pos[0] ? host_wdata[31:16] :
                                               two_words ? host_wdata[15:0] : wb_word;
    end

    // Next CHS or LBA sector after a transfer.
    task automatic next_sector();
        logic [8:0] s;
        logic [4:0] h;
        if (lba_mode)
            lba_addr <= lba_addr + 1'b1;
        else begin
            s = {1'b0, sector} + 9'd1;
            h = {1'b0, head} + 5'd1;
            if ({1'b0, s} == {1'b0, cfg_spt} + 10'd1) begin
                sector <= 8'd1;
                if (h == cfg_hpc) begin
                    head <= 4'd0;
                    cylinder <= cylinder + 1'b1;
                end else
                    head <= h[3:0];
            end else
                sector <= s[7:0];
        end
    endtask

    // 86Box updates the bus master's interrupt bit on each raise.
    task automatic raise_irq();
        irqstat <= 1;
        irq_event <= 1;
    endtask

    task automatic fail(input logic [7:0] code);
        status <= DRDY | ERR | DSC;
        error <= code;
        pos <= 0;
        raise_irq();
        phase <= P_IDLE;
        active_read <= 0;
        dma_phase <= 0;
    endtask

    task automatic finish();
        status <= DRDY | DSC;
        raise_irq();
        phase <= P_IDLE;
    endtask

    task automatic signature();
        secount <= 8'd1;
        sector <= 8'd1;
        cylinder <= 16'd0;
        head <= 4'd0;
    endtask

    task automatic wait_for(input int cycles);
        phase <= P_DELAY;
        delay <= 16'(cycles);
    endtask

    // Drop the read cache. An in-flight fetch finishes but is discarded.
    task automatic drop_window(input logic [31:0] at);
        drop_pending <= 1;
        drop_at <= at;
    endtask

    // Send n sectors of the write buffer from wb_lo on to the card, for lba
    // on. The command waits in P_WRITE.
    task automatic commit_batch(input logic [5:0] n, input logic [31:0] lba);
        write_lba <= lba;
        write_count <= n;
        write_from <= wb_lo;
        write_zero <= 0;
        write_want <= 1;
        write_owned <= 1;
        wb_lo <= wb_lo + n[4:0];
        wb_lba <= lba + 32'(n);
        wb_count <= 0;
        phase <= P_WRITE;
    endtask

    // A PIO write's sector is done: the interrupt (once per block for WRITE
    // MULTIPLE) and the next sector's DRQ.
    task automatic sector_written();
        if (command != WRITE_MULTIPLE || blockcount + 1'b1 >= blocksize || secount == 1) begin
            raise_irq();
            blockcount <= 0;
        end else
            blockcount <= blockcount + 1'b1;
        secount <= secount - 1'b1;
        phase <= P_IDLE;
        if (secount != 1) begin
            status <= DRQ | DRDY | DSC;
            pos <= 0;
            next_sector();
        end else
            status <= DRDY | DSC;
    endtask

    // Abandon a command step (soft reset, diagnostics). A PIO write's
    // buffered sectors were reported done, so they still go to the card; a
    // commit already asked for stays too.
    task automatic abort_command();
        phase <= P_IDLE;
        write_owned <= 0;
        wb_recheck <= 0;
        if (write_zero)
            write_want <= 0;
        if (wb_count != 0 && !is_dma) begin
            write_lba <= wb_lba;
            write_count <= wb_count;
            write_from <= wb_lo;
            write_zero <= 0;
            write_want <= 1;
            wb_lo <= wb_lo + wb_count[4:0];
        end
        wb_count <= 0;
        active_read <= 0;
        dma_phase <= 0;
    endtask

    always_ff @(posedge clk) begin
        ack <= cpu_access && !reset;
        dma_ack <= dma_go && !reset;
        irq_event <= 0;
        ring_read <= 0;
        if (reset) begin
            dma_phase <= 0;
            present <= 0;
            capacity <= 0;
            phase <= P_IDLE;
            cmd_pending <= 0;
            reset_count <= 0;
            irqstat <= 0;
            cur_dev <= 0;
            nien <= 0;
            srst <= 0;
            inflight <= 0;
            stale <= 0;
            port_busy <= 0;
            write_want <= 0;
            write_owned <= 0;
            write_zero <= 0;
            wb_count <= 0;
            wb_recheck <= 0;
            sd_req <= 0;
            active_read <= 0;
            read_fault <= 0;
            drop_pending <= 0;
            win_lo <= 0;
            win_hi <= 0;
            win_size <= 0;
            target <= 0;
        end else begin
            // ---- Card port and read window ----
            if (sd_accept)
                sd_req <= 0;
            if (sd_done && port_busy) begin
                port_busy <= 0;
                if (!port_write) begin
                    inflight <= 0;
                    stale <= 0;
                    if (!stale && !drop_pending) begin
                        if (sd_error != 0)
                            read_fault <= 1;
                        else begin
                            win_hi <= win_hi + 32'(fetch_k);
                            win_size <= win_size + 6'(fetch_k);
                        end
                    end
                end else if (write_owned && phase == P_WRITE && wb_recheck) begin
                    // The sectors before one that did not follow them; now
                    // that one.
                    write_owned <= 0;
                    wb_recheck <= 0;
                    if (sd_error != 0)
                        fail(UNC_ERR);
                    else
                        wait_for(1);
                end else if (write_owned && phase == P_WRITE && is_dma) begin
                    write_owned <= 0;
                    phase <= P_IDLE;
                    if (dma_left != 0) begin
                        status <= DRQ | DRDY | DSC;
                        pos <= 0;
                    end else
                        finish();
                    if (sd_error != 0)
                        fail(UNC_ERR);
                end else if (write_owned && phase == P_WRITE) begin
                    write_owned <= 0;
                    sector_written();
                    if (sd_error != 0)
                        fail(UNC_ERR);
                end else if (write_owned && phase == P_FORMAT) begin
                    write_owned <= 0;
                    if (sd_error != 0)
                        format_failed <= 1;
                end
            end
            if (drop_pending) begin
                // Requested below in an earlier cycle; a request made in this
                // cycle sets drop_pending again.
                drop_pending <= 0;
                win_lo <= drop_at;
                win_hi <= drop_at;
                win_size <= 0;
                read_fault <= 0;
                if (inflight && !(sd_done && port_busy && !port_write))
                    stale <= 1;
            end else if (!port_busy) begin
                if (write_want) begin
                    write_want <= 0;
                    port_busy <= 1;
                    port_write <= 1;
                    sd_req <= 1;
                    sd_write <= 1;
                    sd_lba <= write_lba;
                    sd_count <= write_count;
                    fetch_lo <= write_from;
                end else if (fetch_go) begin
                    port_busy <= 1;
                    port_write <= 0;
                    inflight <= 1;
                    sd_req <= 1;
                    sd_write <= 0;
                    sd_lba <= win_hi;
                    sd_count <= fetch_now;
                    fetch_lo <= win_hi[4:0];
                    fetch_k <= fetch_now[4:0];
                    if (win_size + fetch_now > 32) begin
                        win_lo <= win_hi + 32'(fetch_now) - 32;
                        win_size <= 6'd32 - fetch_now;
                    end
                end
            end

            // ---- Soft reset and diagnostics timer ----
            // Before the bus access, which may end or restart it.
            if (reset_count != 0) begin
                reset_count <= reset_count - 1'b1;
                if (reset_count == 1) begin
                    cur_dev <= 0;
                    status <= DRDY | DSC;
                    reset_pending <= 0;
                    if (diag) begin
                        diag <= 0;
                        raise_irq();
                    end
                end
            end

            // ---- Bus access ----
            if (cpu_access || dma_go) begin
                read_hold <= 32'hffff_ffff;
                if (host_ctrl) begin
                    if (!host_we)
                        read_hold[23:16] <= shown_status;
                    else if (sel[2] && present) begin
                        diag <= 0;
                        if (wdata[18] && !srst) begin
                            abort_command();
                            if (!cur_dev) begin
                                status <= BSY;
                                error <= 8'd1;
                            end
                        end else if (!wdata[18] && srst) begin
                            abort_command();
                            signature();
                            error <= 8'd1;
                            if (!cur_dev) begin
                                status <= BSY;
                                reset_pending <= 1;
                                reset_count <= 24'(SRST_DELAY);
                            end else begin
                                status <= DRDY | DSC;
                                cur_dev <= 0;
                            end
                        end
                        srst <= wdata[18];
                        nien <= wdata[17];
                        if (nien && !wdata[17])
                            irq_event <= 1;
                    end
                end else if (!host_we) begin
                    for (int lane = 0; lane < 4; lane++)
                        if (host_sel[lane] && !data_lanes[lane]) begin
                            read_hold[8*lane +: 8] <= register_byte({host_addr, 2'(lane)});
                            if (host_addr && lane == 3 && !cur_dev)
                                irqstat <= 0;
                        end
                    if (data_access) begin
                        if ((!present || cur_dev) && !dma_go)
                            read_hold <= 32'hff7f_ff7f;
                        else if (read_drq || dma_go) begin
                            if (command == IDENTIFY)
                                read_hold <= {identify_word(pos + 8'd1), identify_word(pos)};
                            else begin
                                ring_read <= 1;
                                ring_wide <= two_words;
                                ring_odd_start <= pos[0];
                            end
                            pos <= pos_next[7:0];
                            if (pos_next[8]) begin
                                pos <= 0;
                                status <= DRDY | DSC;
                                if (is_dma) begin
                                    // The next sector, or the bus master's
                                    // last data, before the interrupt.
                                    data_lba <= data_lba + 1'b1;
                                    dma_left <= dma_left - 1'b1;
                                    status <= BSY | DRDY | DSC;
                                    if (dma_left != 1)
                                        phase <= P_READ_WAIT;
                                    else begin
                                        active_read <= 0;
                                        dma_phase <= 0;
                                        phase <= P_DMA_END;
                                    end
                                end else if (is_read_cmd) begin
                                    secount <= secount - 1'b1;
                                    if (secount != 1) begin
                                        next_sector();
                                        data_lba <= data_lba + 1'b1;
                                        if (blockcount != 0) begin
                                            // Keep DRQ asserted across sectors of the same PIO block.
                                            blockcount <= blockcount - 1'b1;
                                            status <= DRQ | DRDY | DSC;
                                        end else begin
                                            status <= BSY | DRDY | DSC;
                                            wait_for(MIN_DELAY);
                                        end
                                    end else
                                        active_read <= 0;
                                end
                            end
                        end
                    end
                end else begin
                    // Register writes, lowest lane first; the command register
                    // is written in the next cycle.
                    if (!host_addr) begin
                        if (host_sel[1] && !data_lanes[1] && regs_writable)
                            features <= host_wdata[15:8];
                        if (host_sel[2] && !data_lanes[2] && regs_writable)
                            secount <= host_wdata[23:16];
                        if (host_sel[3] && !data_lanes[3] && regs_writable) begin
                            sector <= host_wdata[31:24];
                            lba_addr[7:0] <= host_wdata[31:24];
                        end
                        if (data_access && (write_drq || dma_go)) begin
                            // The data goes to the buffer (wbuf_write).
                            pos <= pos_next[7:0];
                            if (pos_next[8]) begin
                                pos <= 0;
                                status <= BSY;
                                if (is_dma) begin
                                    // Commit when the buffer is full or
                                    // the data ends, else take the next
                                    // sector.
                                    dma_left <= dma_left - 1'b1;
                                    if (wb_count == 6'(WRITE_BATCH - 1) || dma_left == 1) begin
                                        commit_batch(wb_count + 1'b1, wb_lba);
                                        if (dma_left == 1)
                                            dma_phase <= 0;
                                    end else begin
                                        wb_count <= wb_count + 1'b1;
                                        status <= DRQ | DRDY | DSC;
                                    end
                                end else
                                    wait_for(MIN_DELAY);
                            end
                        end
                    end else if (present) begin
                        if (host_sel[0] && regs_writable) begin
                            cylinder[7:0] <= wdata[7:0];
                            lba_addr[15:8] <= wdata[7:0];
                        end
                        if (sel[1] && regs_writable) begin
                            cylinder[15:8] <= wdata[15:8];
                            lba_addr[23:16] <= wdata[15:8];
                        end
                        if (sel[2]) begin
                            if (wdata[20] != cur_dev && reset_pending) begin
                                // Selecting the other drive ends a reset at once.
                                cur_dev <= wdata[20];
                                status <= DRDY | DSC;
                                error <= 8'd1;
                                signature();
                                reset_pending <= 0;
                                reset_count <= 0;
                                diag <= 0;
                                abort_command();
                            end else begin
                                cur_dev <= wdata[20];
                                if (wdata[20] != cur_dev)
                                    irq_event <= 1;
                                if (regs_writable) begin
                                    head <= wdata[19:16];
                                    lba_mode <= wdata[22];
                                    lba_addr[27:24] <= wdata[19:16];
                                end
                            end
                        end
                        if (sel[3]) begin
                            cmd_pending <= 1;
                            cmd_value <= wdata[31:24];
                        end
                    end
                end
            end

            // ---- Command register ----
            if (cmd_pending) begin
                cmd_pending <= 0;
                if (present && !status[7] && !status[3] && (!cur_dev || cmd_value == DIAGNOSTICS)) begin
                    if (!cur_dev)
                        irqstat <= 0;
                    command <= cmd_value;
                    error <= 0;
                    first_sector <= 1;
                    phase <= P_IDLE;
                    casez (cmd_value)
                        8'h1?, 8'h7?: begin
                            status <= DRDY | BSY;
                            wait_for(SHORT_DELAY);
                        end
                        SRST_CMD: begin
                            status <= DRDY;
                            wait_for(SHORT_DELAY);
                        end
                        READ, READ_NORETRY, READ_MULTIPLE, READ_DMA, READ_DMA_ALT, WRITE_DMA, WRITE_DMA_ALT,
                        VERIFY, VERIFY_ONCE, READ_NATIVE_MAX, SPECIFY, PACKET: begin
                            blockcount <= 0;
                            status <= BSY;
                            wait_for(SHORT_DELAY);
                        end
                        WRITE, WRITE_NORETRY, WRITE_MULTIPLE, FORMAT: begin
                            blockcount <= 0;
                            status <= cmd_value == FORMAT ? DRQ : DRQ | DSC | DRDY;
                            pos <= 0;
                            drop_window(target);
                        end
                        IDENTIFY, SET_FEATURES, IDENTIFY_PACKET, SET_MULTIPLE, 8'h00, STANDBY_NOW, IDLE_NOW,
                        SET_IDLE, CHECK_POWER, SLEEP: begin
                            status <= BSY;
                            wait_for(MIN_DELAY);
                        end
                        DIAGNOSTICS: begin
                            cur_dev <= 0;
                            signature();
                            status <= BSY;
                            error <= 8'd1;
                            diag <= 1;
                            reset_pending <= 1;
                            reset_count <= 24'(DIAG_DELAY);
                            abort_command();
                        end
                        default: begin
                            status <= DRDY | ERR | DSC;
                            error <= ABRT_ERR;
                            raise_irq();
                        end
                    endcase
                end
            end

            // ---- Command steps ----
            case (phase)
                P_DELAY: begin
                    if (delay > 1)
                        delay <= delay - 1'b1;
                    else casez (command)
                        8'h1?: finish();
                        8'h7?: begin
                            if (!lba_mode && cylinder >= tracks)
                                fail(IDNF_ERR);
                            else
                                finish();
                        end
                        SRST_CMD: begin
                            error <= 8'd1;
                            signature();
                            finish();
                        end
                        8'h00, STANDBY_NOW, IDLE_NOW, SET_IDLE: finish();
                        CHECK_POWER, SLEEP: begin
                            secount <= 8'hff;
                            finish();
                        end
                        READ, READ_NORETRY, READ_MULTIPLE, READ_DMA, READ_DMA_ALT: begin
                            if (command == READ_MULTIPLE && blocksize == 0)
                                fail(ABRT_ERR);
                            else if (range_bad)
                                fail(IDNF_ERR);
                            else begin
                                if (first_sector) begin
                                    first_sector <= 0;
                                    data_lba <= cur_lba;
                                    active_read <= 1;
                                    dma_left <= count;
                                    dma_phase <= is_dma;
                                    target <= {1'b0, cur_lba} + 33'(count) + 33'(READAHEAD) > {1'b0, capacity} ?
                                              capacity : cur_lba + 32'(count) + 32'(READAHEAD);
                                end
                                phase <= P_READ_WAIT;
                            end
                        end
                        // A sector of a PIO write is in the buffer's next
                        // slot. It joins the buffered ones if it follows
                        // them (CHS sector 0 does not), else they go first.
                        WRITE, WRITE_NORETRY, WRITE_MULTIPLE: begin
                            if (wb_count != 0 && (range_bad || cur_lba != wb_lba + 32'(wb_count))) begin
                                commit_batch(wb_count, wb_lba);
                                wb_recheck <= 1;
                            end else if (command == WRITE_MULTIPLE && blocksize == 0)
                                fail(ABRT_ERR);
                            else if (range_bad)
                                fail(IDNF_ERR);
                            else if (wb_count == 6'(WRITE_BATCH - 1) || secount == 1)
                                commit_batch(wb_count + 1'b1, wb_count == 0 ? cur_lba : wb_lba);
                            else begin
                                if (wb_count == 0)
                                    wb_lba <= cur_lba;
                                wb_count <= wb_count + 1'b1;
                                sector_written();
                            end
                        end
                        WRITE_DMA, WRITE_DMA_ALT: begin
                            if (range_bad)
                                fail(IDNF_ERR);
                            else begin
                                wb_lba <= cur_lba;
                                dma_left <= count;
                                dma_phase <= 1;
                                pos <= 0;
                                status <= DRQ | DRDY | DSC;
                                drop_window(target);
                                phase <= P_IDLE;
                            end
                        end
                        VERIFY, VERIFY_ONCE: begin
                            pos <= 0;
                            finish();
                        end
                        FORMAT: begin
                            format_lba <= track_lba;
                            format_left <= {1'b0, secount};
                            format_failed <= 0;
                            write_zero <= 1;
                            phase <= P_FORMAT;
                        end
                        SPECIFY: begin
                            cfg_spt <= count;
                            cfg_hpc <= {1'b0, head} + 5'd1;
                            params_specified <= 1;
                            div_quotient <= {5'b0, full_size <= CHS_LIMIT ? full_size : CHS_LIMIT};
                            div_remainder <= 0;
                            div_divisor <= 13'(count) * (13'(head) + 13'd1);
                            div_step <= 32;
                            div_post <= 0;
                            phase <= P_DIVIDE;
                        end
                        SET_MULTIPLE: begin
                            if (secount < 2 || secount > 8'(MAX_MULTIPLE))
                                fail(ABRT_ERR);
                            else begin
                                blocksize <= secount[4:0];
                                finish();
                            end
                        end
                        // Transfer modes: PIO 0-4, multiword DMA 0-2, Ultra
                        // DMA 0-5. IDENTIFY shows a selected DMA mode.
                        SET_FEATURES: begin
                            if (features == 8'h03 && ((secount[7:3] == 0 && secount[2:0] <= 1) ||
                                                      (secount[7:3] == 1 && secount[2:0] <= 4))) begin
                                xfer_mode <= 2'd0;
                                finish();
                            end else if (features == 8'h03 && ((secount[7:3] == 4 && secount[2:0] <= 2) ||
                                                               (secount[7:3] == 8 && secount[2:0] <= 5))) begin
                                xfer_mode <= secount[6] ? 2'd3 : 2'd2;
                                xfer_sub <= secount[2:0];
                                finish();
                            end else if (features == 8'h5d || features == 8'h5e || features == 8'h66 ||
                                         features == 8'hcc || features == 8'hdd || features == 8'hde)
                                finish();
                            else
                                fail(ABRT_ERR);
                        end
                        READ_NATIVE_MAX: begin
                            if (lba_mode) begin
                                head <= 4'(full_size - 1'b1 >> 24);
                                cylinder <= 16'(full_size - 1'b1 >> 8);
                                sector <= 8'(full_size - 1'b1);
                            end else begin
                                head <= 4'd15;
                                cylinder <= tracks - 1'b1;
                                sector <= 8'd63;
                            end
                            finish();
                        end
                        IDENTIFY: begin
                            pos <= 0;
                            status <= DRQ | DRDY | DSC;
                            raise_irq();
                            phase <= P_IDLE;
                        end
                        default: fail(ABRT_ERR);
                    endcase
                end

                P_READ_WAIT: begin
                    if (available) begin
                        pos <= 0;
                        status <= DRQ | DRDY | DSC;
                        phase <= P_IDLE;
                        if (!is_dma)
                            raise_irq();
                        blockcount <= read_block - 1'b1;
                    end else if (read_fault) begin
                        read_fault <= 0;
                        fail(UNC_ERR);
                    end else if (!in_reach)
                        drop_window(data_lba);
                end

                // A read completes once the bus master has written its data.
                P_DMA_END: if (dma_flushed)
                    finish();

                P_DIVIDE, P_MOUNT: begin
                    if (div_step != 0) begin
                        div_step <= div_step - 1'b1;
                        div_quotient <= {div_quotient[30:0], !div_trial[32]};
                        div_remainder <= div_trial[32] ? {div_remainder[30:0], div_quotient[31]} : div_trial[31:0];
                    end else begin
                        div_post <= div_post + 1'b1;
                        if (phase == P_DIVIDE) begin
                            if (div_post == 0) begin
                                spec_cyl <= div_quotient[15:0];
                                spec_cap <= div_quotient[15:0] * div_divisor;
                            end else begin
                                command <= 0;
                                error <= 8'd1;
                                finish();
                            end
                        end else begin
                            if (div_post == 0)
                                tracks <= div_quotient > 65535 ? 16'hffff : div_quotient[15:0];
                            else begin
                                full_size <= {1'b0, tracks, 10'b0} - {7'b0, tracks, 4'b0};
                                present <= capacity >= 1008;
                                phase <= P_IDLE;
                            end
                        end
                    end
                end

                // Formatting zeroes the track's sectors one at a time,
                // skipping those past the image.
                P_FORMAT: begin
                    if (!write_owned && !write_want) begin
                        if (format_left == 0) begin
                            if (format_failed)
                                fail(UNC_ERR);
                            else
                                finish();
                        end else begin
                            format_left <= format_left - 1'b1;
                            format_lba <= format_lba + 1'b1;
                            if (format_lba < capacity) begin
                                write_lba <= format_lba;
                                write_count <= 1;
                                write_want <= 1;
                                write_owned <= 1;
                            end
                        end
                    end
                end

                default: ;
            endcase

            // The bus master's PRD table ended before the command's data.
            if (dma_abort && dmarq) begin
                abort_command();
                fail(ABRT_ERR);
            end

            if (invalidate)
                drop_window(target);

            if (mount) begin
                present <= 0;
                capacity <= image_sectors;
                drop_window(0);
                target <= 0;
                write_zero <= 0;
                active_read <= 0;
                abort_command();
                write_want <= 0;
                wb_count <= 0;
                cmd_pending <= 0;
                reset_count <= 0;
                reset_pending <= 0;
                diag <= 0;
                features <= 0;
                status <= DRDY | DSC;
                error <= 8'd1;
                signature();
                lba_mode <= 0;
                lba_addr <= 0;
                cur_dev <= 0;
                irqstat <= 0;
                nien <= 0;
                srst <= 0;
                pos <= 0;
                command <= 0;
                blocksize <= 5'(MAX_MULTIPLE);
                blockcount <= 0;
                xfer_mode <= 2'd0;
                xfer_sub <= 3'd0;
                cfg_spt <= 9'd63;
                cfg_hpc <= 5'd16;
                params_specified <= 0;
                div_quotient <= image_sectors;
                div_remainder <= 0;
                div_divisor <= 13'd1008;
                div_step <= 32;
                div_post <= 0;
                phase <= P_MOUNT;
            end
        end
    end
endmodule
