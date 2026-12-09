// The CD-ROM drive's audio output: plays the disc's audio tracks straight
// from the card at 44.1 kHz, as 86Box's sound thread pulls them from
// cdrom_audio_callback, without the drive's firmware or the 486 touching a
// sample.
//
// The firmware (firmware/cdrom, through registers that cdrom_drive passes
// on) queues runs: stereo samples that follow each other on the card, from a
// card sector and dword offset in slot 2, or silent ones (data tracks and
// pre-gaps that are not in a file). A frame (2352 bytes) is 588 samples; the
// disc's 16-bit little-endian samples are taken to start on a dword. One run
// is fetched while the next waits in the queue, so a play range crosses
// track and file boundaries without a gap.
//
// Fetching reads the card through sd_disk's audio port into a ring of 16384
// samples (64 KiB, 371 ms), in requests of up to 32 sectors as long as the
// ring has room for a whole request: the card's first sector of a read
// takes a few milliseconds, the rest are fast. A read that fails plays as
// silence. Silent runs fill the ring with zeros.
//
// At each 44.1 kHz tick, while playing, the next sample leaves the ring
// and counts. When the queue and the ring have run dry the drive is past
// the end of what the firmware queued: the tick outputs silence and still
// counts (86Box's callback reaches the end of the play range then). A ring
// that is empty while a read is under way outputs silence without counting.
// The count tells the firmware how far 86Box's callback has pulled; it
// keeps the play position, the sub-channel and the end of play from it.
//
// The ATAPI audio control (MODE page 0Eh) is applied as 86Box's sound
// thread does: each output port sums the channels its select bits pick and
// multiplies by its volume, which the firmware gives as 86Box's
// cd_audio_volume_lut entry in Q2.14; the result is truncated toward zero
// and saturated to 16 bits.
//
// Registers (index = offset from 3000_0080h, in dwords):
//   0 CTRL   W: [0] play, [1] flush (drop the queue, the ring and the read
//               under way, whose data is then ignored), [25:16] with flush:
//               the samples into a frame the next one is
//            R: [0] play, [1] queue slot free, [2] nothing left to fetch,
//               [3] ring empty
//   1 EVENTS R: [0] a frame's first sample played, [1] the queue slot came
//               free; W: ones clear
//   2 COUNT  R: samples played, since reset
//   3 LBA    W: the next run's card sector
//   4 RUN    W: queues a run, if the slot is free: [6:0] dword in the
//               sector, [7] silent, [31:8] samples
//   5 VOLUME W: [15:0] output port 0 (left), [31:16] port 1, Q2.14
//   6 ROUTE  W: [1:0] port 0, [3:2] port 1: bit 0 the left channel, bit 1
//               the right one
//
// For the test bench: sim_tick replaces the 44.1 kHz clock while sim_tick_en,
// raw_left/raw_right are the samples before the audio control, ready says a
// tick would not find the ring empty with a read under way, events is
// EVENTS != 0 (the firmware has something to do), playing the play bit, and
// dry that a tick now would be past the end.
module cd_audio #(
    parameter int CLOCK_HZ = 100_000_000
) (
    input  wire         clk, reset,
    input  wire         reg_we,
    input  wire [2:0]   reg_waddr, reg_raddr,
    input  wire [31:0]  reg_wdata,
    output logic [31:0] reg_rdata,
    // sd_disk's audio port, reading slot 2.
    output logic        sd_req,
    output logic [31:0] sd_lba,
    output logic [5:0]  sd_count,
    input  wire         sd_accept, sd_done,
    input  wire [7:0]   sd_error,
    input  wire [11:0]  sd_buf_addr,
    input  wire         sd_buf_we,
    input  wire [31:0]  sd_buf_wdata,
    // 44.1 kHz samples for sb_resampler: sample_valid marks one taking
    // effect, sample_phase is the fraction of a period since.
    output logic        sample_valid,
    output logic signed [15:0] sample_left, sample_right,
    output logic [15:0] sample_phase,
    input  wire         sim_tick_en, sim_tick,
    output logic signed [15:0] raw_left, raw_right,
    output wire         ready, events, playing, dry
);
    localparam int RING_BITS = 14;
    localparam logic [31:0] PHASE_STEP = 32'((64'd44100 << 32) / CLOCK_HZ);

    localparam logic [2:0] A_CTRL = 3'd0, A_EVENTS = 3'd1, A_COUNT = 3'd2, A_LBA = 3'd3, A_RUN = 3'd4,
                           A_VOLUME = 3'd5, A_ROUTE = 3'd6;

    // ---- The queue ------------------------------------------------------
    // cur is being fetched; next waits. A run's position is a card dword,
    // its length dwords.
    logic play;
    logic cur_valid, cur_silent, next_valid, next_silent;
    logic [38:0] cur_dword, next_dword;
    logic [31:0] cur_left, next_left;
    logic [31:0] lba_w;
    logic signed [15:0] gain [2];
    logic [1:0] route [2];
    logic [1:0] event_bits;
    logic [31:0] count;

    // ---- The ring --------------------------------------------------------
    (* ram_style = "block" *) logic [31:0] ring [0:(1 << RING_BITS) - 1];
    logic [RING_BITS:0] wp, rp;
    wire [RING_BITS:0] used = wp - rp;
    wire [RING_BITS:0] room = (RING_BITS+1)'(1 << RING_BITS) - used;
    wire ring_empty = used == 0;

    // The read under way: it starts take dwords into its first sector at
    // skip, and lands at wp. discard drops one that a flush overtook.
    logic busy, discard;
    logic [6:0] skip;
    logic [12:0] take;
    // Zeros still to write at wp: a silent run, or a failed read.
    logic [31:0] zeros;
    wire idle = !cur_valid && !next_valid && !busy && zeros == 0;

    // The next request: up to 32 sectors, the rest of the run, as long as
    // the ring has room for all of it.
    wire [6:0] cur_skip = cur_dword[6:0];
    wire [32:0] cur_span = 33'(cur_skip) + 33'(cur_left);
    wire [5:0] want_sectors = cur_span > 33'd4096 ? 6'd32 : 6'((cur_span + 33'd127) >> 7);
    wire [12:0] want_room = {want_sectors, 7'b0};
    wire [12:0] want_take = cur_span > 33'd4096 ? 13'(13'd4096 - 13'(cur_skip)) : 13'(cur_left);
    wire can_read = !flush && cur_valid && !cur_silent && cur_left != 0 && !busy && zeros == 0 &&
                    room >= (RING_BITS+1)'(want_room);


    wire write_run = reg_we && reg_waddr == A_RUN && !next_valid;
    wire flush = reg_we && reg_waddr == A_CTRL && reg_wdata[1];

    // The 44.1 kHz tick.
    logic [31:0] phase;
    logic [15:0] phase_d [2];
    wire tick = sim_tick_en ? sim_tick : 33'(phase) + 33'(PHASE_STEP) > 33'hffffffff;

    // What a tick does now.
    wire take_sample = play && !ring_empty;
    wire past_end = play && ring_empty && idle;
    logic [9:0] frame_sample;   // 0 to 587 into the frame
    assign ready = !play || !ring_empty || idle;
    assign events = event_bits != 0;
    assign playing = play;
    assign dry = ring_empty && idle;

    always_comb
        case (reg_raddr)
            A_CTRL: reg_rdata = {28'b0, ring_empty, idle, !next_valid, play};
            A_EVENTS: reg_rdata = {30'b0, event_bits};
            A_COUNT: reg_rdata = count;
            default: reg_rdata = '0;
        endcase

    // Ring writes: card data or zeros, never both.
    wire card_write = sd_buf_we && busy && !discard && sd_buf_addr >= 12'(skip) &&
                      {1'b0, sd_buf_addr - 12'(skip)} < take;
    wire [RING_BITS-1:0] card_at = RING_BITS'(wp + (RING_BITS+1)'(sd_buf_addr - 12'(skip)));
    wire zero_write = zeros != 0 && room != 0;
    // One write port, so the ring maps to block RAM: with the two writes
    // apart, synthesis builds it from LUTs.
    wire ring_we = card_write || zero_write;
    wire [RING_BITS-1:0] ring_waddr = card_write ? card_at : wp[RING_BITS-1:0];
    wire [31:0] ring_wdata = card_write ? sd_buf_wdata : 32'b0;
    logic [31:0] ring_q;
    always_ff @(posedge clk) begin
        if (ring_we)
            ring[ring_waddr] <= ring_wdata;
        ring_q <= ring[rp[RING_BITS-1:0]];
    end

    // The output: the sample popped at a tick (in ring_q the clock after),
    // the audio control, then 16 bits.
    logic popped, out1, out2, out3;
    logic signed [16:0] port_sum [2];
    logic signed [32:0] product [2];
    logic signed [15:0] raw_l1, raw_r1, raw_l2, raw_r2;
    function automatic logic signed [15:0] limit(input logic signed [32:0] p);
        logic signed [32:0] t;
        t = (p + (p < 0 ? 33'sd16383 : 33'sd0)) >>> 14;
        return t > 33'sd32767 ? 16'sh7fff : t < -33'sd32768 ? 16'sh8000 : 16'(t);
    endfunction
    wire signed [15:0] in_l = popped ? $signed(ring_q[15:0]) : 16'sd0;
    wire signed [15:0] in_r = popped ? $signed(ring_q[31:16]) : 16'sd0;

    always_ff @(posedge clk) begin
        sample_valid <= 0;
        phase_d[0] <= phase[31:16];
        phase_d[1] <= phase_d[0];
        sample_phase <= phase_d[1];
        if (reset) begin
            play <= 0;
            cur_valid <= 0;
            next_valid <= 0;
            busy <= 0;
            discard <= 0;
            zeros <= 0;
            sd_req <= 0;
            wp <= 0;
            rp <= 0;
            count <= 0;
            frame_sample <= 0;
            event_bits <= 0;
            phase <= 0;
            popped <= 0;
            out1 <= 0;
            out2 <= 0;
            out3 <= 0;
            gain[0] <= 16'sd16384;
            gain[1] <= 16'sd16384;
            route[0] <= 2'd1;
            route[1] <= 2'd2;
        end else begin
            if (!sim_tick_en)
                phase <= phase + PHASE_STEP;

            // Registers.
            if (reg_we) case (reg_waddr)
                A_CTRL: play <= reg_wdata[0];
                A_EVENTS: event_bits <= event_bits & ~reg_wdata[1:0];
                A_LBA: lba_w <= reg_wdata;
                A_VOLUME: {gain[1], gain[0]} <= reg_wdata;
                A_ROUTE: {route[1], route[0]} <= reg_wdata[3:0];
                default: ;
            endcase
            if (write_run) begin
                next_valid <= 1;
                next_silent <= reg_wdata[7];
                next_dword <= {lba_w, reg_wdata[6:0]};
                next_left <= 32'(reg_wdata[31:8]);
            end

            // The queue moves on when the run being fetched is done.
            if (cur_valid && cur_left == 0 && !write_run) begin
                cur_valid <= next_valid;
                cur_silent <= next_silent;
                cur_dword <= next_dword;
                cur_left <= next_left;
                if (next_valid) begin
                    next_valid <= 0;
                    event_bits[1] <= 1;
                end
            end else if (!cur_valid && next_valid && !write_run) begin
                cur_valid <= 1;
                cur_silent <= next_silent;
                cur_dword <= next_dword;
                cur_left <= next_left;
                next_valid <= 0;
                event_bits[1] <= 1;
            end

            // Card reads.
            if (sd_accept)
                sd_req <= 0;
            if (can_read) begin
                sd_req <= 1;
                sd_lba <= cur_dword[38:7];
                sd_count <= want_sectors;
                skip <= cur_skip;
                take <= want_take;
                busy <= 1;
                cur_dword <= cur_dword + 39'(want_take);
                cur_left <= cur_left - 32'(want_take);
            end else if (cur_valid && cur_silent && cur_left != 0 && !busy && zeros == 0) begin
                zeros <= cur_left;
                cur_left <= 0;
            end
            if (sd_done && busy) begin
                busy <= 0;
                discard <= 0;
                if (!discard) begin
                    if (sd_error == 0)
                        wp <= wp + (RING_BITS+1)'(take);
                    else
                        zeros <= 32'(take);
                end
            end
            if (zero_write) begin
                wp <= wp + 1'b1;
                zeros <= zeros - 1'b1;
            end

            // Ticks.
            popped <= 0;
            if (tick) begin
                if (take_sample)
                    rp <= rp + 1'b1;
                popped <= take_sample;
                if (take_sample || past_end) begin
                    count <= count + 1'b1;
                    frame_sample <= frame_sample == 10'd587 ? 10'd0 : frame_sample + 1'b1;
                    if (frame_sample == 0)
                        event_bits[0] <= 1;
                end
            end
            out1 <= tick;
            out2 <= out1;
            out3 <= out2;
            sample_valid <= out3;

            if (flush) begin
                cur_valid <= 0;
                next_valid <= 0;
                zeros <= 0;
                wp <= wp;
                rp <= wp;
                frame_sample <= reg_wdata[25:16];
                discard <= busy && !sd_done;
                popped <= 0;
            end
        end

        // The audio control.
        for (int p = 0; p < 2; p++) begin
            port_sum[p] <= (route[p][0] ? 17'(in_l) : 17'sd0) + (route[p][1] ? 17'(in_r) : 17'sd0);
            product[p] <= 33'(port_sum[p]) * 33'(gain[p]);
        end
        raw_l1 <= in_l;
        raw_r1 <= in_r;
        raw_l2 <= raw_l1;
        raw_r2 <= raw_r1;
        if (out3) begin
            sample_left <= limit(product[0]);
            sample_right <= limit(product[1]);
            raw_left <= raw_l2;
            raw_right <= raw_r2;
        end
    end
endmodule
