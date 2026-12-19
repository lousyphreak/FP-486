// The SD card engine at 500h-51Fh: the card for the BIOS and the board's DOS
// tool, and the image slots the drives read and write through.
//
// Registers (dwords, all accesses 32 bits wide):
//   500h CONTROL  write: a command, [2:0] the command, [4:3] the slot, [5]
//                 read-only (MOUNT_IMAGE); any other bit set refuses it.
//                 read: [0] card ready, [1] busy, [2] read data waiting,
//                 [3] write data expected, [4] the slot of the last command
//                 is mounted, [5] it is read-only, [6] it is locked,
//                 [15:8] the error of the last command (0 = none).
//   504h LBA, 508h COUNT   the command's sector and sector count
//   50Ch DATA     read or write data, 128 words per sector
//   510h LAST_LBA the card's last sector; 514h CLOCK_HZ its clock
//   518h BOOT     a word for the BIOS's next boot: kept across CPU resets,
//                 cleared at power-on only
//
// Commands (CONTROL[2:0]):
//   1 READ_CARD    1-32 sectors of the card from LBA
//   2 READ_IMAGE   1-32 sectors of the slot's image from LBA
//   3 MOUNT_IMAGE  the slot's image: COUNT sectors from card sector LBA, or
//                  none with COUNT 0; read-only with CONTROL[5]
//   4 WRITE_IMAGE  1-32 sectors into the slot's image (slots 0, 1 and 3)
//   5 WRITE_CARD   1-32 sectors of the card from LBA, outside every mounted
//                  image
//   6 QUERY_SLOT   loads LBA and COUNT with the slot's image (COUNT 0: none)
//   7 LOCK_SLOT    refuses further mounts of the slot until the next reset
// Errors: 8 an invalid command or range, 9 a card write that would touch a
// mounted image, 10 a mount of a locked slot, 11 a write to a read-only
// image; 1-7 come from the card.
module sd_disk #(
    parameter int WB_HZ = 100_000_000
) (
    input  wire         clk, reset, cyc, stb, we,
    // power_reset clears BOOT; reset (the CPU's) does not.
    input  wire         power_reset,
    input  wire [4:2]   addr,
    input  wire [3:0]   sel,
    input  wire [31:0]  wdata,
    output logic        ack,
    output logic [31:0] rdata,
    output wire         sd_clk,
    inout  wire         sd_cmd, sd_dat0,
    // IDE master and slave use slots 0 and 3. The drive holds ide_slave
    // with the request, independent of subsequent device selection.
    input  wire         ide_req, ide_write, ide_slave, ide_busy,
    output wire         ide_mount_slave,
    input  wire [31:0]  ide_lba,
    input  wire [5:0]   ide_count,
    output logic        ide_accept, ide_done,
    output logic [7:0]  ide_error,
    output wire [11:0]  ide_buf_addr,
    output wire         ide_buf_we,
    output wire [31:0]  ide_buf_wdata,
    input  wire [31:0]  ide_buf_rdata,
    output logic        ide_mount, ide_invalidate,
    output wire [31:0]  ide_sectors,
    // The floppy controller (fdc) shares the card the same way, one sector
    // at a time in slot 1 (FDD.IMG). Mounting slot 1 pulses fdc_mount with
    // fdc_sectors; it keeps no cache. The drives take turns.
    input  wire         fdc_req, fdc_write,
    input  wire [31:0]  fdc_lba,
    output logic        fdc_accept, fdc_done,
    output logic [7:0]  fdc_error,
    output wire [11:0]  fdc_buf_addr,
    output wire         fdc_buf_we,
    output wire [31:0]  fdc_buf_wdata,
    input  wire [31:0]  fdc_buf_rdata,
    output logic        fdc_mount,
    output wire [31:0]  fdc_sectors,
    output wire         fdc_read_only,
    // The CD-ROM drive reads slot 2, like the IDE drive: relative to the
    // image (which the BIOS mounts as the whole card), up to 32 sectors at a
    // time; it never writes. Mounting slot 2 pulses cd_mount; cd_sectors
    // gives its size. Slot 3 cannot be mounted.
    input  wire         cd_req,
    input  wire [31:0]  cd_lba,
    input  wire [5:0]   cd_count,
    output logic        cd_accept, cd_done,
    output logic [7:0]  cd_error,
    output wire [11:0]  cd_buf_addr,
    output wire         cd_buf_we,
    output wire [31:0]  cd_buf_wdata,
    output logic        cd_mount,
    output wire [31:0]  cd_sectors,
    // The CD-ROM drive's audio output (cd_audio) reads slot 2 the same way,
    // up to 32 sectors at a time. It takes every other turn at most: after
    // an audio read, the drives that are waiting go first.
    input  wire         audio_req,
    input  wire [31:0]  audio_lba,
    input  wire [5:0]   audio_count,
    output logic        audio_accept, audio_done,
    output logic [7:0]  audio_error,
    output wire [11:0]  audio_buf_addr,
    output wire         audio_buf_we,
    output wire [31:0]  audio_buf_wdata,
    // The card is moving data, for whoever asked: the activity light.
    output wire         card_active
);
    localparam logic [2:0] CONTROL = 0, LBA = 1, COUNT = 2, DATA = 3, LAST_LBA = 4, CLOCK_HZ = 5, BOOT = 6;
    localparam logic [2:0] READ_CARD = 1, READ_IMAGE = 2, MOUNT_IMAGE = 3, WRITE_IMAGE = 4, WRITE_CARD = 5,
                           QUERY_SLOT = 6, LOCK_SLOT = 7;
    localparam logic [7:0] E_INVALID = 8, E_PROTECTED = 9, E_LOCKED = 10, E_READ_ONLY = 11;

    typedef enum logic [2:0] {IDLE, DISPATCH, LOOKUP, FETCH, LOAD_WRITE, PROGRAM, MOUNT_IDE} state_t;
    state_t state;
    logic [2:0] command;
    logic [1:0] image_slot;
    logic mount_read_only;
    logic [3:0] read_only, locked;
    logic [31:0] boot_word;
    logic [31:0] lba, count, physical_lba, cache_base;
    logic [31:0] image_base [0:3], image_count [0:3];
    logic [5:0] transfer_count, cache_count;
    logic [7:0] error;
    logic [11:0] cpu_ptr, card_ptr;
    logic [12:0] read_words;
    logic host_start;
    // The card's owner: host_busy from a start until its done, host_ide or
    // host_fdc or host_cd when a drive started it. bios_started marks a FETCH
    // or PROGRAM that has its transfer under way. fdc_turn gives the floppy
    // the next turn when it and the IDE drive both ask; cd_turn gives the
    // CD-ROM drive the next turn after either of them; audio_turn gives the
    // audio output the next turn after any drive.
    logic host_busy, host_ide, host_fdc, host_cd, host_audio, bios_started, ide_reject, fdc_reject, cd_reject;
    logic audio_reject;
    logic ide_write_r, fdc_write_r, fdc_turn, cd_turn, audio_turn;
    logic [31:0] fdc_physical;
    logic [31:0] ide_physical, cd_physical, audio_physical;
    logic [5:0] ide_transfer_count, cd_transfer_count, audio_transfer_count;
    wire card_ready, host_done, card_buffer_we;
    wire [31:0] last_lba, sd_clock_hz, card_buffer_wdata;
    wire [7:0] host_error;
    wire access = cyc && stb && !reset && (&sel);
    wire busy = (!card_ready && host_error == 0) || (state != IDLE && state != LOAD_WRITE);
    wire mounted = image_count[image_slot] != 0;
    wire slot_read_only = read_only[image_slot];
    wire slot_locked = locked[image_slot];

    wire [32:0] request_end = {1'b0, lba} + {1'b0, count};
    wire card_range = request_end <= {1'b0, last_lba} + 33'd1;
    // Whether LBA..LBA+COUNT touches a mounted image, registered: LBA and
    // COUNT are written in earlier bus cycles than the command, and the
    // images change only in DISPATCH.
    logic touches_image;
    wire [3:0] touches_slot;
    for (genvar s = 0; s < 4; s++) begin : guard
        assign touches_slot[s] = image_count[s] != 0 &&
                                 {1'b0, lba} < {1'b0, image_base[s]} + {1'b0, image_count[s]} &&
                                 {1'b0, image_base[s]} < request_end;
    end
    always_ff @(posedge clk)
        touches_image <= |touches_slot;
    wire image_range = request_end <= {1'b0, image_count[image_slot]};
    wire [31:0] cache_offset = physical_lba - cache_base;
    wire [6:0] cache_end = {2'b0, cache_offset[4:0]} + {1'b0, transfer_count};
    wire cache_hit = cache_count != 0 && cache_offset[31:5] == 0 && cache_end <= {1'b0, cache_count};
    wire [1:0] ide_slot = {2{ide_slave}};
    wire [32:0] ide_end = {1'b0, ide_lba} + 33'(ide_count);
    wire ide_valid = ide_count != 0 && ide_count <= 32 &&
                     ide_end <= {1'b0, image_count[ide_slot]} && !(ide_write && read_only[ide_slot]);
    wire fdc_valid = fdc_lba < image_count[1];
    wire [32:0] cd_end = {1'b0, cd_lba} + 33'(cd_count);
    wire cd_valid = cd_count != 0 && cd_count <= 32 && cd_end <= {1'b0, image_count[2]};
    wire [32:0] audio_end = {1'b0, audio_lba} + 33'(audio_count);
    wire audio_valid = audio_count != 0 && audio_count <= 32 && audio_end <= {1'b0, image_count[2]};
    wire bios_want = (state == FETCH || state == PROGRAM) && !bios_started;
    wire host_drive = host_ide || host_fdc || host_cd || host_audio;
    wire drive_req = ide_req || fdc_req || cd_req;
    assign ide_mount_slave = image_slot[0];
    assign ide_sectors = image_count[image_slot];
    assign ide_buf_addr = card_ptr;
    assign ide_buf_we = card_buffer_we && host_ide;
    assign ide_buf_wdata = card_buffer_wdata;
    assign fdc_sectors = image_count[1];
    assign fdc_read_only = read_only[1];
    assign card_active = host_busy;
    assign fdc_buf_addr = card_ptr;
    assign fdc_buf_we = card_buffer_we && host_fdc;
    assign fdc_buf_wdata = card_buffer_wdata;
    assign cd_sectors = image_count[2];
    assign cd_buf_addr = card_ptr;
    assign cd_buf_we = card_buffer_we && host_cd;
    assign cd_buf_wdata = card_buffer_wdata;
    assign audio_buf_addr = card_ptr;
    assign audio_buf_we = card_buffer_we && host_audio;
    assign audio_buf_wdata = card_buffer_wdata;

    (* ram_style = "block" *) logic [31:0] buffer [0:4095];
    logic [31:0] cpu_buffer_rdata, card_buffer_rdata;
    wire cpu_read = access && addr == DATA && !we && read_words != 0;
    wire cpu_write = access && addr == DATA && we && state == LOAD_WRITE;
    // Commands are taken while the engine is idle or still loading write
    // data; a command then drops the write.
    wire accepting = state == IDLE || state == LOAD_WRITE;
    always_ff @(posedge clk) begin
        if (card_buffer_we && !host_drive)
            buffer[card_ptr] <= card_buffer_wdata;
        card_buffer_rdata <= buffer[card_ptr];
    end
    always_ff @(posedge clk) begin
        if (cpu_write)
            buffer[cpu_ptr] <= wdata;
        if (cpu_read)
            cpu_buffer_rdata <= buffer[cpu_ptr];
    end

    sd_host #(.WB_HZ(WB_HZ)) host (
        .clk, .reset, .sd_clk, .sd_cmd, .sd_dat0, .ready(card_ready),
        .last_sector(last_lba), .clock_hz(sd_clock_hz),
        .start(host_start),
        .write(host_ide ? ide_write_r : host_fdc ? fdc_write_r : !host_cd && !host_audio && state == PROGRAM),
        .sector(host_ide ? ide_physical : host_fdc ? fdc_physical : host_cd ? cd_physical :
                host_audio ? audio_physical : physical_lba),
        .count(host_ide ? ide_transfer_count : host_fdc ? 6'd1 : host_cd ? cd_transfer_count :
               host_audio ? audio_transfer_count : transfer_count),
        .done(host_done), .error(host_error), .buffer_addr(card_ptr), .buffer_we(card_buffer_we),
        .buffer_wdata(card_buffer_wdata),
        .buffer_rdata(host_ide ? ide_buf_rdata : host_fdc ? fdc_buf_rdata : card_buffer_rdata)
    );

    always_comb begin
        case (addr)
            CONTROL: rdata = {16'b0, card_ready ? error : host_error,
                              1'b0, slot_locked, slot_read_only, mounted, state == LOAD_WRITE, read_words != 0,
                              busy, card_ready};
            LBA: rdata = lba;
            COUNT: rdata = count;
            DATA: rdata = cpu_buffer_rdata;
            LAST_LBA: rdata = last_lba;
            CLOCK_HZ: rdata = sd_clock_hz;
            BOOT: rdata = boot_word;
            default: rdata = 32'hffff_ffff;
        endcase
    end

    always_ff @(posedge clk) begin
        ack <= cyc && stb && !reset;
        host_start <= 0;
        ide_accept <= 0;
        ide_done <= 0;
        ide_mount <= 0;
        ide_invalidate <= 0;
        fdc_accept <= 0;
        fdc_done <= 0;
        fdc_mount <= 0;
        cd_accept <= 0;
        cd_done <= 0;
        cd_mount <= 0;
        audio_accept <= 0;
        audio_done <= 0;
        if (power_reset)
            boot_word <= 0;
        else if (access && we && addr == BOOT)
            boot_word <= wdata;
        if (reset) begin
            host_busy <= 0;
            host_ide <= 0;
            host_fdc <= 0;
            bios_started <= 0;
            ide_reject <= 0;
            fdc_reject <= 0;
            fdc_turn <= 0;
            host_cd <= 0;
            cd_reject <= 0;
            cd_turn <= 0;
            host_audio <= 0;
            audio_reject <= 0;
            audio_turn <= 0;
            state <= IDLE;
            lba <= 0;
            count <= 0;
            image_slot <= 0;
            image_count[0] <= 0;
            image_count[1] <= 0;
            image_count[2] <= 0;
            image_count[3] <= 0;
            read_only <= 0;
            locked <= 0;
            cache_count <= 0;
            read_words <= 0;
            error <= 0;
        end else begin
            if (cpu_read) begin
                cpu_ptr <= cpu_ptr + 1'b1;
                read_words <= read_words - 1'b1;
            end
            if (cpu_write) begin
                cpu_ptr <= cpu_ptr + 1'b1;
                if (cpu_ptr == {transfer_count[4:0] - 5'd1, 7'h7f})
                    state <= PROGRAM;
            end

            // ---- Card arbitration: the BIOS engine first, then the drives ----
            if (ide_reject) begin
                ide_reject <= 0;
                host_busy <= 0;
                host_ide <= 0;
                ide_done <= 1;
                ide_error <= 8;
            end else if (fdc_reject) begin
                fdc_reject <= 0;
                host_busy <= 0;
                host_fdc <= 0;
                fdc_done <= 1;
                fdc_error <= 8;
            end else if (cd_reject) begin
                cd_reject <= 0;
                host_busy <= 0;
                host_cd <= 0;
                cd_done <= 1;
                cd_error <= 8;
            end else if (audio_reject) begin
                audio_reject <= 0;
                host_busy <= 0;
                host_audio <= 0;
                audio_done <= 1;
                audio_error <= 8;
            end else if (!host_busy && card_ready && bios_want) begin
                host_busy <= 1;
                host_ide <= 0;
                host_fdc <= 0;
                host_cd <= 0;
                host_audio <= 0;
                bios_started <= 1;
                host_start <= 1;
            end else if (!host_busy && audio_req && (audio_turn || !drive_req)) begin
                host_busy <= 1;
                host_audio <= 1;
                audio_accept <= 1;
                audio_turn <= 0;
                if (!card_ready || !audio_valid)
                    audio_reject <= 1;
                else begin
                    audio_physical <= image_base[2] + audio_lba;
                    audio_transfer_count <= audio_count;
                    host_start <= 1;
                end
            end else if (!host_busy && cd_req && (cd_turn || (!fdc_req && !ide_req))) begin
                host_busy <= 1;
                host_cd <= 1;
                cd_accept <= 1;
                cd_turn <= 0;
                audio_turn <= 1;
                if (!card_ready || !cd_valid)
                    cd_reject <= 1;
                else begin
                    cd_physical <= image_base[2] + cd_lba;
                    cd_transfer_count <= cd_count;
                    host_start <= 1;
                end
            end else if (!host_busy && fdc_req && (fdc_turn || !ide_req)) begin
                host_busy <= 1;
                host_fdc <= 1;
                fdc_accept <= 1;
                fdc_turn <= 0;
                cd_turn <= 1;
                audio_turn <= 1;
                if (!card_ready || !fdc_valid)
                    fdc_reject <= 1;
                else begin
                    fdc_physical <= image_base[1] + fdc_lba;
                    fdc_write_r <= fdc_write;
                    host_start <= 1;
                    if (fdc_write)
                        cache_count <= 0;
                end
            end else if (!host_busy && ide_req) begin
                host_busy <= 1;
                host_ide <= 1;
                ide_accept <= 1;
                fdc_turn <= 1;
                cd_turn <= 1;
                audio_turn <= 1;
                if (!card_ready || !ide_valid)
                    ide_reject <= 1;
                else begin
                    ide_physical <= image_base[ide_slot] + ide_lba;
                    ide_transfer_count <= ide_count;
                    ide_write_r <= ide_write;
                    host_start <= 1;
                    if (ide_write)
                        cache_count <= 0;
                end
            end
            if (host_done && host_ide) begin
                host_busy <= 0;
                host_ide <= 0;
                ide_done <= 1;
                ide_error <= host_error;
            end
            if (host_done && host_fdc) begin
                host_busy <= 0;
                host_fdc <= 0;
                fdc_done <= 1;
                fdc_error <= host_error;
            end
            if (host_done && host_cd) begin
                host_busy <= 0;
                host_cd <= 0;
                cd_done <= 1;
                cd_error <= host_error;
            end
            if (host_done && host_audio) begin
                host_busy <= 0;
                host_audio <= 0;
                audio_done <= 1;
                audio_error <= host_error;
            end
            if (host_done && !host_drive) begin
                host_busy <= 0;
                bios_started <= 0;
                state <= IDLE;
                error <= host_error;
                if (state == PROGRAM && command == WRITE_IMAGE && image_slot == ide_slot)
                    ide_invalidate <= 1;
                if (state == FETCH && host_error == 0) begin
                    cache_base <= physical_lba;
                    cache_count <= transfer_count;
                    cpu_ptr <= 0;
                    read_words <= {transfer_count, 7'b0};
                end
            end
            // The one divider must finish sizing this disk before another mount.
            if (state == MOUNT_IDE && !ide_mount && !ide_busy)
                state <= IDLE;
            if (state == DISPATCH) begin
                state <= IDLE;
                case (command)
                    MOUNT_IMAGE: begin
                        if (locked[image_slot])
                            error <= E_LOCKED;
                        else begin
                            // COUNT 0 ejects; a range past the card's end
                            // ejects too, and fails.
                            if (count != 0 && card_range) begin
                                image_base[image_slot] <= lba;
                                image_count[image_slot] <= count;
                                read_only[image_slot] <= mount_read_only;
                            end else begin
                                image_count[image_slot] <= 0;
                                read_only[image_slot] <= 0;
                                if (count != 0)
                                    error <= E_INVALID;
                            end
                            case (image_slot)
                                0, 3: begin
                                    ide_mount <= 1;
                                    state <= MOUNT_IDE;
                                end
                                1: fdc_mount <= 1;
                                default: cd_mount <= 1;
                            endcase
                        end
                    end
                    READ_CARD, READ_IMAGE: begin
                        if (count == 0 || count > 32 || !(command == READ_CARD ? card_range : image_range))
                            error <= E_INVALID;
                        else begin
                            physical_lba <= command == READ_CARD ? lba : image_base[image_slot] + lba;
                            transfer_count <= count[5:0];
                            state <= LOOKUP;
                        end
                    end
                    WRITE_IMAGE, WRITE_CARD: begin
                        if (count == 0 || count > 32 ||
                            (command == WRITE_CARD ? !card_range : !image_range || image_slot == 2))
                            error <= E_INVALID;
                        else if (command == WRITE_CARD && touches_image)
                            error <= E_PROTECTED;
                        else if (command == WRITE_IMAGE && read_only[image_slot])
                            error <= E_READ_ONLY;
                        else begin
                            cache_count <= 0;
                            physical_lba <= command == WRITE_CARD ? lba : image_base[image_slot] + lba;
                            transfer_count <= count[5:0];
                            cpu_ptr <= 0;
                            state <= LOAD_WRITE;
                        end
                    end
                    QUERY_SLOT: begin
                        lba <= image_base[image_slot];
                        count <= image_count[image_slot];
                    end
                    LOCK_SLOT: locked[image_slot] <= 1;
                    default: error <= E_INVALID;
                endcase
            end

            if (state == LOOKUP) begin
                if (cache_hit) begin
                    cpu_ptr <= {cache_offset[4:0], 7'b0};
                    read_words <= {transfer_count, 7'b0};
                    state <= IDLE;
                end else begin
                    cache_count <= 0;
                    state <= FETCH;
                end
            end

            if (access && we && accepting) begin
                case (addr)
                    LBA: lba <= wdata;
                    COUNT: count <= wdata;
                    CONTROL: if (card_ready) begin
                        command <= wdata[31:6] == 0 ? wdata[2:0] : 3'd0;
                        image_slot <= wdata[4:3];
                        mount_read_only <= wdata[5];
                        state <= DISPATCH;
                        read_words <= 0;
                        error <= 0;
                    end
                    default: ;
                endcase
            end
        end
    end
endmodule
