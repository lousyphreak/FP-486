// An AT floppy controller at 3F0h-3F7h with drive A: backed by the SD card
// image that sd_disk mounts in slot 1 (FDD.IMG). Interrupts go to IRQ 6 and
// transfers use DMA channel 2.
//
// The controller behaves like QEMU's isa-fdc (hw/block/fdc.c at v9.2.0, an
// Intel 82078 in AT mode with two drive lines), which rtl/io/sim/fdc_tb.cpp
// compares it against, quirks included: one 512-byte FIFO holds commands,
// results and sector data; every sector is 512 bytes whatever N says; READ
// ID answers after 20 ms; FORMAT TRACK only sets the sectors per track; and
// 3F0h and 3F6h are not decoded (3F6h belongs to the IDE channel). Drive B:
// is an empty line. The medium's geometry comes from QEMU's format table
// with the drive type a 2.88 MB drive, which QEMU picks for a drive that
// starts empty, as this one does until the BIOS mounts FDD.IMG.
//
// Where QEMU finishes a DMA transfer in one call when the DMA controller
// runs, this controller moves one byte per DACK and stops at terminal count,
// so it reads a sector before it asks for DMA and cannot know in advance that
// a transfer will end inside a sector. The test bench lists what follows.
//
// Each byte of a wide access is a register access of its own, lowest port
// first. A register access waits while the controller reads or writes the
// card (a non-DMA data read or write, or a DMA sector in progress).
module fdc #(
    parameter int CLOCK_HZ = 100_000_000,
    parameter int READID_CLOCKS = CLOCK_HZ / 50
) (
    input  wire         clk, reset,
    input  wire         cyc, stb, we,
    input  wire         addr,              // 0 = 3F0h-3F3h, 1 = 3F4h-3F7h
    input  wire [3:0]   sel,
    input  wire [31:0]  wdata,
    output logic        ack,
    output logic [31:0] rdata,
    output wire         irq,
    // ISA DMA channel 2 (see isa_dma).
    output logic        dreq,
    input  wire         dack, terminal,
    input  wire  [7:0]  dma_rdata,
    output logic [7:0]  dma_wdata,
    // The medium: mount samples image_sectors (0 = no disk) and read_only.
    input  wire         mount, read_only,
    input  wire [31:0]  image_sectors,
    // Card transfers of one sector (see sd_disk): sd_req stays up until
    // sd_accept; then sd_done ends the transfer. lba is relative to the
    // image. sd_buf_rdata follows sd_buf_addr, the word in the sector, by one
    // cycle.
    output logic        sd_req, sd_write,
    output logic [31:0] sd_lba,
    input  wire         sd_accept, sd_done,
    input  wire [7:0]   sd_error,
    input  wire [6:0]   sd_buf_addr,
    input  wire         sd_buf_we,
    input  wire [31:0]  sd_buf_wdata,
    output logic [31:0] sd_buf_rdata,
    // For the test bench.
    output wire         busy,
    output wire [7:0]   dbg_msr, dbg_dor,
    output wire [1:0]   dbg_phase,
    output wire [2:0]   dbg_dir,
    output wire [23:0]  dbg_pos, dbg_len,
    output wire         dbg_timer,
    output wire [47:0]  dbg_drives         // {head, track, sect} of drive 1, then drive 0
);
    localparam logic [1:0] PH_COMMAND = 1, PH_EXECUTION = 2, PH_RESULT = 3;
    localparam logic [2:0] DIR_WRITE = 0, DIR_READ = 1, DIR_SCANE = 2, DIR_SCANL = 3, DIR_SCANH = 4,
                           DIR_VERIFY = 5;
    localparam logic [7:0] MSR_CMDBUSY = 8'h10, MSR_NONDMA = 8'h20, MSR_DIO = 8'h40, MSR_RQM = 8'h80;
    localparam logic [7:0] SR0_SEEK = 8'h20, SR0_ABNTERM = 8'h40, SR1_MA = 8'h01, SR1_NW = 8'h02,
                           SR1_EC = 8'h80, SR2_SEH = 8'h08;

    // ---- Commands, in QEMU's lookup order ---------------------------------
    typedef enum logic [4:0] {
        H_READ, H_WRITE, H_SEEK, H_SENSEI, H_RECAL, H_FORMAT, H_RESTORE, H_SAVE, H_DELETED,
        H_SCANE, H_VERIFY, H_SCANL, H_SCANH, H_READID, H_SPECIFY, H_SENSE_DRIVE, H_PERPENDICULAR,
        H_CONFIGURE, H_POWERDOWN, H_OPTION, H_DRIVE_SPEC, H_REL_OUT, H_REL_IN, H_LOCK, H_DUMPREG,
        H_VERSION, H_PART_ID, H_FORMAT_WRITE, H_INVALID
    } handler_t;

    function automatic handler_t handler(input logic [7:0] c);
        if ((c & 8'h1f) == 8'h06) return H_READ;
        if ((c & 8'h3f) == 8'h05) return H_WRITE;
        if (c == 8'h0f) return H_SEEK;
        if (c == 8'h08) return H_SENSEI;
        if (c == 8'h07) return H_RECAL;
        if ((c & 8'hbf) == 8'h0d) return H_FORMAT;
        if ((c & 8'hbf) == 8'h02) return H_READ;          // READ TRACK
        if (c == 8'h4e) return H_RESTORE;
        if (c == 8'h2e) return H_SAVE;
        if ((c & 8'h1f) == 8'h0c) return H_DELETED;       // READ DELETED DATA
        if ((c & 8'h1f) == 8'h11) return H_SCANE;
        if ((c & 8'h1f) == 8'h16) return H_VERIFY;
        if ((c & 8'h1f) == 8'h19) return H_SCANL;
        if ((c & 8'h1f) == 8'h1d) return H_SCANH;
        if ((c & 8'h3f) == 8'h09) return H_DELETED;       // WRITE DELETED DATA
        if ((c & 8'hbf) == 8'h0a) return H_READID;
        if (c == 8'h03) return H_SPECIFY;
        if (c == 8'h04) return H_SENSE_DRIVE;
        if (c == 8'h12) return H_PERPENDICULAR;
        if (c == 8'h13) return H_CONFIGURE;
        if (c == 8'h17) return H_POWERDOWN;
        if (c == 8'h33) return H_OPTION;
        if (c == 8'h8e) return H_DRIVE_SPEC;
        if (c == 8'h8f) return H_REL_OUT;
        if (c == 8'hcd) return H_FORMAT_WRITE;
        if (c == 8'hcf) return H_REL_IN;
        if ((c & 8'h7f) == 8'h14) return H_LOCK;
        if (c == 8'h0e) return H_DUMPREG;
        if (c == 8'h10) return H_VERSION;
        if (c == 8'h18) return H_PART_ID;
        if ((c & 8'h1f) == 8'h05) return H_WRITE;         // BeOS
        return H_INVALID;
    endfunction

    function automatic logic [4:0] parameters(input handler_t h);
        case (h)
            H_READ, H_WRITE, H_DELETED, H_SCANE, H_VERIFY, H_SCANL, H_SCANH: return 8;
            H_SEEK, H_SPECIFY, H_POWERDOWN, H_REL_OUT, H_REL_IN: return 2;
            H_RECAL, H_READID, H_SENSE_DRIVE, H_PERPENDICULAR, H_OPTION: return 1;
            H_FORMAT, H_DRIVE_SPEC: return 5;
            H_RESTORE: return 17;
            H_FORMAT_WRITE: return 10;
            H_CONFIGURE: return 3;
            default: return 0;
        endcase
    endfunction

    // The medium's geometry for a 2.88 MB drive: a 2.88 MB format of the
    // image's size, else a 1.44 MB drive's format of that size, else
    // 36 sectors x 80 tracks x 2 heads.
    typedef struct packed {
        logic [7:0] last_sect, max_track;
        logic double_sided;
        logic [1:0] rate;
    } geometry_t;
    localparam logic [1:0] RATE_500K = 0, RATE_250K = 2, RATE_1M = 3;

    function automatic geometry_t geometry(input logic [31:0] n);
        case (n)
            5760: return '{36, 80, 1, RATE_1M};
            6240: return '{39, 80, 1, RATE_1M};
            6400: return '{40, 80, 1, RATE_1M};
            7040: return '{44, 80, 1, RATE_1M};
            7680: return '{48, 80, 1, RATE_1M};
            2880: return '{18, 80, 1, RATE_500K};
            3200: return '{20, 80, 1, RATE_500K};
            3360: return '{21, 80, 1, RATE_500K};
            3444: return '{21, 82, 1, RATE_500K};
            3486: return '{21, 83, 1, RATE_500K};
            3520: return '{22, 80, 1, RATE_500K};
            3680: return '{23, 80, 1, RATE_500K};
            3840: return '{24, 80, 1, RATE_500K};
            1440: return '{9, 80, 1, RATE_250K};
            1600: return '{10, 80, 1, RATE_250K};
            1640: return '{10, 82, 1, RATE_250K};
            1660: return '{10, 83, 1, RATE_250K};
            2080: return '{13, 80, 1, RATE_250K};
            2240: return '{14, 80, 1, RATE_250K};
            720: return '{9, 80, 0, RATE_250K};
            default: return '{36, 80, 1, RATE_1M};
        endcase
    endfunction

    // ---- Controller state -----------------------------------------------
    logic intpend;
    logic [7:0] srb, dor, dsr, msr, status0, eot, precomp, configure, pwrd, timer0, timer1;
    logic boot_select, cur_drv, lock, multi;
    logic [1:0] phase;
    logic [2:0] data_dir, reset_sensei;
    logic [23:0] data_pos, data_len;
    // The command bytes, as written to the FIFO. Only RESTORE is longer, and
    // its last four bytes go unused.
    logic [7:0] cmd [14];
    logic timer_pending;
    logic [$clog2(READID_CLOCKS + 1)-1:0] timer_count;

    // The drives, by physical unit.
    logic [7:0] d_head [2], d_track [2], d_sect [2], d_last [2], d_max [2];
    logic d_dbl [2], d_ro [2], d_inserted [2];
    logic disk_changed;
    logic [1:0] d_rate [2];
    logic [3:0] d_perp [2];
    logic [31:0] sectors;
    wire phys = cur_drv ^ boot_select;

    assign irq = intpend;
    assign dbg_msr = msr;
    assign dbg_dor = dor;
    assign dbg_phase = phase;
    assign dbg_dir = data_dir;
    assign dbg_pos = data_pos;
    assign dbg_len = data_len;
    assign dbg_timer = timer_pending;
    assign dbg_drives = {d_head[1], d_track[1], d_sect[1], d_head[0], d_track[0], d_sect[0]};

    // ---- The FIFO: the card on port A, the controller on port B ----------
    (* ram_style = "block" *) logic [31:0] fifo [0:127];
    initial for (int i = 0; i < 128; i++) fifo[i] = '0;
    logic [9:0] keep;                  // a card read leaves bytes below keep alone
    logic card_reading;
    logic [3:0] a_we;
    always_comb
        for (int b = 0; b < 4; b++)
            a_we[b] = sd_buf_we && card_reading && {sd_buf_addr, 2'(b)} >= 9'(keep) && keep < 512;
    always_ff @(posedge clk) begin
        for (int b = 0; b < 4; b++)
            if (a_we[b])
                fifo[sd_buf_addr][8 * b +: 8] <= sd_buf_wdata[8 * b +: 8];
        sd_buf_rdata <= fifo[sd_buf_addr];
    end
    logic [6:0] b_addr;
    logic [3:0] b_we;
    logic [31:0] b_wdata, b_rdata;
    always_ff @(posedge clk) begin
        for (int b = 0; b < 4; b++)
            if (b_we[b])
                fifo[b_addr][8 * b +: 8] <= b_wdata[8 * b +: 8];
        b_rdata <= fifo[b_addr];
    end

    // ---- Sequencer --------------------------------------------------------
    typedef enum logic [5:0] {
        S_CLEAR, S_IDLE, S_LANE, S_LANE_DONE, S_YIELD, S_READ_BYTE, S_READ_BYTE_DONE,
        S_DOR, S_DSR, S_DSR_POWERDOWN, S_DSR_DONE,
        S_RESET, S_RESET_DRIVE1, S_RESET_DONE,
        S_COMMAND, S_EXECUTE, S_HANDLE, S_SEEK_IRQ,
        S_START, S_START_SEEKED, S_START_RATE,
        S_CHUNK, S_CHUNK_READ, S_DMA_PREPARE, S_DMA_ARM, S_DMA_BYTE, S_READ_ONLY, S_CHUNK_END, S_WRITE_CARD, S_WRITE_DONE,
        S_ADVANCE, S_ADVANCE_DONE, S_END,
        S_PIO_READ, S_PIO_READ_NEXT, S_PIO_READ_COUNT, S_RESULT_READ,
        S_PIO_WRITE, S_PIO_WRITE_NEXT, S_PIO_WRITE_SEEKED, S_PIO_WRITE_END,
        S_READID, S_READID_MOD,
        S_STOP, S_FIFO_WRITE,
        S_SEEK, S_SEEK_MULTIPLY, S_SEEK_APPLY, S_NEXT_SECT,
        S_CARD, S_CARD_MULTIPLY, S_CARD_CHECK, S_CARD_WAIT, S_MEMSET
    } state_t;
    state_t state, seek_ret, stop_ret, fifo_ret, card_ret, reset_ret, next_ret;

    // Register access in progress.
    logic acc_pending, acc_we, acc_addr, in_lane, dor_reset;
    logic [3:0] lanes;
    logic [1:0] lane;
    logic [31:0] acc_wdata;
    logic [7:0] rb, value;
    logic [8:0] read_pos;

    // Subroutine arguments and results.
    logic seek_drive, next_ok, card_ok, card_write;
    logic [7:0] seek_head, seek_track, seek_sect;
    logic [1:0] seek_result;
    logic [9:0] lin_a_new, lin_a_cur;
    logic signed [20:0] lin_new, lin_cur, card_lin;
    logic [7:0] stop_st0, stop_st1, stop_st2;
    logic stop_patch;
    logic [7:0] res [16];
    logic [15:0] res_mask;
    logic [1:0] word;
    logic [6:0] clear_word;

    // Transfer state.
    logic [2:0] xfer_dir;
    logic [9:0] chunk_len;
    logic xfer_wait, tc_seen, dma_pending, dma_tc;
    logic [7:0] dma_byte, compare_byte;
    logic [1:0] scan_result;           // 0 equal so far, 1 memory lower, 2 memory higher
    logic mount_pending;
    logic [7:0] mod_sect;

    assign busy = state != S_IDLE || acc_pending || dma_pending || mount_pending ||
                  (timer_pending && timer_count == 0);

    // Port B: the controller's FIFO accesses, by state.
    always_comb begin
        b_addr = '0;
        b_we = '0;
        b_wdata = '0;
        case (state)
            S_CLEAR: begin
                b_addr = clear_word;
                b_we = '1;
            end
            S_COMMAND, S_PIO_WRITE: begin
                b_addr = data_pos[8:2];
                b_we = 4'b0001 << data_pos[1:0];
                b_wdata = {4{value}};
            end
            S_DMA_BYTE: begin
                b_addr = chunk_len[8:2];
                b_we = xfer_dir == DIR_WRITE && !d_ro[phys] ? 4'b0001 << chunk_len[1:0] : 4'b0000;
                b_wdata = {4{dma_byte}};
            end
            S_DMA_PREPARE: b_addr = chunk_len[8:2];
            S_READ_BYTE: b_addr = read_pos[8:2];
            S_FIFO_WRITE: begin
                b_addr = 7'(word);
                b_we = res_mask[4 * word +: 4];
                b_wdata = {res[4 * word + 3], res[4 * word + 2], res[4 * word + 1], res[4 * word]};
            end
            S_MEMSET: begin
                b_addr = clear_word;
                for (int b = 0; b < 4; b++)
                    b_we[b] = {clear_word, 2'(b)} >= 9'(keep) && keep < 512;
            end
            default: ;
        endcase
    end

    // ((track x sides) + head) x sectors per track + sector - 1, as in QEMU.
    function automatic logic [9:0] track_head(input logic [7:0] track, head, input logic dbl);
        return (dbl ? {1'b0, track, 1'b0} : {2'b0, track}) + 10'(head);
    endfunction

    always_ff @(posedge clk) begin
        ack <= 0;
        if (dack) begin
            dreq <= 0;
            if (xfer_wait) begin
                dma_pending <= 1;
                dma_byte <= dma_rdata;
                dma_tc <= terminal;
            end
        end
        if (mount)
            mount_pending <= 1;
        if (cyc && stb && !acc_pending && !reset) begin
            acc_pending <= 1;
            acc_we <= we;
            acc_addr <= addr;
            acc_wdata <= wdata;
            lanes <= sel & (addr ? 4'b1011 : 4'b1111);
            rdata <= '1;
        end
        if (timer_pending && timer_count != 0)
            timer_count <= timer_count - 1'b1;

        if (reset) begin
            state <= S_CLEAR;
            clear_word <= 0;
            acc_pending <= 0;
            dreq <= 0;
            dma_pending <= 0;
            xfer_wait <= 0;
            mount_pending <= 0;
            timer_pending <= 0;
            sd_req <= 0;
            card_reading <= 0;
            // fdctrl_realize_common(), an empty drive 0 and fdctrl_reset(0).
            intpend <= 0;
            srb <= 8'hc0;
            dor <= 8'h0c;
            dsr <= 0;
            msr <= MSR_RQM;
            status0 <= 0;
            cur_drv <= 0;
            boot_select <= 0;
            lock <= 0;
            multi <= 0;
            phase <= PH_COMMAND;
            data_dir <= DIR_WRITE;
            data_pos <= 0;
            data_len <= 1;
            reset_sensei <= 0;
            eot <= 0;
            precomp <= 0;
            configure <= 8'h60;
            pwrd <= 0;
            timer0 <= 0;
            timer1 <= 0;
            sectors <= 0;
            disk_changed <= 1;
            for (int d = 0; d < 2; d++) begin
                d_head[d] <= 0;
                d_track[d] <= 0;
                d_sect[d] <= d == 0 ? 8'd1 : 8'd0;
                d_last[d] <= d == 0 ? 8'hff : 8'h00;
                d_max[d] <= d == 0 ? 8'hff : 8'h00;
                d_dbl[d] <= 0;
                d_ro[d] <= 1;
                d_inserted[d] <= 0;
                d_rate[d] <= 0;
                d_perp[d] <= 0;
            end
        end else begin
            case (state)
                S_CLEAR: begin
                    clear_word <= clear_word + 1'b1;
                    if (clear_word == 127)
                        state <= S_IDLE;
                end

                // ---- Dispatch ----------------------------------------------
                S_IDLE: begin
                    in_lane <= 0;
                    if (mount_pending) begin
                        // fd_change_cb(): a new medium, or none.
                        mount_pending <= 0;
                        disk_changed <= 1;
                        sectors <= image_sectors;
                        if (image_sectors == 0) begin
                            d_inserted[0] <= 0;
                            d_ro[0] <= 1;
                            d_last[0] <= 8'hff;
                            d_max[0] <= 8'hff;
                        end else begin
                            automatic geometry_t g = geometry(image_sectors);
                            d_inserted[0] <= 1;
                            d_ro[0] <= read_only;
                            d_last[0] <= g.last_sect;
                            d_max[0] <= g.max_track;
                            d_dbl[0] <= g.double_sided;
                            d_rate[0] <= g.rate;
                            // A seek must not depend on a sector from the previous disk.
                            d_sect[0] <= 1;
                            d_head[0] <= 0;
                        end
                    end else if (acc_pending) begin
                        in_lane <= 1;
                        state <= S_LANE;
                    end else if (dma_pending) begin
                        dma_pending <= 0;
                        xfer_wait <= 0;
                        state <= S_DMA_BYTE;
                    end else if (timer_pending && timer_count == 0) begin
                        // fdctrl_result_timer()
                        timer_pending <= 0;
                        mod_sect <= d_sect[phys];
                        state <= d_last[phys] != 0 ? S_READID_MOD : S_READID;
                    end
                end

                S_YIELD: state <= in_lane ? S_LANE_DONE : S_IDLE;

                S_LANE: begin
                    if (lanes == 0) begin
                        ack <= 1;
                        acc_pending <= 0;
                        state <= S_IDLE;
                    end else begin
                        automatic logic [1:0] l = lanes[0] ? 2'd0 : lanes[1] ? 2'd1 : lanes[2] ? 2'd2 : 2'd3;
                        automatic logic [2:0] r = {acc_addr, l};
                        automatic logic [7:0] v = acc_wdata[8 * l +: 8];
                        lane <= l;
                        value <= v;
                        rb <= 8'hff;
                        state <= S_LANE_DONE;
                        if (!acc_we) begin
                            case (r)
                                1: rb <= srb;
                                2: rb <= dor | 8'(cur_drv);
                                3: rb <= {5'b0, boot_select, 2'b0};
                                4: begin
                                    rb <= msr;
                                    dsr[6] <= 0;
                                    dor[2] <= 1;
                                end
                                5: begin
                                    dsr[6] <= 0;
                                    rb <= 0;
                                    if (msr[7] && msr[6])
                                        state <= phase == PH_EXECUTION ? S_PIO_READ : S_RESULT_READ;
                                end
                                7: begin
                                    // Only the selected, motor-enabled drive can assert
                                    // DISK CHANGE. OS/2 probes its polarity with motors off.
                                    rb <= {dor[1:0] == {1'b0, boot_select} &&
                                           (boot_select ? dor[5] : dor[4]) && disk_changed, 7'b0};
                                end
                                default: ;
                            endcase
                        end else begin
                            case (r)
                                2: begin
                                    // fdctrl_write_dor()
                                    srb[0] <= v[4];
                                    srb[1] <= v[5];
                                    srb[5] <= v[0];
                                    dor_reset <= v[2] && !dor[2];
                                    if (v[2] && !dor[2]) begin
                                        reset_ret <= S_DOR;
                                        state <= S_RESET;
                                    end else
                                        state <= S_DOR;
                                end
                                3: if (dor[2]) boot_select <= v[2];
                                4: if (dor[2]) begin
                                    // fdctrl_write_rate()
                                    if (v[7]) begin
                                        dor[2] <= 0;
                                        reset_ret <= S_DSR;
                                        state <= S_RESET;
                                    end else
                                        state <= S_DSR;
                                end
                                5: if (dor[2] && msr[7] && !msr[6]) begin
                                    dsr[6] <= 0;
                                    state <= phase == PH_EXECUTION ? S_PIO_WRITE : S_COMMAND;
                                end
                                7: if (dor[2]) dsr[1:0] <= v[1:0];
                                default: ;
                            endcase
                        end
                    end
                end

                S_LANE_DONE: begin
                    rdata[8 * lane +: 8] <= rb;
                    lanes[lane] <= 0;
                    state <= S_LANE;
                end

                S_READ_BYTE: state <= S_READ_BYTE_DONE;
                S_READ_BYTE_DONE: begin
                    rb <= b_rdata[8 * read_pos[1:0] +: 8];
                    state <= S_LANE_DONE;
                end

                S_DOR: begin
                    if (dor_reset)
                        dsr[6] <= 0;
                    cur_drv <= value[0];
                    dor <= value;
                    state <= S_LANE_DONE;
                end

                S_DSR: begin
                    if (value[7])
                        dor[2] <= 1;
                    if (value[6]) begin
                        reset_ret <= S_DSR_DONE;
                        state <= S_RESET;
                    end else
                        state <= S_DSR_DONE;
                end
                S_DSR_DONE: begin
                    dsr <= value;
                    state <= S_LANE_DONE;
                end

                // ---- fdctrl_reset(fdctrl, 1) -------------------------------
                S_RESET: begin
                    intpend <= 0;
                    status0 <= 0;
                    srb <= 8'hc0;
                    cur_drv <= 0;
                    dor <= 8'h0c;
                    msr <= MSR_RQM;
                    reset_sensei <= 0;
                    timer_pending <= 0;
                    data_pos <= 0;
                    data_len <= 0;
                    multi <= 0;
                    data_dir <= DIR_WRITE;
                    // A transfer in progress ends; QEMU keeps DREQ held.
                    dreq <= 0;
                    xfer_wait <= 0;
                    dma_pending <= 0;
                    seek_drive <= 0;
                    seek_head <= 0;
                    seek_track <= 0;
                    seek_sect <= 1;
                    seek_ret <= S_RESET_DRIVE1;
                    state <= S_SEEK;
                end
                S_RESET_DRIVE1: begin
                    seek_drive <= 1;
                    seek_ret <= S_RESET_DONE;
                    state <= S_SEEK;
                end
                S_RESET_DONE: begin
                    phase <= PH_COMMAND;
                    data_dir <= DIR_WRITE;
                    data_pos <= 0;
                    data_len <= 1;
                    msr <= (msr & ~(MSR_CMDBUSY | MSR_DIO)) | MSR_RQM;
                    status0 <= 8'hc0;
                    intpend <= 1;
                    reset_sensei <= 4;
                    state <= reset_ret;
                end

                // ---- Command phase -----------------------------------------
                S_COMMAND: begin
                    automatic logic [23:0] pos = data_pos + 1'b1;
                    automatic logic [23:0] len = data_len;
                    automatic logic [7:0] m = msr;
                    if (data_pos < 14)
                        cmd[data_pos[3:0]] <= value;
                    if (pos == len)
                        m[7] = 0;
                    if (data_pos == 0) begin
                        automatic logic [4:0] p = parameters(handler(value));
                        len = 24'(p) + 1'b1;
                        if (p != 0)
                            m[7] = 1;
                        m[4] = 1;
                    end
                    data_pos <= pos;
                    data_len <= len;
                    msr <= m;
                    if (pos == len) begin
                        phase <= PH_EXECUTION;
                        state <= S_EXECUTE;
                    end else
                        state <= S_LANE_DONE;
                end

                S_EXECUTE: begin
                    // Commands that select their drive.
                    case (handler(cmd[0]))
                        H_READ, H_WRITE, H_SCANE, H_VERIFY, H_SCANL, H_SCANH, H_FORMAT, H_SENSE_DRIVE,
                        H_RECAL, H_SEEK, H_REL_IN, H_REL_OUT: cur_drv <= cmd[1][0];
                        default: ;
                    endcase
                    state <= S_HANDLE;
                end

                S_HANDLE: begin
                    automatic handler_t h = handler(cmd[0]);
                    res <= '{default: 8'h00};
                    res_mask <= 16'h0001;
                    fifo_ret <= S_YIELD;
                    state <= S_YIELD;
                    seek_drive <= phys;
                    seek_head <= d_head[phys];
                    seek_sect <= d_sect[phys];
                    seek_ret <= S_SEEK_IRQ;
                    case (h)
                        H_READ, H_WRITE, H_SCANE, H_VERIFY, H_SCANL, H_SCANH: begin
                            xfer_dir <= h == H_READ ? DIR_READ : h == H_WRITE ? DIR_WRITE :
                                        h == H_SCANE ? DIR_SCANE : h == H_SCANL ? DIR_SCANL :
                                        h == H_SCANH ? DIR_SCANH : DIR_VERIFY;
                            seek_head <= cmd[3];
                            seek_track <= cmd[2];
                            seek_sect <= cmd[4];
                            seek_ret <= S_START_SEEKED;
                            state <= S_SEEK;
                        end
                        H_SEEK: begin
                            to_command_phase();
                            seek_track <= cmd[2];
                            state <= S_SEEK;
                        end
                        H_RECAL: begin
                            seek_head <= 0;
                            seek_track <= 0;
                            seek_sect <= 1;
                            state <= S_SEEK;
                        end
                        H_REL_IN: begin
                            seek_track <= 9'(cmd[2]) + 9'(d_track[phys]) >= 9'(d_max[phys]) ?
                                          d_max[phys] - 1'b1 : d_track[phys] + cmd[2];
                            state <= S_SEEK;
                        end
                        H_REL_OUT: begin
                            seek_track <= cmd[2] > d_track[phys] ? 8'd0 : d_track[phys] - cmd[2];
                            state <= S_SEEK;
                        end
                        H_SENSEI: begin
                            if (reset_sensei != 0 || intpend) begin
                                res[0] <= reset_sensei != 0 ? 8'hc0 + 8'd4 - 8'(reset_sensei) :
                                                              {status0[7:3], 2'b00, cur_drv};
                                if (reset_sensei != 0)
                                    reset_sensei <= reset_sensei - 1'b1;
                                res[1] <= d_track[phys];
                                res_mask <= 16'h0003;
                                to_result_phase(2);
                                intpend <= 0;
                                status0 <= 8'hc0;
                            end else begin
                                res[0] <= 8'h80;
                                to_result_phase(1);
                            end
                            state <= S_FIFO_WRITE;
                        end
                        H_FORMAT: begin
                            multi <= cmd[0][7];
                            d_last[phys] <= cmd[3];
                            stop(8'h00, 8'h00, 8'h00, 0, S_YIELD);
                        end
                        H_RESTORE: begin
                            d_track[boot_select] <= cmd[3];
                            d_track[!boot_select] <= cmd[4];
                            timer0 <= cmd[7];
                            timer1 <= cmd[8];
                            d_last[phys] <= cmd[9];
                            lock <= cmd[10][7];
                            d_perp[phys] <= cmd[10][5:2];
                            configure <= cmd[11];
                            precomp <= cmd[12];
                            pwrd <= cmd[13];
                            to_command_phase();
                        end
                        H_SAVE: begin
                            res[2] <= d_track[boot_select];
                            res[3] <= d_track[!boot_select];
                            res[6] <= timer0;
                            res[7] <= timer1;
                            res[8] <= d_last[phys];
                            res[9] <= {lock, 1'b0, d_perp[phys], 2'b00};
                            res[10] <= configure;
                            res[11] <= precomp;
                            res[12] <= pwrd;
                            res_mask <= 16'h7fff;
                            to_result_phase(15);
                            state <= S_FIFO_WRITE;
                        end
                        H_DELETED: stop(SR0_ABNTERM | SR0_SEEK, 8'h00, 8'h00, 0, S_YIELD);
                        H_READID: begin
                            d_head[phys] <= 8'(cmd[1][2]);
                            timer_pending <= 1;
                            timer_count <= ($bits(timer_count))'(READID_CLOCKS);
                        end
                        H_SPECIFY: begin
                            timer0 <= 8'(cmd[1][7:4]);
                            timer1 <= 8'(cmd[2][7:1]);
                            dor[3] <= !cmd[2][0];
                            to_command_phase();
                        end
                        H_SENSE_DRIVE: begin
                            d_head[phys] <= 8'(cmd[1][2]);
                            res[0] <= {1'b0, d_ro[phys], 1'b1, d_track[phys] == 0, 1'b1, cmd[1][2], 1'b0, cur_drv};
                            to_result_phase(1);
                            state <= S_FIFO_WRITE;
                        end
                        H_PERPENDICULAR: begin
                            if (cmd[1][7])
                                d_perp[phys] <= {1'b0, cmd[1][2:0]};
                            to_command_phase();
                        end
                        H_CONFIGURE: begin
                            configure <= cmd[2];
                            precomp <= cmd[3];
                            to_command_phase();
                        end
                        H_POWERDOWN: begin
                            pwrd <= cmd[1];
                            res[0] <= cmd[1];
                            to_result_phase(1);
                            state <= S_FIFO_WRITE;
                        end
                        H_OPTION: to_command_phase();
                        H_DRIVE_SPEC: begin
                            // Without bit 7 in the last byte QEMU waits for
                            // more bytes but no longer asks for them.
                            if (cmd[5][7]) begin
                                if (cmd[5][6]) begin
                                    res[0] <= cmd[1];
                                    res_mask <= 16'h000d;
                                    to_result_phase(4);
                                    state <= S_FIFO_WRITE;
                                end else
                                    to_command_phase();
                            end
                        end
                        H_LOCK: begin
                            lock <= cmd[0][7];
                            res[0] <= {3'b0, cmd[0][7], 4'b0};
                            to_result_phase(1);
                            state <= S_FIFO_WRITE;
                        end
                        H_DUMPREG: begin
                            res[0] <= d_track[boot_select];
                            res[1] <= d_track[!boot_select];
                            res[4] <= timer0;
                            res[5] <= {timer1[6:0], dor[3]};
                            res[6] <= d_last[phys];
                            res[7] <= {lock, 1'b0, d_perp[phys], 2'b00};
                            res[8] <= configure;
                            res[9] <= precomp;
                            res_mask <= 16'h03ff;
                            to_result_phase(10);
                            state <= S_FIFO_WRITE;
                        end
                        H_VERSION, H_PART_ID, H_FORMAT_WRITE, H_INVALID: begin
                            res[0] <= h == H_VERSION ? 8'h90 : h == H_PART_ID ? 8'h41 : 8'h80;
                            to_result_phase(1);
                            state <= S_FIFO_WRITE;
                        end
                        default: ;
                    endcase
                end

                S_SEEK_IRQ: begin
                    to_command_phase();
                    status0 <= status0 | SR0_SEEK;
                    raise_irq();
                    state <= S_YIELD;
                end

                // ---- fdctrl_start_transfer() -------------------------------
                S_START_SEEKED: begin
                    case (seek_result)
                        2: stop(SR0_ABNTERM, 8'h00, 8'h00, 1, S_YIELD);
                        3: stop(SR0_ABNTERM, SR1_EC, 8'h00, 1, S_YIELD);
                        default: begin
                            if (seek_result == 1)
                                status0 <= status0 | SR0_SEEK;
                            state <= S_START_RATE;
                        end
                    endcase
                end
                S_START_RATE: begin
                    automatic logic signed [9:0] count = 10'(cmd[6]) - 10'(cmd[4]) + 10'sd1;
                    if (dsr[1:0] != d_rate[phys])
                        stop(SR0_ABNTERM, SR1_MA, 8'h00, 1, S_YIELD);
                    else begin
                        data_dir <= xfer_dir;
                        data_pos <= 0;
                        multi <= cmd[0][7];
                        if (cmd[5] != 0 && count < 0)
                            stop(SR0_ABNTERM, SR1_MA, 8'h00, 1, S_YIELD);
                        else begin
                            automatic logic [9:0] sects = cmd[0][7] ? 10'(count) + 10'(cmd[6]) : 10'(count);
                            automatic logic [2:0] shift = cmd[5] > 7 ? 3'd7 : cmd[5][2:0];
                            data_len <= cmd[5] == 0 ? 24'(cmd[8]) : 24'(sects) << (7 + shift);
                            eot <= cmd[6];
                            if (dor[3]) begin
                                msr[7] <= 0;
                                tc_seen <= 0;
                                state <= S_CHUNK;
                            end else begin
                                msr <= msr | MSR_NONDMA | MSR_RQM | (xfer_dir != DIR_WRITE ? MSR_DIO : 8'h00);
                                raise_irq();
                                state <= S_YIELD;
                            end
                        end
                    end
                end

                // ---- fdctrl_transfer_handler(), one sector at a time ------
                // A DMA transfer, or VERIFY in DMA mode, which QEMU runs at
                // once without DMA.
                S_CHUNK: begin
                    chunk_len <= 0;
                    scan_result <= 0;
                    if (data_pos >= data_len || tc_seen)
                        state <= S_END;
                    else if (xfer_dir == DIR_WRITE)
                        state <= S_DMA_PREPARE;
                    else
                        card(0, 0, S_CHUNK_READ);
                end
                S_CHUNK_READ: begin
                    if (xfer_dir == DIR_VERIFY) begin
                        chunk_len <= data_len - data_pos > 512 ? 10'd512 : 10'(data_len - data_pos);
                        state <= S_CHUNK_END;
                    end else
                        state <= S_DMA_PREPARE;
                end
                // The FIFO's next byte goes out on a read and is compared on
                // a scan; then DREQ waits for the DMA controller.
                S_DMA_PREPARE: state <= S_DMA_ARM;
                S_DMA_ARM: begin
                    dma_wdata <= b_rdata[8 * chunk_len[1:0] +: 8];
                    compare_byte <= b_rdata[8 * chunk_len[1:0] +: 8];
                    dreq <= 1;
                    xfer_wait <= 1;
                    state <= S_YIELD;
                end
                // The byte of a DACK: stored on a write, compared on a scan.
                // QEMU fails a write to a read-only medium when the DMA
                // controller first calls it, without taking a byte, after
                // reading the sector if the transfer ends inside it.
                S_DMA_BYTE: if (xfer_dir == DIR_WRITE && d_ro[phys]) begin
                    if (data_len - data_pos < 512 || dma_tc)
                        card(0, 0, S_READ_ONLY);
                    else
                        state <= S_READ_ONLY;
                end else begin
                    automatic logic [9:0] len = chunk_len + 1'b1;
                    if (scan_result == 0 && dma_byte != compare_byte)
                        scan_result <= dma_byte < compare_byte ? 2'd1 : 2'd2;
                    if (dma_tc)
                        tc_seen <= 1;
                    chunk_len <= len;
                    state <= len == 512 || data_pos + 24'(len) == data_len || dma_tc ? S_CHUNK_END : S_DMA_PREPARE;
                end
                S_READ_ONLY: stop(SR0_ABNTERM | SR0_SEEK, SR1_NW, 8'h00, 0, S_YIELD);
                S_CHUNK_END: begin
                    if (xfer_dir == DIR_WRITE) begin
                        if (chunk_len < 512)
                            card(0, chunk_len, S_WRITE_CARD);
                        else
                            state <= S_WRITE_CARD;
                    end else if (xfer_dir == DIR_SCANE || xfer_dir == DIR_SCANL || xfer_dir == DIR_SCANH) begin
                        if (scan_result == 0 || (scan_result == 1 && xfer_dir == DIR_SCANL) ||
                            (scan_result == 2 && xfer_dir == DIR_SCANH))
                            state <= S_END;
                        else
                            state <= S_ADVANCE;
                    end else
                        state <= S_ADVANCE;
                end
                S_WRITE_CARD: card(1, 0, S_WRITE_DONE);
                S_WRITE_DONE: begin
                    if (!card_ok)
                        stop(SR0_ABNTERM | SR0_SEEK, 8'h00, 8'h00, 0, S_YIELD);
                    else
                        state <= S_ADVANCE;
                end
                S_ADVANCE: begin
                    data_pos <= data_pos + 24'(chunk_len);
                    if (chunk_len == 512) begin
                        next_ret <= S_ADVANCE_DONE;
                        state <= S_NEXT_SECT;
                    end else
                        state <= S_CHUNK;
                end
                S_ADVANCE_DONE: state <= next_ok ? S_CHUNK : S_END;
                S_END: stop(8'h00, 8'h00, xfer_dir >= DIR_SCANE && xfer_dir <= DIR_SCANH ? SR2_SEH : 8'h00, 0,
                            S_YIELD);

                // ---- fdctrl_read_data() -------------------------------------
                S_PIO_READ: begin
                    read_pos <= data_pos[8:0];
                    if (data_pos[8:0] != 0)
                        state <= S_PIO_READ_COUNT;
                    else if (data_pos != 0) begin
                        next_ret <= S_PIO_READ_NEXT;
                        state <= S_NEXT_SECT;
                    end else
                        card(0, 0, S_PIO_READ_COUNT);
                end
                S_PIO_READ_NEXT: begin
                    if (!next_ok)
                        state <= S_LANE_DONE;   // reads 0 and stays put
                    else
                        card(0, 0, S_PIO_READ_COUNT);
                end
                S_PIO_READ_COUNT: begin
                    data_pos <= data_pos + 1'b1;
                    if (data_pos + 1'b1 == data_len) begin
                        msr[7] <= 0;
                        stop(8'h00, 8'h00, 8'h00, 0, S_READ_BYTE);
                    end else
                        state <= S_READ_BYTE;
                end
                S_RESULT_READ: begin
                    read_pos <= data_pos[8:0];
                    data_pos <= data_pos + 1'b1;
                    if (data_pos + 1'b1 == data_len) begin
                        to_command_phase();
                        status0 <= 0;
                        intpend <= 0;
                    end
                    state <= S_READ_BYTE;
                end

                // ---- fdctrl_write_data() in a non-DMA transfer --------------
                S_PIO_WRITE: begin
                    automatic logic [23:0] pos = data_pos + 1'b1;
                    data_pos <= pos;
                    if (pos == data_len)
                        msr[7] <= 0;
                    if (data_pos[8:0] == 511 || pos == data_len) begin
                        card(1, 0, S_PIO_WRITE_NEXT);
                    end else
                        state <= S_PIO_WRITE_END;
                end
                S_PIO_WRITE_NEXT: begin
                    if (!card_ok)
                        state <= S_LANE_DONE;
                    else begin
                        next_ret <= S_PIO_WRITE_SEEKED;
                        state <= S_NEXT_SECT;
                    end
                end
                S_PIO_WRITE_SEEKED: state <= next_ok ? S_PIO_WRITE_END : S_LANE_DONE;
                S_PIO_WRITE_END: begin
                    if (data_pos == data_len)
                        stop(8'h00, 8'h00, 8'h00, 0, S_LANE_DONE);
                    else
                        state <= S_LANE_DONE;
                end

                // ---- fdctrl_result_timer() ----------------------------------
                S_READID_MOD: begin
                    if (mod_sect >= d_last[phys])
                        mod_sect <= mod_sect - d_last[phys];
                    else begin
                        d_sect[phys] <= mod_sect + 1'b1;
                        state <= S_READID;
                    end
                end
                S_READID: begin
                    if (!d_inserted[phys] || dsr[1:0] != d_rate[phys])
                        stop(SR0_ABNTERM, SR1_MA, 8'h00, 0, S_YIELD);
                    else
                        stop(8'h00, 8'h00, 8'h00, 0, S_YIELD);
                end

                // ---- fdctrl_stop_transfer() ---------------------------------
                S_STOP: begin
                    automatic logic [7:0] s0 = {status0[7:3], d_head[phys] != 0, 1'b0, cur_drv} | stop_st0;
                    status0 <= s0;
                    res[0] <= s0;
                    res[1] <= stop_st1;
                    res[2] <= stop_st2;
                    res[3] <= stop_patch ? cmd[2] : d_track[phys];
                    res[4] <= stop_patch ? cmd[3] : d_head[phys];
                    res[5] <= stop_patch ? cmd[4] : d_sect[phys];
                    res[6] <= 8'd2;
                    res_mask <= 16'h007f;
                    data_dir <= DIR_READ;
                    dreq <= 0;
                    xfer_wait <= 0;
                    msr <= (msr | MSR_RQM | MSR_DIO | MSR_CMDBUSY) & ~MSR_NONDMA;
                    phase <= PH_RESULT;
                    data_len <= 7;
                    data_pos <= 0;
                    raise_irq();
                    fifo_ret <= stop_ret;
                    state <= S_FIFO_WRITE;
                end
                S_FIFO_WRITE: begin
                    word <= word + 1'b1;
                    if (word == 3)
                        state <= fifo_ret;
                end

                // ---- fd_seek() -----------------------------------------------
                S_SEEK: begin
                    if (seek_track > d_max[seek_drive] || (seek_head != 0 && !d_dbl[seek_drive])) begin
                        seek_result <= 2;
                        state <= seek_ret;
                    end else if (seek_sect > d_last[seek_drive]) begin
                        seek_result <= 3;
                        state <= seek_ret;
                    end else begin
                        lin_a_new <= track_head(seek_track, seek_head, d_dbl[seek_drive]);
                        lin_a_cur <= track_head(d_track[seek_drive], d_head[seek_drive], d_dbl[seek_drive]);
                        state <= S_SEEK_MULTIPLY;
                    end
                end
                S_SEEK_MULTIPLY: begin
                    lin_new <= 21'(lin_a_new) * 21'(d_last[seek_drive]) + 21'(seek_sect) - 21'd1;
                    lin_cur <= 21'(lin_a_cur) * 21'(d_last[seek_drive]) + 21'(d_sect[seek_drive]) - 21'd1;
                    state <= S_SEEK_APPLY;
                end
                S_SEEK_APPLY: begin
                    automatic logic [1:0] r = 0;
                    if (lin_new != lin_cur) begin
                        d_head[seek_drive] <= seek_head;
                        if (d_track[seek_drive] != seek_track) begin
                            if (d_inserted[seek_drive] && seek_ret != S_RESET_DRIVE1)
                                disk_changed <= 0;
                            r = 1;
                        end
                        d_track[seek_drive] <= seek_track;
                        d_sect[seek_drive] <= seek_sect;
                    end
                    if (!d_inserted[seek_drive])
                        r = 2;
                    seek_result <= r;
                    state <= seek_ret;
                end

                // ---- fdctrl_seek_to_next_sect() --------------------------------
                S_NEXT_SECT: begin
                    automatic logic [7:0] h = d_head[phys], t = d_track[phys], s = d_sect[phys];
                    automatic logic ok = 1;
                    if (s >= d_last[phys] || s == eot) begin
                        s = 1;
                        if (multi) begin
                            if (h == 0 && d_dbl[phys])
                                h = 1;
                            else begin
                                h = 0;
                                t = t + 1'b1;
                                status0 <= status0 | SR0_SEEK;
                                if (!d_dbl[phys])
                                    ok = 0;
                            end
                        end else begin
                            status0 <= status0 | SR0_SEEK;
                            t = t + 1'b1;
                            ok = 0;
                        end
                    end else
                        s = s + 1'b1;
                    next_ok <= ok;
                    seek_drive <= phys;
                    seek_head <= h;
                    seek_track <= t;
                    seek_sect <= s;
                    seek_ret <= next_ret;
                    state <= S_SEEK;
                end

                // ---- blk_pread() / blk_pwrite() of the current sector --------
                S_CARD: begin
                    lin_a_cur <= track_head(d_track[phys], d_head[phys], d_dbl[phys]);
                    state <= S_CARD_MULTIPLY;
                end
                S_CARD_MULTIPLY: begin
                    card_lin <= 21'(lin_a_cur) * 21'(d_last[phys]) + 21'(d_sect[phys]) - 21'd1;
                    state <= S_CARD_CHECK;
                end
                S_CARD_CHECK: begin
                    if (!d_inserted[phys] || (card_write && d_ro[phys]) || card_lin < 0 ||
                        32'(card_lin) >= sectors) begin
                        card_ok <= 0;
                        clear_word <= 0;
                        state <= card_write ? card_ret : S_MEMSET;
                    end else begin
                        sd_req <= 1;
                        sd_write <= card_write;
                        sd_lba <= 32'(card_lin);
                        card_reading <= !card_write;
                        state <= S_CARD_WAIT;
                    end
                end
                S_CARD_WAIT: begin
                    if (sd_accept)
                        sd_req <= 0;
                    if (sd_done) begin
                        card_reading <= 0;
                        card_ok <= sd_error == 0;
                        clear_word <= 0;
                        state <= sd_error != 0 && !card_write ? S_MEMSET : card_ret;
                    end
                end
                S_MEMSET: begin
                    clear_word <= clear_word + 1'b1;
                    if (clear_word == 127)
                        state <= card_ret;
                end

                default: state <= S_IDLE;
            endcase
        end
    end

    // ---- Helpers for the sequencer -----------------------------------------
    task automatic to_command_phase();
        phase <= PH_COMMAND;
        data_dir <= DIR_WRITE;
        data_pos <= 0;
        data_len <= 1;
        msr <= (msr & ~(MSR_CMDBUSY | MSR_DIO)) | MSR_RQM;
    endtask

    task automatic to_result_phase(input logic [4:0] n);
        phase <= PH_RESULT;
        data_dir <= DIR_READ;
        data_len <= 24'(n);
        data_pos <= 0;
        msr <= msr | MSR_CMDBUSY | MSR_RQM | MSR_DIO;
        word <= 0;
    endtask

    task automatic raise_irq();
        intpend <= 1;
        reset_sensei <= 0;
    endtask

    task automatic stop(input logic [7:0] st0, st1, st2, input logic patch, input state_t ret);
        stop_st0 <= st0;
        stop_st1 <= st1;
        stop_st2 <= st2;
        stop_patch <= patch;
        stop_ret <= ret;
        word <= 0;
        state <= S_STOP;
    endtask

    task automatic card(input logic write, input logic [9:0] keep_bytes, input state_t ret);
        card_write <= write;
        keep <= keep_bytes;
        card_ret <= ret;
        state <= S_CARD;
    endtask
endmodule
