// The G3D core on the board's memory bus, as PCI function 00:04.0
// (pci_config) beside the ViRGE, which shows what the core draws. Both use
// the same DDR3 port.
//
// BAR0, 64 KiB:
//   0000h  R  47334431h ("1D3G" in memory)
//   0004h  R  bits 11-0 free dwords in the command FIFO, 16 the core is idle
//             and all commands and uploads are through; W bit 0: reset the core
//   0008h  R  the fence register
//   000ch  R  the first byte of the core's memory in DDR3, 0010h its size
//   0014h  R  busy units (g3d.busy_units), 0018h a counter of clocks
//   001ch  the counters (g3d_counters). W: take a snapshot. R: bit 0 it is
//             not there yet, 15-8 how many counters there are
//   0400h  R  the snapshot, 48 bits every 8 bytes; g3d_pkg has their order
//   8000h-ffffh  W  the command FIFO: a dword at any of these addresses is the
//             next of the command stream (g3d_cp). The bus waits while it is full.
// BAR1, 32 MiB: DDR3 from E000000h on. The core's commands take DDR3 addresses.
//   Writes only reach the core's own memory. They are collected into lines,
//   and commands written after them see them. Reads go to DDR3 as well.
//
// Neither the 486's caches nor the RAM cache know of the core: it must not
// use memory below E000000h that the CPU writes. Its own writes are confined
// to its memory and the ViRGE's.
//
// Without FULL the core is only there for the Voodoo Graphics (g3d.sv): there
// is no function 00:04.0, and the counters are only read over JTAG.
module g3d_device #(
    parameter bit FULL = 1,
    parameter logic [27:0] MEMORY = 28'he400000,
    parameter logic [27:0] MEMORY_END = 28'hf7c0000,       // the ViRGE's memory is behind the VGA's, at f800000h
    parameter int FIFO = 2048,
    parameter bit VOODOO = 0,
    parameter bit VOODOO_TWO_TMUS = 0      // a Voodoo Graphics usually has one texture unit
) (
    input  wire clk, reset,
    input  wire enable,                    // of PCI memory space
    input  wire [31:16] bar0,
    input  wire [31:25] bar1,
    // The Voodoo Graphics that draws with the core, PCI function 00:05.0
    input  wire voodoo_enable,
    input  wire [31:24] voodoo_bar,
    input  wire [31:0] voodoo_init,
    output wire voodoo_display,
    output wire [27:4] voodoo_display_base,
    output wire [10:0] voodoo_display_width, voodoo_display_height,
    output wire voodoo_gamma_we,
    output wire [5:0] voodoo_gamma_addr,
    output wire [23:0] voodoo_gamma_data,
    input  wire voodoo_vblank,
    // The counters: what the 486's bus does (ram_counters), and a second reader
    input  wire [2:0] cpu_cycle,           // to a device, RAM read, RAM write
    input  wire counters_ask,
    output wire counters_busy,
    input  wire [6:0] counters_index,
    output wire [47:0] counters_value,
    // The memory bus. `claimed` depends on the address alone.
    input  wire cyc, stb, we,
    input  wire [31:2] addr,
    input  wire [3:0] sel,
    input  wire [31:0] wdata,
    output wire claimed, stall,
    output logic ack,
    output logic [31:0] rdata,
    // The ViRGE's DDR3 port
    input  wire video_cyc, video_stb, video_we,
    input  wire [27:4] video_addr,
    input  wire [15:0] video_sel,
    input  wire [127:0] video_wdata,
    output wire video_stall, video_ack,
    // The DDR3 port of both; replies come in order
    output wire ddr_cyc,
    output logic ddr_stb, ddr_we,
    output logic [27:4] ddr_addr,
    output logic [15:0] ddr_sel,
    output logic [127:0] ddr_wdata,
    input  wire ddr_stall, ddr_ack,
    input  wire [127:0] ddr_rdata
);
    // =============================================================== host
    typedef enum logic [2:0] {IDLE, REGISTER, SETTLE, READ, VOODOO_READ, COUNTER} state_t;
    state_t state;
    wire hit0 = FULL && enable && addr[31:16] == bar0;
    wire hit1 = FULL && enable && addr[31:25] == bar1;
    wire hit2 = VOODOO && voodoo_enable && addr[31:24] == voodoo_bar;
    assign claimed = hit0 || hit1 || hit2;
    logic [27:2] at;                       // of a read
    logic fifo_room, upload_room;
    wire to_fifo = hit0 && addr[15];
    wire voodoo_ready;
    assign stall = state != IDLE || (we && (to_fifo ? !fifo_room : (hit1 && !upload_room) || (hit2 && !voodoo_ready)));
    wire take = cyc && stb && claimed && !stall;

    // ============================================================= Voodoo
    // It has the core for itself or not at all: `drives` says who does. Who
    // has something to do gets it when the other has finished, and the core is
    // reset in between. The Voodoo then writes all the registers it needs.
    logic drives, voodoo_granted, voodoo_fresh, voodoo_reset;
    wire voodoo_wants, voodoo_cmd_valid, voodoo_cmd_ready;
    wire [31:0] voodoo_cmd;
    wire voodoo_rvalid;
    wire [31:0] voodoo_rdata;
    // Texels, lines that the CPU reads, and the Voodoo's own queue in DDR3
    wire texel_valid, texel_ready;
    wire [27:2] texel_addr;
    wire [3:0] texel_sel;
    wire [31:0] texel_data;
    wire line_asked, line_taken, line_reply;
    wire [27:4] line_wanted;
    wire spill_valid, spill_ready, spill_ack, fill_valid, fill_ready, fill_reply;
    wire [27:4] spill_line, fill_line;
    wire [127:0] spill_data;
    wire uploads_done, core_idle;
    wire [31:0] fence;
    wire [g3d_pkg::VOODOO_EVENTS-1:0] voodoo_events;
    if (VOODOO) begin : with_voodoo
        voodoo #(.TWO_TMUS(VOODOO_TWO_TMUS)) card (
            .clk, .reset, .host_valid(cyc && stb && hit2 && state == IDLE), .host_we(we), .host_addr(addr[23:2]), .host_sel(sel),
            .host_wdata(wdata), .host_ready(voodoo_ready), .host_rvalid(voodoo_rvalid), .host_rdata(voodoo_rdata), .init_enable(voodoo_init),
            .want(voodoo_wants), .granted(voodoo_granted), .fresh(voodoo_fresh),
            .cmd_valid(voodoo_cmd_valid), .cmd_data(voodoo_cmd), .cmd_ready(voodoo_cmd_ready), .fence, .core_idle(core_idle || !drives),
            .wr_valid(texel_valid), .wr_addr(texel_addr), .wr_sel(texel_sel), .wr_data(texel_data), .wr_ready(texel_ready), .wr_idle(uploads_done),
            .rd_valid(line_asked), .rd_line(line_wanted), .rd_ready(line_taken), .rd_reply(line_reply), .rd_data(ddr_rdata),
            .spill_valid, .spill_line, .spill_data, .spill_ready, .spill_ack, .fill_valid, .fill_line, .fill_ready, .fill_reply, .fill_data(ddr_rdata),
            .display_on(voodoo_display), .display_base(voodoo_display_base), .display_width(voodoo_display_width),
            .display_height(voodoo_display_height), .gamma_we(voodoo_gamma_we), .gamma_addr(voodoo_gamma_addr),
            .gamma_data(voodoo_gamma_data), .vblank(voodoo_vblank), .events(voodoo_events)
        );
        if (FULL) begin : shared
            logic [5:0] calm;                  // clocks without work for the one who has the core
            logic leaving;
            always_ff @(posedge clk) begin
                voodoo_fresh <= 1'b0;
                voodoo_reset <= 1'b0;
                if (resetting != 0) calm <= '0;
                else if (drives) begin
                    // Once it is not granted any more, the Voodoo starts nothing new
                    calm <= voodoo_wants || !core_idle || !leaving ? '0 : calm + 1'b1;
                    leaving <= cmd_valid && !voodoo_wants;
                    voodoo_granted <= !leaving;
                    if (calm == '1) begin
                        drives <= 1'b0;
                        voodoo_reset <= 1'b1;
                    end
                end else begin
                    voodoo_granted <= 1'b0;
                    calm <= !voodoo_wants || cmd_valid || push || count != 0 || !core_idle || !settled ? '0 : calm + 1'b1;
                    if (calm == '1) begin
                        drives <= 1'b1;
                        leaving <= 1'b1;       // grants when the core has been reset
                        voodoo_reset <= 1'b1;
                        voodoo_fresh <= 1'b1;
                    end
                end
                if (reset) {drives, leaving, voodoo_granted, calm} <= '0;
            end
        end else begin : alone
            assign {drives, voodoo_fresh, voodoo_reset} = 3'b100;
            always_ff @(posedge clk) voodoo_granted <= !reset && resetting == 0 && !core_reset && !core_deaf;
        end
    end else begin : no_voodoo
        assign {voodoo_display, voodoo_display_base, voodoo_display_width, voodoo_display_height} = '0;
        assign {voodoo_gamma_we, voodoo_gamma_addr, voodoo_gamma_data, voodoo_rvalid, voodoo_rdata, voodoo_ready} = '0;
        assign {drives, voodoo_granted, voodoo_fresh, voodoo_reset, voodoo_wants, voodoo_cmd_valid, voodoo_cmd} = '0;
        assign {texel_valid, texel_addr, texel_sel, texel_data, line_asked, line_wanted} = '0;
        assign {spill_valid, spill_line, spill_data, fill_valid, fill_line, voodoo_events} = '0;
    end

    // Commands
    logic push;
    logic [31:0] dword;
    wire [$clog2(FIFO):0] count;
    wire cmd_valid, cmd_ready;
    wire [31:0] cmd_data;
    logic clear;                           // by the native interface: also what is in its FIFO
    logic core_reset;
    logic core_deaf;                       // a reset leaves replies due that the core no longer expects
    logic forget;                          // the FIFO, with this reset: not when the core changes hands
    logic settled;                         // no upload is under way: commands may go on
    logic [4:0] resetting;
    always_ff @(posedge clk) begin
        push <= take && we && to_fifo && sel == 4'hf;
        dword <= wdata;
        fifo_room <= count < ($clog2(FIFO)+1)'(FIFO - 4);
        clear <= take && we && hit0 && addr[15:2] == 14'h1 && sel[0] && wdata[0];
        if ((clear && !drives) || voodoo_reset) resetting <= '1;
        else if (resetting != 0) resetting <= resetting - 1'b1;
        if (reset) resetting <= '1;
        core_reset <= resetting != 0;
        if (reset || clear) forget <= 1'b1;
        else if (resetting == 0) forget <= 1'b0;
    end
    // The native interface's last fence: the Voodoo has its own numbers, and
    // the core forgets them all when it changes hands
    logic [31:0] own_fence, fence_q;
    always_ff @(posedge clk) begin
        fence_q <= fence;
        if (fence != fence_q && !drives && !core_reset) own_fence <= fence;
        if (reset || forget) own_fence <= '0;
    end
    // (from the change of hands on: the reset comes two clocks later)
    wire cmd_goes = settled && !drives && !voodoo_reset && resetting == 0 && !core_reset && !core_deaf;
    if (FULL) begin : command_queue
        g3d_bfifo #(.W(32), .DEPTH(FIFO)) commands (
            .clk, .reset(reset || clear || forget), .push, .din(dword), .pop(cmd_valid && cmd_ready && cmd_goes), .dout(cmd_data), .valid(cmd_valid), .count
        );
    end else begin : no_command_queue
        assign {cmd_valid, cmd_data, count} = '0;
    end

    // Uploads: a line is sent when it is full, when another one is written
    // to, when a command or a read follows, or after a while
    logic line_valid;
    logic [27:4] line;
    logic [15:0] line_sel;
    logic [127:0] line_data;
    logic [4:0] quiet;
    // The bus has a long way behind it: its writes start from registers here
    logic write1, other;                   // a write to BAR1, another native access
    logic [27:2] write_to;
    logic [3:0] write_sel;
    logic [31:0] write_data;
    always_ff @(posedge clk) begin
        write1 <= take && we && hit1 && !reset;
        other <= take && !(we && hit1) && !hit2;
        write_to <= {3'b111, addr[24:2]};
        write_sel <= sel;
        write_data <= wdata;
    end
    // The Voodoo's texels take the same way
    wire texel = texel_valid && texel_ready;
    assign texel_ready = upload_room && !write1;
    wire collect = write1 || texel;
    wire [27:2] to = write1 || !VOODOO ? write_to : texel_addr;
    wire [27:4] line_to = to[27:4];
    wire [3:0] to_sel = write1 || !VOODOO ? write_sel : texel_sel;
    wire [31:0] to_data = write1 || !VOODOO ? write_data : texel_data;
    wire line_full = &line_sel;
    wire send = line_valid && (line_full || quiet == 0 || (collect && line_to != line) || other);
    wire upq_valid, upq_full, upq_pop;
    wire [4:0] upq_count;
    wire [168:0] upq;                      // bit 168: a line of the Voodoo's queue
    // Lines sent that are not in memory yet
    logic [7:0] uploads_out;
    wire upload_ack;
    assign uploads_done = !line_valid && uploads_out == 0;
    assign spill_ready = upload_room && !send;
    g3d_fifo #(.W(169), .DEPTH(16)) uploads (
        .clk, .reset, .push(send || (spill_valid && spill_ready)), .din(send || !VOODOO ? {1'b0, line, line_sel, line_data} : {1'b1, spill_line, 16'hffff, spill_data}), .pop(upq_pop), .dout(upq), .valid(upq_valid), .full(upq_full), .count(upq_count)
    );
    always_ff @(posedge clk) begin
        upload_room <= upq_count < 5'd12;
        if (send) begin
            line_valid <= 1'b0;
            line_sel <= '0;
        end
        if (quiet != 0) quiet <= quiet - 1'b1;
        if (collect) begin
            line_valid <= {line_to, 4'b0} >= MEMORY && {line_to, 4'b0} < MEMORY_END;
            line <= line_to;
            quiet <= '1;
            for (int i = 0; i < 4; i++)
                if (to_sel[i]) begin
                    line_sel[4*to[3:2] + i] <= 1'b1;
                    line_data[32*to[3:2] + 8*i +: 8] <= to_data[8*i +: 8];
                end
        end
        settled <= uploads_done && !collect && !send;
        if (reset) {line_valid, line_sel, settled} <= '0;
    end

    // Reads
    wire [15:0] busy_units;
    logic [31:0] clocks;
    logic all_idle;
    logic read_asked;
    logic [3:0] counter_wait;
    logic own_ask;
    wire [47:0] own_value;
    wire read_take, read_reply;
    always_ff @(posedge clk) begin
        ack <= 1'b0;
        own_ask <= take && we && hit0 && addr[15:2] == 14'h7;
        clocks <= clocks + 1'b1;
        all_idle <= core_idle && uploads_done && !write1 && count == 0 && !push && !core_reset;
        case (state)
            IDLE: if (take) begin
                at <= {3'b111, addr[24:2]};
                if (we) ack <= 1'b1;
                else state <= hit0 ? REGISTER : hit1 ? SETTLE : VOODOO_READ;
            end
            REGISTER: if (FULL) begin
                case (at[15:2])
                    14'h0: rdata <= 32'h47334431;
                    14'h1: rdata <= {15'b0, all_idle, 4'b0, 12'(FIFO - 4) - 12'(count > ($clog2(FIFO)+1)'(FIFO - 4) ? FIFO - 4 : 32'(count))};
                    14'h2: rdata <= VOODOO ? own_fence : fence;
                    14'h3: rdata <= 32'(MEMORY);
                    14'h4: rdata <= 32'(MEMORY_END - MEMORY);
                    14'h5: rdata <= {16'b0, busy_units};
                    14'h6: rdata <= clocks;
                    14'h7: rdata <= {16'b0, 8'(g3d_pkg::ALL_EVENTS), 7'b0, counters_busy};
                    default: rdata <= '0;
                endcase
                counter_wait <= '1;
                if (at[15:10] == 6'd1) state <= COUNTER;
                else begin
                    ack <= 1'b1;
                    state <= IDLE;
                end
            end
            COUNTER: if (FULL) begin                 // the index has gone to the counters
                counter_wait <= counter_wait - 1'b1;
                rdata <= at[2] ? {16'b0, own_value[47:32]} : own_value[31:0];
                if (counter_wait == 0) begin
                    ack <= 1'b1;
                    state <= IDLE;
                end
            end
            SETTLE: if (FULL && uploads_done) begin
                read_asked <= 1'b1;
                state <= READ;
            end
            VOODOO_READ: if (voodoo_rvalid) begin
                rdata <= voodoo_rdata;
                ack <= 1'b1;
                state <= IDLE;
            end
            READ: if (FULL) begin
                if (read_take) read_asked <= 1'b0;
                if (read_reply) begin
                    rdata <= ddr_rdata[32*at[3:2] +: 32];
                    ack <= 1'b1;
                    state <= IDLE;
                end
            end
        endcase
        if (reset) begin
            state <= IDLE;
            read_asked <= 1'b0;
        end
    end

    // =============================================================== core
    logic [g3d_pkg::ALL_EVENTS-1:0] events;
    wire core_cyc, core_stb, core_we, core_stall, core_ack;
    wire [27:4] core_addr;
    wire [15:0] core_sel;
    wire [127:0] core_wdata;
    assign voodoo_cmd_ready = cmd_ready && drives;
    g3d #(.FULL(FULL), .UNITS(FULL || VOODOO_TWO_TMUS ? 2 : 1)) core (
        .clk, .reset(core_reset || core_deaf), .cmd_valid(drives ? voodoo_cmd_valid : cmd_valid && cmd_goes),
        .cmd_data(drives ? voodoo_cmd : cmd_data), .cmd_ready, .fence, .idle(core_idle), .busy_units, .events(events[g3d_pkg::EVENTS-1:0]),
        .mem_cyc(core_cyc), .mem_stb(core_stb), .mem_we(core_we), .mem_addr(core_addr), .mem_sel(core_sel), .mem_wdata(core_wdata),
        .mem_stall(core_stall), .mem_ack(core_ack && !core_deaf), .mem_rdata(ddr_rdata)
    );
    wire core_writable = ({core_addr, 4'b0} >= MEMORY && {core_addr, 4'b0} < MEMORY_END) || core_addr[27:23] == 5'h1f;

    // =============================================================== port
    // The ViRGE, the core, uploads and the CPU's reads in turn, up to 16
    // requests each. The output is a register, the owners of the requests
    // under way are in a queue. The Voodoo's queue shares the uploads' and the
    // CPU's turns; `second` tells it from them.
    logic ask_read, ask_second;            // the request of the CPU's turn
    logic [27:4] ask_line;
    wire read_go;
    if (VOODOO) begin : reads
        logic valid;
        wire next = !valid || read_go;
        assign fill_ready = next;
        assign line_taken = next && !fill_valid;
        assign read_take = next && !fill_valid && !line_asked;
        always_ff @(posedge clk) begin
            if (next) begin
                valid <= fill_valid || line_asked || read_asked;
                ask_second <= fill_valid;
                ask_line <= fill_valid ? fill_line : line_asked ? line_wanted : at[27:4];
            end
            if (reset) valid <= 1'b0;
        end
        assign ask_read = valid;
    end else begin : reads
        assign {ask_read, ask_second, ask_line} = {read_asked, 1'b0, at[27:4]};
        assign read_take = read_go;
        assign {fill_ready, line_taken} = '0;
    end
    typedef enum logic [1:0] {VIDEO, CORE, UPLOAD, CPU} owner_t;
    wire [3:0] asks = {ask_read, upq_valid, core_stb && !core_deaf, video_stb};
    owner_t owner, pick;
    logic [3:0] beats;
    wire owners_room;
    wire free = (!ddr_stb || !ddr_stall) && owners_room;
    always_comb begin
        pick = owner;
        if (!asks[owner] || beats == '1)
            for (int i = 3; i >= 1; i--) if (asks[owner + 2'(i)]) pick = owner_t'(owner + 2'(i));
    end
    wire go = free && asks[pick];
    assign video_stall = !(free && pick == VIDEO);
    assign core_stall = !(free && pick == CORE);
    assign upq_pop = free && pick == UPLOAD && upq_valid;
    assign read_go = free && pick == CPU && ask_read;
    always_ff @(posedge clk) begin
        if (go) begin
            owner <= pick;
            beats <= pick != owner ? 4'd1 : beats + 4'(beats != '1);
        end
        if (!ddr_stb || !ddr_stall) ddr_stb <= go;
        if (free)
            case (pick)
                VIDEO: {ddr_we, ddr_addr, ddr_sel, ddr_wdata} <= {video_we, video_addr, video_sel, video_wdata};
                CORE: {ddr_we, ddr_addr, ddr_sel, ddr_wdata} <= {core_we, core_addr, core_sel & {16{core_writable || !core_we}}, core_wdata};
                UPLOAD: {ddr_we, ddr_addr, ddr_sel, ddr_wdata} <= {1'b1, upq[167:0]};
                CPU: {ddr_we, ddr_addr, ddr_sel, ddr_wdata} <= {1'b0, ask_line, 16'hffff, 128'b0};
            endcase
        uploads_out <= uploads_out + 8'(send) - 8'(upload_ack);
        if (reset) begin
            owner <= VIDEO;
            {ddr_stb, beats, uploads_out} <= '0;
        end
    end
    wire owner_t replying;
    wire replying_second;
    wire second = pick == UPLOAD ? upq[168] : pick == CPU && ask_second;
    wire [6:0] owners_count;
    wire owners_valid;
    assign owners_room = owners_count < 7'd62;
    g3d_fifo #(.W(3), .DEPTH(64)) owners (
        .clk, .reset, .push(go), .din({second, pick}), .pop(ddr_ack), .dout({replying_second, replying}), .valid(owners_valid), .full(), .count(owners_count)
    );
    assign video_ack = ddr_ack && replying == VIDEO;
    assign core_ack = ddr_ack && replying == CORE;
    assign upload_ack = ddr_ack && replying == UPLOAD && !replying_second;
    assign spill_ack = ddr_ack && replying == UPLOAD && replying_second;
    assign read_reply = FULL && ddr_ack && replying == CPU && !replying_second && state == READ;
    assign line_reply = ddr_ack && replying == CPU && !replying_second && !(FULL && state == READ);
    assign fill_reply = ddr_ack && replying == CPU && replying_second;
    assign ddr_cyc = ddr_stb || owners_valid || video_cyc || core_cyc;
    // The core's requests under way
    logic [6:0] core_out;
    always_ff @(posedge clk) begin
        core_out <= core_out + 7'(go && pick == CORE) - 7'(core_ack);
        if (reset) core_out <= '0;
        core_deaf <= !reset && (core_reset || core_deaf) && core_out != 0;
    end

    // =========================================================== counters
    import g3d_pkg::*;
    logic write_q, hit2_q, native_q, stall_q, to_frame, stb_q, stall2_q, send_q, full_q, go_q;
    owner_t pick_q;
    logic core_we_q;
    always_ff @(posedge clk) begin
        {write_q, hit2_q, native_q} <= {we, cyc && stb && hit2, cyc && stb && (hit0 || hit1)};
        stall_q <= stall;
        to_frame <= addr[23:22] == 2'b01;
        {stb_q, stall2_q} <= {ddr_stb, ddr_stall};
        {go_q, pick_q, core_we_q} <= {go, pick, core_we};
        {send_q, full_q} <= {send, line_full};
        events[EV_CLOCKS] <= 1'b1;
        events[EV_CPU +: 3] <= cpu_cycle;
        events[EV_NATIVE +: 3] <= {state inside {REGISTER, SETTLE, READ, COUNTER}, native_q && write_q && stall_q, native_q && write_q && !stall_q};
        events[EV_HOST +: 5] <= {hit2_q && !write_q && !stall_q && to_frame, hit2_q && !write_q && !stall_q, state == VOODOO_READ, hit2_q && write_q && stall_q,
                                 hit2_q && write_q && !stall_q};
        events[EV_PORT +: 2] <= {stb_q && stall2_q, stb_q && !stall2_q};
        events[EV_OWNERS +: 5] <= {go_q && pick_q == CPU, go_q && pick_q == UPLOAD, go_q && pick_q == CORE && core_we_q, go_q && pick_q == CORE && !core_we_q,
                                   go_q && pick_q == VIDEO};
        events[EV_UPLOADS +: 2] <= {send_q && full_q, send_q};
    end
    assign events[EV_VOODOO +: VOODOO_EVENTS] = voodoo_events;
    g3d_counters #(.N(ALL_EVENTS)) counters (
        .clk, .reset, .events, .ask(own_ask || counters_ask), .busy(counters_busy), .index({counters_index, at[9:3]}), .value({counters_value, own_value})
    );
endmodule
