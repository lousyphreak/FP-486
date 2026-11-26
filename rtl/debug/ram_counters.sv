module ram_counters #(
    parameter int WB_HZ = 100_000_000,
    parameter int CPU_DIV = 3
) (
    input  wire         clk, reset,
    input  wire         cyc, stb, we,
    input  wire [4:0]   addr,
    input  wire         start,
    output logic        ack,
    output logic [31:0] rdata,
    input  wire         cpu_tick, cycle_start, beat_done, cycle_done, brdy,
    input  wire         ram_data, cpu_write,
    input  wire         read_wait_slot, read_reply_held, post_wait_slot,
    input  wire         ram_stalled, ram_we,
    input  wire         perf_hit, perf_fill, perf_read_drain, perf_write_drain,
    input  wire         ddr_stb, ddr_offer, ddr_we, ddr_stall, ddr_ack, ddr_full_write,
    input  wire [1:0]   ddr_id, ddr_ack_id
);
    typedef enum logic [1:0] {IDLE, OTHER, RAM_READ, RAM_WRITE} cpu_cycle_t;
    cpu_cycle_t cpu_cycle;
    wire cpu_cycle_t start_cycle = !ram_data ? OTHER : cpu_write ? RAM_WRITE : RAM_READ;
    wire cpu_cycle_t sampled_cycle = cycle_start ? start_cycle : cpu_cycle;
    logic first_beat, bursting;
    logic [31:0] beat_clocks;

    logic [3:0] ddr_pending;
    logic ddr_pending_full;
    wire ddr_accept = ddr_stb && !ddr_stall;
    wire ddr_reply_we = ddr_ack_id[1];
    wire [1:0] ddr_reads_pending = {1'b0, ddr_pending[0]} + {1'b0, ddr_pending[1]};

    wire access = cyc && stb && !reset;
    wire control = access && we && addr == 0;
    logic running;
    // Register indices are shared with firmware/dos/rambench.c.
    logic [31:0] counts [3:31];

    always_ff @(posedge clk) begin
        ack <= access;
        if (access && !we)
            case (addr)
                0: rdata <= 32'h52414d01;
                1: rdata <= WB_HZ;
                2: rdata <= CPU_DIV;
                default: rdata <= counts[addr];
            endcase

        if (reset) begin
            cpu_cycle <= IDLE;
            first_beat <= 1'b0;
            bursting <= 1'b0;
            beat_clocks <= '0;
            ddr_pending <= '0;
            ddr_pending_full <= 1'b0;
        end else begin
            if (cpu_tick && sampled_cycle != IDLE)
                beat_clocks <= beat_clocks + 1'b1;
            if (cycle_start) begin
                cpu_cycle <= start_cycle;
                first_beat <= 1'b1;
            end
            if (beat_done) begin
                beat_clocks <= '0;
                if (first_beat)
                    bursting <= brdy && !cycle_done;
                first_beat <= 1'b0;
                if (cycle_done)
                    cpu_cycle <= IDLE;
            end
            if (ddr_accept) begin
                ddr_pending[ddr_id] <= 1'b1;
                if (ddr_we)
                    ddr_pending_full <= ddr_full_write;
            end
            if (ddr_ack)
                ddr_pending[ddr_ack_id] <= 1'b0;
        end

        if (reset || (control && start)) begin
            running <= !reset;
            for (int i = 3; i <= 31; i++)
                counts[i] <= '0;
        end else if (control) begin
            running <= 1'b0;
        end else if (running) begin
            counts[3] <= counts[3] + 1'b1;
            if (cpu_tick)
                case (sampled_cycle)
                    IDLE:      counts[4] <= counts[4] + 1'b1;
                    OTHER:     counts[5] <= counts[5] + 1'b1;
                    RAM_READ:  counts[8] <= counts[8] + 1'b1;
                    RAM_WRITE: counts[9] <= counts[9] + 1'b1;
                endcase
            if (beat_done && cpu_cycle == RAM_READ) begin
                counts[6] <= counts[6] + 1'b1;
                if (first_beat && brdy && !cycle_done) begin
                    counts[10] <= counts[10] + 1'b1;
                    counts[12] <= counts[12] + beat_clocks;
                end else if (!first_beat && bursting && beat_clocks > 1) begin
                    counts[14] <= counts[14] + (beat_clocks - 1'b1);
                end
            end
            if (beat_done && cpu_cycle == RAM_WRITE) begin
                counts[7] <= counts[7] + 1'b1;
                if (first_beat && brdy && !cycle_done) begin
                    counts[11] <= counts[11] + 1'b1;
                    counts[13] <= counts[13] + beat_clocks;
                end else if (!first_beat && bursting && beat_clocks > 1) begin
                    counts[15] <= counts[15] + (beat_clocks - 1'b1);
                end
            end
            if (cpu_cycle == RAM_READ && read_wait_slot)
                if (read_reply_held) counts[17] <= counts[17] + 1'b1;
                else counts[16] <= counts[16] + 1'b1;
            if (cpu_cycle == RAM_WRITE && post_wait_slot) counts[18] <= counts[18] + 1'b1;
            if (ram_stalled && !ram_we) counts[19] <= counts[19] + 1'b1;
            if (ram_stalled && ram_we)  counts[20] <= counts[20] + 1'b1;
            if (perf_hit)         counts[21] <= counts[21] + 1'b1;
            if (perf_fill)        counts[22] <= counts[22] + 1'b1;
            if (perf_read_drain)  counts[23] <= counts[23] + 1'b1;
            if (perf_write_drain) counts[24] <= counts[24] + 1'b1;
            if (ddr_ack && !ddr_reply_we) counts[25] <= counts[25] + 1'b1;
            if (ddr_ack && ddr_reply_we)  counts[26] <= counts[26] + 1'b1;
            if (ddr_ack && ddr_reply_we && ddr_pending_full) counts[27] <= counts[27] + 1'b1;
            if (ddr_offer && ddr_stall && !ddr_we) counts[28] <= counts[28] + 1'b1;
            if (ddr_offer && ddr_stall && ddr_we)  counts[29] <= counts[29] + 1'b1;
            if (|ddr_pending[1:0]) counts[30] <= counts[30] + {30'b0, ddr_reads_pending};
            if (|ddr_pending[3:2]) counts[31] <= counts[31] + 1'b1;
        end
    end
endmodule
