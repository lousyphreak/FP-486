// Connects synth_core, which holds the Roland synths, to the board: the I/O
// registers, the ROM window at E000000 in DDR3 and the MIDI stream. The host
// uploads a packed ROM image through the I/O ports while the synth is stopped,
// then sets RUN. Switching between the SC-55 and the MT-32 family means
// uploading the other image. synth_core.sv lists the models and the image
// layouts.
//
// I/O registers, 32 bits wide at 530h:
//   530h  read  ID, "SYNT"
//   534h  read  STATUS: 0 RUN, 3:1 model, 4 running, 5 loading, 6 write
//               refused while not stopped, 7 start refused because the image
//               header does not match an available model, 8 CPU fault (H8
//               or 8098), 9 SC-55 sub-CPU fault, 10 SC-55 omitted,
//               11 MT-32 omitted
//         write CONTROL: 0 RUN, 3:1 model, 7 clears bits 6 and 7
//   538h  ADDRESS: byte offset in the window for DATA, bits 21:2. With bit 31
//               set, DATA reads the information words below instead.
//   53Ch  DATA: each access moves ADDRESS on by four bytes. Writes use the
//               byte enables and are combined into 16-byte DDR3 writes. Reads
//               return the window contents. Both work only while stopped.
// Information words at ADDRESS 80000000h + 4n:
//   0 window base address, 1 H8 fault PC, 2 sub-CPU fault PC,
//   3 skipped SC-55 synthesis frames, 4 MIDI bytes refused while running,
//   5 version, 6 MT-32 partials started late
module synth_host #(
    parameter int CLOCK_HZ = 100_000_000
) (
    input  wire         clk, reset,
    input  wire         io_cyc, io_stb, io_we,
    input  wire [3:2]   io_addr,
    input  wire [3:0]   io_sel,
    input  wire [31:0]  io_wdata,
    output logic        io_ack,
    output logic [31:0] io_rdata,
    input  wire         midi_valid,
    input  wire [7:0]   midi_data,
    output wire         ddr_cyc, ddr_stb, ddr_we,
    output wire [27:4]  ddr_addr,
    output wire [15:0]  ddr_sel,
    output wire [127:0] ddr_wdata,
    input  wire         ddr_stall, ddr_ack,
    input  wire [127:0] ddr_rdata,
    output wire         pcm_valid,
    output wire signed [15:0] pcm_left, pcm_right,
    output logic [2:0]  model,
    output wire [4:0]   voice_slots,
    output wire         la32,
    output wire         running
);
    import memory_map_pkg::SC55_ROM_BASE;
    localparam logic [31:0] ID = 32'h544e5953;
    localparam logic [31:0] VERSION = 32'd2;
`ifdef NO_SC55
    localparam bit HAS_SC55 = 0;
`else
    localparam bit HAS_SC55 = 1;
`endif
`ifdef NO_MT32
    localparam bit HAS_MT32 = 0;
`else
    localparam bit HAS_MT32 = 1;
`endif

    // run is the register bit. core_run follows it once the upload buffer is
    // written out and no DDR3 request is outstanding.
    logic run = 1'b0, core_run = 1'b0, refused = 1'b0, header_bad = 1'b0;
    logic [21:2] address;
    logic info;
    logic [15:0] missed_frames = '0, refused_midi = '0;
    wire [15:0] late_partials;
    assign la32 = model[2];

    wire core_idle, image_bad, midi_ready, cpu_fault, sub_fault, frame_missed;
    wire core_read;
    wire [21:4] core_line;
    wire [12:0] sub_fault_pc;
    wire [23:0] h8_fault_pc;
    synth_core #(.CLOCK_HZ(CLOCK_HZ), .SC55(HAS_SC55), .MT32(HAS_MT32)) core (
        .clk, .reset, .run(core_run), .model, .idle(core_idle), .running, .image_bad,
        .midi_valid, .midi_data, .midi_ready,
        .rom_read(core_read), .rom_line(core_line), .rom_stall(ddr_stall), .rom_ack(ddr_ack), .rom_data(ddr_rdata),
        .pcm_valid, .pcm_left, .pcm_right, .voice_slots,
        .cpu_fault, .sub_fault, .h8_fault_pc, .sub_fault_pc, .frame_missed, .late_partials
    );
    // The host uses the window only while the core is stopped.
    wire stopped = !core_run && core_idle;

    // DDR3 requests are answered in order. Count those still outstanding.
    logic [3:0] outstanding = '0;
    wire request_accepted = ddr_stb && !ddr_stall;
    always_ff @(posedge clk)
        if (reset) outstanding <= '0;
        else outstanding <= outstanding + request_accepted - ddr_ack;

    // Upload line buffer. It also holds the line of a read-back, while no
    // upload is buffered.
    logic buffer_valid = 1'b0;
    logic [21:4] buffer_line;
    logic [15:0] buffer_mask;
    logic [127:0] buffer_data;

    // DDR3 requests from the upload buffer and read-back.
    logic own_stb = 1'b0, own_we;
    logic [21:4] own_line;
    assign ddr_stb = stopped ? own_stb : core_read;
    assign ddr_we = stopped && own_we;
    assign ddr_addr = SC55_ROM_BASE | 24'(stopped ? own_line : core_line);
    assign ddr_sel = stopped && own_we ? buffer_mask : 16'hffff;
    assign ddr_wdata = buffer_data;
    assign ddr_cyc = ddr_stb || outstanding != 0;

    // I/O accesses.
    typedef enum logic [2:0] {IO_IDLE, IO_FLUSH, IO_WRITE, IO_READ_WAIT, IO_READ, IO_READ_DATA} io_state_t;
    io_state_t io_state = IO_IDLE;
    wire io_access = io_cyc && io_stb && !io_ack && io_state == IO_IDLE;
    // The request is held from STB until its ACK.
    logic request_we;
    logic [3:0] request_sel;
    logic [31:0] request_data;
    wire [15:0] lane_mask = {12'b0, request_sel} << {address[3:2], 2'b00};
    logic [31:0] info_word;
    always_comb begin
        case (address[4:2])
            3'd0: info_word = {4'b0, SC55_ROM_BASE, 4'b0};
            3'd1: info_word = {8'b0, h8_fault_pc};
            3'd2: info_word = {19'b0, sub_fault_pc};
            3'd3: info_word = {16'b0, missed_frames};
            3'd4: info_word = {16'b0, refused_midi};
            3'd5: info_word = VERSION;
            3'd6: info_word = {16'b0, late_partials};
            default: info_word = '0;
        endcase
    end
    wire [9:0] status = {sub_fault, cpu_fault, header_bad, refused, !running && (run || !stopped), running, model, run};

    always_ff @(posedge clk) begin
        if (missed_frames != '1 && frame_missed) missed_frames <= missed_frames + 1'b1;
        if (refused_midi != '1 && midi_valid && running && !midi_ready) refused_midi <= refused_midi + 1'b1;
        if (reset) begin
            io_state <= IO_IDLE;
            io_ack <= 1'b0;
            run <= 1'b0;
            core_run <= 1'b0;
            model <= HAS_SC55 ? 3'd0 : 3'd4;
            refused <= 1'b0;
            header_bad <= 1'b0;
            own_stb <= 1'b0;
            buffer_valid <= 1'b0;
            address <= '0;
            info <= 1'b0;
            missed_frames <= '0;
            refused_midi <= '0;
        end else begin
            io_ack <= 1'b0;
            if (own_stb && !ddr_stall) own_stb <= 1'b0;

            // Start and stop. A core that is still stopping delays a restart.
            if (!run) core_run <= 1'b0;
            else if (stopped && io_state == IO_IDLE && !buffer_valid && !own_stb && outstanding == 0) core_run <= 1'b1;
            if (image_bad && core_run) begin
                header_bad <= 1'b1;
                run <= 1'b0;
                core_run <= 1'b0;
            end

            case (io_state)
                IO_IDLE: if (io_access) begin
                    {request_we, request_sel, request_data} <= {io_we, io_sel, io_wdata};
                    case (io_addr)
                        2'd0: begin
                            io_rdata <= ID;
                            io_ack <= 1'b1;
                        end
                        2'd1: begin
                            io_rdata <= {20'b0, !HAS_MT32, !HAS_SC55, status};
                            if (io_we && io_sel[0]) begin
                                run <= io_wdata[0];
                                // Model 3 does not exist and selects the SC-55 ST.
                                if (stopped) model <= io_wdata[3:1] == 3'd3 ? 3'd2 : io_wdata[3:1];
                                if (io_wdata[7]) begin
                                    refused <= 1'b0;
                                    header_bad <= 1'b0;
                                end
                            end
                            io_ack <= 1'b1;
                        end
                        2'd2: begin
                            io_rdata <= {info, 9'b0, address, 2'b0};
                            if (io_we) begin
                                if (io_sel[0]) address[7:2] <= io_wdata[7:2];
                                if (io_sel[1]) address[15:8] <= io_wdata[15:8];
                                if (io_sel[2]) address[21:16] <= io_wdata[21:16];
                                if (io_sel[3]) info <= io_wdata[31];
                            end
                            io_ack <= 1'b1;
                        end
                        default: if (info) begin
                            io_rdata <= info_word;
                            address <= address + 1'b1;
                            io_ack <= 1'b1;
                        end else if (!stopped || run) begin
                            if (io_we) refused <= 1'b1;
                            io_rdata <= '1;
                            address <= address + 1'b1;
                            io_ack <= 1'b1;
                        end else if (io_we) begin
                            io_state <= buffer_valid && buffer_line != address[21:4] ? IO_FLUSH : IO_WRITE;
                        end else begin
                            io_state <= buffer_valid ? IO_FLUSH : IO_READ_WAIT;
                        end
                    endcase
                end
                // Write out the buffered line before the access continues.
                IO_FLUSH: if (!own_stb) begin
                    own_stb <= 1'b1;
                    own_we <= 1'b1;
                    own_line <= buffer_line;
                    buffer_valid <= 1'b0;
                    io_state <= request_we ? IO_WRITE : IO_READ_WAIT;
                end
                IO_WRITE: if (!own_stb) begin
                    buffer_line <= address[21:4];
                    buffer_mask <= (buffer_valid ? buffer_mask : 16'b0) | lane_mask;
                    for (int lane = 0; lane < 16; lane++)
                        if (lane_mask[lane])
                            buffer_data[8 * lane +: 8] <= request_data[8 * (lane % 4) +: 8];
                    buffer_valid <= 1'b1;
                    address <= address + 1'b1;
                    io_ack <= 1'b1;
                    io_state <= IO_IDLE;
                end
                IO_READ_WAIT: if (!own_stb && outstanding == 0) begin
                    own_stb <= 1'b1;
                    own_we <= 1'b0;
                    own_line <= address[21:4];
                    io_state <= IO_READ;
                end
                IO_READ: if (ddr_ack) begin
                    buffer_data <= ddr_rdata;
                    io_state <= IO_READ_DATA;
                end
                default: begin
                    io_rdata <= buffer_data[32 * address[3:2] +: 32];
                    address <= address + 1'b1;
                    io_ack <= 1'b1;
                    io_state <= IO_IDLE;
                end
            endcase
            // A full line goes out as soon as it is complete, any other before a start.
            if (io_state == IO_IDLE && !io_access && buffer_valid && (&buffer_mask || run) && !own_stb && stopped) begin
                own_stb <= 1'b1;
                own_we <= 1'b1;
                own_line <= buffer_line;
                buffer_valid <= 1'b0;
            end
        end
    end
endmodule
