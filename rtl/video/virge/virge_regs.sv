// S3 extended registers, PCI configuration space and the register-only
// MMIO blocks behind the command FIFO.
//
// VGA-style registers arrive one byte at a time on the io_* port, already
// normalised to ports 3B0h-3DFh and in lane order, so a word OUT to 3D4h sets
// the index before the data byte uses it. This module keeps its own copies of
// the sequencer and CRTC indices (8 bits, where the VGA core keeps fewer) and
// of the miscellaneous output register, and answers SR05 and up and CR19 and
// up. Lower indices belong to the VGA core.
//
// Locks follow the databook (17-1, 18-7 to 18-9, 18-26, 18-29):
//   SR09-SR1F    writable when SR08[3:0] = 0110b
//   CR20-CR3F    writable when CR38 = 01xx10xxb (CR36, CR37, CR38, CR39 excepted)
//   CR40-CR9F    writable when CR39 = 101xxxxxb
//   CR36 (7-2), CR37, CR68, CR6F  writable only when CR39 = A5h
// Locks gate writes only. CR2D-CR30 are read-only identification.
//
// SR09 bit 7 (MMIO only, 17-1 and 15.1): while MMIO is enabled, port
// accesses to the extended registers (SR08 and up, CR19 and up) are ignored
// and read as FFh. The standard VGA registers and the index registers stay
// reachable through ports, and everything stays reachable through MMIO.
module virge_regs (
    input  wire clk, reset,
    // MM8504/CR66 engine reset: restores the memory port controller registers.
    input  wire engine_reset,
    // Byte register port, ports 3B0h-3DFh.
    input  wire io_write,
    input  wire io_read,
    input  wire io_pio,                // the access came through a port, not MMIO
    input  wire [9:0] io_port,
    input  wire [7:0] io_wdata,
    output logic io_hit,
    output logic [7:0] io_rdata,
    // Dword MMIO registers: streams 8180h-81FFh, MPC 8200h-82FFh, LPB FF00h-FF5Fh.
    input  wire mmio_write,
    input  wire [15:2] mmio_addr,
    input  wire [3:0] mmio_sel,
    input  wire [31:0] mmio_wdata,
    output logic [31:0] mmio_rdata,
    // PCI configuration space, function 0.
    input  wire cfg_write,
    input  wire [7:2] cfg_addr,
    input  wire [3:0] cfg_sel,
    input  wire [31:0] cfg_wdata,
    output logic [31:0] cfg_rdata,
    output virge_pkg::ext_config_t config_out,
    output logic [31:0] streams [32]
);
    import virge_pkg::*;

    // 86C375 (ViRGE/DX), 4 MiB, PCI. Strap values as on a DX board: PCI bus,
    // 1-cycle EDO, 4 MiB (CR36 = 12h); internal clocks (CR37 = E1h).
    localparam logic [15:0] DEVICE_ID = 16'h8A01;
    localparam logic [7:0] REVISION = 8'h00;
    localparam logic [7:0] CHIP_ID = 8'hE1;

    localparam logic [31:0] MPC_RESET [4] = '{32'h0001_0400, 32'h0000_0000, 32'h0000_0808, 32'h0808_0810};
    localparam logic [31:0] MPC_MASK [10] = '{32'h0001_F7DF, 32'h0000_0787, 32'h0001_FFFF, 32'hFFFF_FFFF,
                                              32'h0, 32'h0, 32'h0, 32'h0, 32'h007F_FFF8, 32'h0FF8_0FFB};

    logic [7:0] misc, sr_index, cr_index, sr08;
    logic [7:0] sr [32];               // SR09-SR1F are stored
    logic [7:0] cr [256];              // CR19-CR9F are stored, see cr_stored

    // Mono emulation (misc bit 0 clear) moves the CRTC from 3Dxh to 3Bxh.
    wire [9:0] port = (io_port[9:4] == 6'h3B || io_port[9:4] == 6'h3D) && !misc[0] ?
                      io_port ^ 10'h060 : io_port;

    function automatic logic cr_stored(input logic [7:0] index);
        return index >= 8'h19 && index <= 8'h9F && !(index >= 8'h2D && index <= 8'h30);
    endfunction

    wire ext_unlocked = (cr[8'h38] & 8'hCC) == 8'h48;
    wire sys_unlocked = (cr[8'h39] & 8'hE0) == 8'hA0;
    wire strap_unlocked = cr[8'h39] == 8'hA5;
    logic cr_writable;
    always_comb begin
        if (cr_index == 8'h38 || cr_index == 8'h39)
            cr_writable = 1'b1;
        else if (cr_index == 8'h36 || cr_index == 8'h37 || cr_index == 8'h68 || cr_index == 8'h6F)
            cr_writable = strap_unlocked;
        else if (cr_index >= 8'h40)
            cr_writable = sys_unlocked;
        else if (cr_index >= 8'h20)
            cr_writable = ext_unlocked;
        else
            cr_writable = 1'b1;
    end
    wire [7:0] cr_value = cr_index == 8'h36 ? {io_wdata[7:2], cr[8'h36][1:0]} : io_wdata;
    wire pio_blocked = io_pio && sr[5'h09][7] && cr[8'h53][4:3] != 2'b00;
    wire sr_extended = sr_index >= 8'h08 && !pio_blocked;
    wire cr_extended = cr_index >= 8'h19 && !pio_blocked;

    // The hardware cursor's position takes effect with the write to CR48
    // (18-14). Its colours are two stacks of three bytes behind CR4A and
    // CR4B, low byte first, with one pointer that every write to either
    // moves on and a read of CR45 resets; a fourth write is lost.
    logic [10:0] hwc_x, hwc_y;
    logic [23:0] hwc_fg, hwc_bg;
    logic [1:0] hwc_ptr;

    // ------------------------------------------------------------ writes
    always_ff @(posedge clk) begin
        if (reset) begin
            misc <= '0;
            sr_index <= '0;
            cr_index <= '0;
            sr08 <= '0;
            for (int i = 0; i < 32; i++) sr[i] <= '0;
            for (int i = 0; i < 256; i++) cr[i] <= '0;
            cr[8'h36] <= 8'h12;
            cr[8'h37] <= 8'hE1;
            cr[8'h53] <= 8'h08;
            cr[8'h59] <= 8'h70;
            cr[8'h6C] <= 8'h01;
            hwc_x <= '0;
            hwc_y <= '0;
            hwc_fg <= '0;
            hwc_bg <= '0;
            hwc_ptr <= '0;
        end else begin
            if (io_write) begin
                case (port)
                    10'h3C2: misc <= io_wdata;
                    10'h3C4: sr_index <= io_wdata;
                    10'h3D4: cr_index <= io_wdata;
                    10'h3C5:
                        if (!sr_extended)
                            ;
                        else if (sr_index == 8'h08)
                            sr08 <= io_wdata;
                        else if (sr_index >= 8'h09 && sr_index <= 8'h1F && sr08[3:0] == 4'b0110)
                            sr[sr_index[4:0]] <= io_wdata;
                    10'h3D5:
                        if (cr_extended && cr_stored(cr_index) && cr_writable) begin
                            cr[cr_index] <= cr_value;
                            case (cr_index)
                                8'h48: begin
                                    hwc_x <= {cr[8'h46][2:0], cr[8'h47]};
                                    hwc_y <= {cr_value[2:0], cr[8'h49]};
                                end
                                8'h4A, 8'h4B: begin
                                    if (hwc_ptr != 2'd3) begin
                                        if (cr_index[0]) hwc_bg[hwc_ptr*8 +: 8] <= cr_value;
                                        else hwc_fg[hwc_ptr*8 +: 8] <= cr_value;
                                    end
                                    hwc_ptr <= hwc_ptr + 2'd1;
                                end
                                default: ;
                            endcase
                        end
                    default: ;
                endcase
            end
            if (io_read && port == 10'h3D5 && cr_extended && cr_index == 8'h45)
                hwc_ptr <= '0;
            // BAR0 bits 31-26 are CR59 bits 7-2.
            if (cfg_write && cfg_addr == 6'h04 && cfg_sel[3])
                cr[8'h59] <= {cfg_wdata[31:26], cr[8'h59][1:0]};
        end
    end

    // ------------------------------------------------------------- reads
    logic [7:0] cr_read;
    always_comb begin
        case (cr_index)
            8'h2D: cr_read = DEVICE_ID[15:8];
            8'h2E: cr_read = DEVICE_ID[7:0];
            8'h2F: cr_read = REVISION;
            8'h30: cr_read = ext_unlocked || sys_unlocked ? CHIP_ID : 8'hFF;
            // CR69 and CR6A keep only their documented bits.
            8'h69: cr_read = {4'h0, cr[8'h69][3:0]};
            8'h6A: cr_read = {2'b00, cr[8'h6A][5:0]};
            default: cr_read = cr_stored(cr_index) ? cr[cr_index] : 8'h00;
        endcase
    end

    always_comb begin
        io_hit = 1'b0;
        io_rdata = 8'hFF;
        case (port)
            10'h3C4: begin io_hit = 1'b1; io_rdata = sr_index; end
            10'h3D4: begin io_hit = 1'b1; io_rdata = cr_index; end
            10'h3C5:
                if (sr_index >= 8'h05 && sr_index <= 8'h07) io_hit = 1'b1;
                else if (sr_extended) begin
                    io_hit = 1'b1;
                    if (sr_index == 8'h08) io_rdata = sr08;
                    else if (sr_index >= 8'h09 && sr_index <= 8'h1F) io_rdata = sr[sr_index[4:0]];
                    else if (sr_index >= 8'h20) io_rdata = 8'h00;
                end
            10'h3D5:
                if (cr_extended) begin
                    io_hit = 1'b1;
                    io_rdata = cr_read;
                end
            default: ;
        endcase
    end

    // ------------------------------------------------- PCI configuration
    logic [5:0] pci_command;   // bits 5, 2, 1, 0 are implemented
    logic [7:0] latency_timer, interrupt_line;
    logic rom_enable;
    logic [15:0] rom_base;
    always_ff @(posedge clk) begin
        if (reset) begin
            pci_command <= '0;
            latency_timer <= '0;
            interrupt_line <= '0;
            rom_enable <= 1'b0;
            rom_base <= 16'h000C;
        end else if (cfg_write) begin
            case (cfg_addr)
                6'h01: if (cfg_sel[0]) pci_command <= cfg_wdata[5:0] & 6'h27;
                6'h03: if (cfg_sel[1]) latency_timer <= cfg_wdata[15:8] & 8'hF8;
                6'h0C: begin
                    if (cfg_sel[0]) rom_enable <= cfg_wdata[0];
                    if (cfg_sel[2]) rom_base[7:0] <= cfg_wdata[23:16];
                    if (cfg_sel[3]) rom_base[15:8] <= cfg_wdata[31:24];
                end
                6'h0F: if (cfg_sel[0]) interrupt_line <= cfg_wdata[7:0];
                default: ;
            endcase
        end
    end

    always_comb begin
        case (cfg_addr)
            6'h00: cfg_rdata = {DEVICE_ID, 16'h5333};
            // Status: medium DEVSEL timing.
            6'h01: cfg_rdata = {16'h0200, 10'h000, pci_command};
            6'h02: cfg_rdata = {24'h030000, REVISION};
            6'h03: cfg_rdata = {16'h0000, latency_timer, 8'h00};
            6'h04: cfg_rdata = {cr[8'h59][7:2], 26'h0};
            6'h0B: cfg_rdata = {cr[8'h84], cr[8'h83], cr[8'h82], cr[8'h81]};
            // A 64 KiB expansion ROM window.
            6'h0C: cfg_rdata = {rom_base, 15'h0, rom_enable};
            6'h0F: cfg_rdata = {8'hFF, 8'h04, 8'h01, interrupt_line};
            default: cfg_rdata = '0;
        endcase
    end

    // ------------------------------------------------- MMIO register blocks
    logic [31:0] mpc [10];
    logic [31:0] lpb [24];
    wire is_streams = mmio_addr[15:7] == 9'h103;
    wire is_mpc = mmio_addr[15:8] == 8'h82 && mmio_addr[7:2] < 6'd10;
    wire is_lpb = mmio_addr[15:8] == 8'hFF && mmio_addr[7:2] < 6'd24;

    // Streams processor registers (databook 20): the documented bits of
    // each; offsets without a register store nothing (mask 0) and read
    // FFFFFFFFh. MM81EC keeps bits 21-18 (20-14), 16-15 (RAS timing, 7-3
    // notes) and 13-12 (set by its 3000h power-on default).
    function automatic logic [31:0] streams_mask(input logic [4:0] index);
        case (index)
            5'h00: return 32'h7700_0000;                        // 8180 primary stream control
            5'h01: return 32'h17FF_FFFF;                        // 8184 colour/chroma key control
            5'h04: return 32'h7700_0FFF;                        // 8190 secondary stream control
            5'h05: return 32'h00FF_FFFF;                        // 8194 chroma key upper bound
            5'h06: return 32'h07FF_07FF;                        // 8198 stretch/filter constants
            5'h08: return 32'h0700_1C1C;                        // 81A0 blend control
            5'h10, 5'h11, 5'h14, 5'h15: return 32'h003F_FFFF;   // 81C0, 81C4, 81D0, 81D4 frame buffer addresses
            5'h12, 5'h16: return 32'h0000_0FFF;                 // 81C8, 81D8 strides
            5'h13: return 32'h0000_0077;                        // 81CC double buffer/LPB support
            5'h17: return 32'hDFF8_1FF8;                        // 81DC opaque overlay control
            5'h18, 5'h19: return 32'h0000_07FF;                 // 81E0, 81E4 vertical scale factors
            5'h1A: return 32'h0000_0FFF;                        // 81E8 DDA vertical accumulator
            5'h1B: return 32'h003D_B000;                        // 81EC streams FIFO control
            5'h1C, 5'h1D, 5'h1E, 5'h1F: return 32'h07FF_07FF;   // 81F0-81FC window start and size
            default: return 32'h0000_0000;
        endcase
    endfunction
    function automatic logic streams_defined(input logic [4:0] index);
        return !(index inside {5'h02, 5'h03, 5'h07, [5'h09:5'h0F]});
    endfunction

    always_ff @(posedge clk) begin
        if (reset) begin
            for (int i = 0; i < 32; i++) streams[i] <= '0;
            streams[5'h1B] <= 32'h0000_3000;
            for (int i = 0; i < 24; i++) lpb[i] <= '0;
        end else if (mmio_write) begin
            if (is_streams)
                streams[mmio_addr[6:2]] <= merge32(streams[mmio_addr[6:2]], mmio_wdata, mmio_sel) &
                                           streams_mask(mmio_addr[6:2]);
            if (is_lpb)
                lpb[mmio_addr[6:2]] <= merge32(lpb[mmio_addr[6:2]], mmio_wdata, mmio_sel);
        end
    end

    always_ff @(posedge clk) begin
        if (reset || engine_reset) begin
            for (int i = 0; i < 10; i++) mpc[i] <= i < 4 ? MPC_RESET[i] : '0;
        end else if (mmio_write && is_mpc)
            mpc[mmio_addr[5:2]] <= merge32(mpc[mmio_addr[5:2]], mmio_wdata, mmio_sel) & MPC_MASK[mmio_addr[5:2]];
    end

    always_comb begin
        if (is_streams) mmio_rdata = streams_defined(mmio_addr[6:2]) ? streams[mmio_addr[6:2]] : 32'hFFFF_FFFF;
        else if (is_mpc) mmio_rdata = mpc[mmio_addr[5:2]];
        else if (is_lpb) mmio_rdata = lpb[mmio_addr[6:2]];
        else mmio_rdata = 32'hFFFF_FFFF;
    end

    // -------------------------------------------------------------- outputs
    always_comb begin
        config_out.pci_io = pci_command[0];
        config_out.pci_mem = pci_command[1];
        config_out.rom_enable = rom_enable;
        config_out.rom_base = rom_base;
        config_out.misc = misc;
        config_out.sr09 = sr[5'h09];
        config_out.sr0d = sr[5'h0D];
        config_out.sr12 = sr[5'h12];
        config_out.sr13 = sr[5'h13];
        config_out.sr15 = sr[5'h15];
        config_out.sr18 = sr[5'h18];
        config_out.cr31 = cr[8'h31];
        config_out.cr32 = cr[8'h32];
        config_out.cr33 = cr[8'h33];
        config_out.cr3a = cr[8'h3A];
        config_out.cr42 = cr[8'h42];
        config_out.cr43 = cr[8'h43];
        config_out.cr51 = cr[8'h51];
        config_out.cr53 = cr[8'h53];
        config_out.cr54 = cr[8'h54];
        config_out.cr58 = cr[8'h58];
        config_out.cr59 = cr[8'h59];
        config_out.cr5a = cr[8'h5A];
        config_out.cr5d = cr[8'h5D];
        config_out.cr5e = cr[8'h5E];
        config_out.cr61 = cr[8'h61];
        config_out.cr66 = cr[8'h66];
        config_out.cr67 = cr[8'h67];
        config_out.cr35 = cr[8'h35];
        config_out.cr3b = cr[8'h3B];
        config_out.cr34 = cr[8'h34];
        // CR6A, when non-zero, replaces CR35 bits 3-0 and CR51 bits 3-2 as
        // the CPU base address; CR31 bit 0 enables it (databook 18-1, 18-6,
        // 18-16, 18-28).
        config_out.cpu_bank = !cr[8'h31][0] ? 6'h00 :
                              cr[8'h6A][5:0] != 6'h00 ? cr[8'h6A][5:0] : {cr[8'h51][3:2], cr[8'h35][3:0]};
        // CR69, when non-zero, replaces CR31 bits 5-4 and CR51 bits 1-0 as
        // display start address bits 19-16 (18-2, 18-16, 18-27).
        config_out.display_start_high = cr[8'h69][3:0] != 4'h0 ? cr[8'h69][3:0] :
                                        {cr[8'h51][1:0], cr[8'h31][5:4]};
        config_out.fifo_control = mpc[0];
        config_out.miu_control = mpc[1];
        config_out.streams_timeout = mpc[2];
        config_out.misc_timeout = mpc[3];
        config_out.hwc = '{enable: cr[8'h45][0], x11: cr[8'h55][4], x: hwc_x, y: hwc_y, xoff: cr[8'h4E][5:0],
                           yoff: cr[8'h4F][5:0], base: {cr[8'h4C][3:0], cr[8'h4D]}, fg: hwc_fg, bg: hwc_bg};
    end
endmodule
