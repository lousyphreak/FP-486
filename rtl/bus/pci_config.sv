// PCI configuration mechanism #1 for the board's chipset as software sees
// it: an i440FX host bridge (00:00.0) and a PIIX3 (00:01.0 ISA bridge,
// 00:01.1 IDE), the pair BIOSes and operating systems know from QEMU and
// 86Box, and a Realtek RTL8029AS (00:03.0, rtl8029). The chipset functions
// only describe the devices the board already has: 00:01.1 places and
// enables the IDE bus master (ide_busmaster). 00:03.0 places the NIC.
//
// Ports (cyc, addr = 0 for CF8h, 1 for CFCh):
//   CF8h  configuration address, dword accesses only (the I/O decode routes
//         nothing else here): bit 31 enable, bus 23:16, device 15:11,
//         function 10:8, register 7:2.
//   CFCh-CFFh  the addressed register's bytes. With bit 31 clear, on a bus
//         other than 0 or for a missing function, reads return FFh and
//         writes are dropped.
//
// Each function has its read-only header (IDs, class, header type) and 64
// bytes of plain read/write registers at 40h-7Fh with the chips' reset
// values, so software that saves and restores chipset settings sees its
// own values. They control nothing, except that 00:01.1's IDE timing
// registers hold whatever is written while the legacy ports stay decoded.
// 00:01.1 also has:
//   04h  command: bit 0 enables the bus master's I/O block, bit 2 lets it
//        reach memory. Status reads 0280h (medium DEVSEL, fast back-to-back).
//   20h  BAR4, BMIBA: a 16-byte I/O block, bits 15:4 writable.
// 00:03.0, the RTL8029AS (IDs 10EC:8029, class 020000), has:
//   04h  command: bits 0-1 hold, bit 0 enables the I/O block. Status 0200h.
//   10h  BAR0: a 32-byte I/O block, bits 15:5 writable.
//   2Ch  subsystem 10EC:8029.
//   3Ch  interrupt line (read/write), pin INTA.
// INTA reaches the PIC through PIIX3 PIRQC (60h-63h of 00:01.0, as the
// i440FX boards route slot 3): nic_irq_route is that register.
//
// With VIDEO, 00:02.0 is the S3 ViRGE/DX (video_virge), whose configuration
// space lives in the chip: accesses to it are forwarded on the video_cfg
// port, held until video_cfg_ack, and the reply waits for it. Its INTA
// reaches the PIC through PIRQB (61h), as on the i440FX boards' slot 2:
// video_irq_route.
//
// With G3D, 00:04.0 is the G3D core (g3d_device), a display controller of
// class 038000 without I/O or an interrupt: command bit 1 enables its memory,
// BAR0 is 64 KiB, BAR1 32 MiB.
//
// With VOODOO, 00:05.0 is a 3dfx Voodoo Graphics (IDs 121A:0001, revision 2,
// class 040000) without an interrupt: command bit 1 enables its memory, BAR0
// is 16 MiB, and 40h is initEnable, whose bits 15-12 read as 0. Everything
// else reads 0, as in 86Box; bus snooping and cfgStatus are not there.
module pci_config #(
    parameter bit VIDEO = 1'b0,
    parameter bit G3D = 1'b0,
    parameter bit VOODOO = 1'b0
) (
    input  wire         clk, reset,
    input  wire         cyc, stb, we,
    input  wire         addr,
    input  wire [3:0]   sel,
    input  wire [31:0]  wdata,
    output logic        ack = 1'b0,
    output logic [31:0] rdata,
    output wire [15:4]  bmiba,
    output wire         bm_io_enable, bm_master_enable,
    output wire [15:5]  nic_base,
    output wire         nic_io_enable,
    output wire [7:0]   nic_irq_route,
    output logic        video_cfg_req = 1'b0,
    output wire         video_cfg_we,
    output wire [7:2]   video_cfg_reg,
    output wire [3:0]   video_cfg_sel,
    output wire [31:0]  video_cfg_wdata,
    input  wire         video_cfg_ack,
    input  wire [31:0]  video_cfg_rdata,
    output wire [7:0]   video_irq_route,
    output wire         g3d_enable,
    output wire [31:16] g3d_bar0,
    output wire [31:25] g3d_bar1,
    output wire         voodoo_enable,
    output wire [31:24] voodoo_bar,
    output wire [31:0]  voodoo_init
);
    localparam logic [2:0] HOST = 0, ISA = 1, IDE = 2, NIC = 3, NONE = 4, VGA = 5, ACCEL = 6, GLIDE = 7;

    logic config_enable = 1'b0;
    logic [23:2] config_addr = '0;
    logic [7:0] ide_command = '0;
    logic [15:4] bar4 = '0;
    logic [1:0] nic_command = '0;
    logic [15:5] bar0 = '0;
    logic [7:0] nic_line = '0;
    logic [1:0] g3d_command = '0;
    logic [31:16] g3d_base0 = '0;
    logic [31:25] g3d_base1 = '0;
    logic [7:0] g3d_line = '0;
    logic voodoo_command = 1'b0;
    logic [31:24] voodoo_base = '0;
    logic [31:0] init_enable = '0;
    // 40h-7Fh of the four functions in distributed RAM, which has no reset:
    // a dword not written since reset reads its reset value, and its first
    // write fills the lanes it leaves with that value.
    logic [31:0] scratch [64];
    logic [63:0] written = '0;
    logic [7:0] pirqc = 8'h80, pirqb = 8'h80;

    assign bmiba = bar4;
    assign bm_io_enable = ide_command[0];
    assign bm_master_enable = ide_command[2];
    assign nic_base = bar0;
    assign nic_io_enable = nic_command[0];
    assign nic_irq_route = pirqc;
    assign video_irq_route = pirqb;
    assign g3d_enable = G3D && g3d_command[1];
    assign g3d_bar0 = g3d_base0;
    assign g3d_bar1 = g3d_base1;
    assign voodoo_enable = VOODOO && voodoo_command;
    assign voodoo_bar = voodoo_base;
    assign voodoo_init = init_enable;

    // Reset values of 40h-7Fh, per function and dword.
    function automatic logic [31:0] scratch_default(input logic [2:0] f, input logic [3:0] r);
        case (f)
            // 82441FX: PMCCFG 50h, DRAMC 57h = 01h, DRB 60h-67h = 02h.
            HOST: case (r)
                4'h4: return 32'h0000_0000;
                4'h5: return 32'h0100_0000;
                4'h8, 4'h9: return 32'h0202_0202;
                default: return '0;
            endcase
            // 82371SB function 0: IORT 4Ch = 4Dh, XBCS 4Eh = 0003h, PIRQRC
            // 60h-63h = 80h, TOM 69h = 02h, MSTAT 6Ah, MBIRQ 70h-71h = 80h,
            // MBDMA 76h-77h = 0Ch.
            ISA: case (r)
                4'h3: return 32'h0003_004d;
                4'h8: return 32'h8080_8080;
                4'ha: return 32'h0000_0200;
                4'hc: return 32'h0000_8080;
                4'hd: return 32'h0c0c_0000;
                default: return '0;
            endcase
            default: return '0;
        endcase
    endfunction

    wire [7:0] bus = config_addr[23:16];
    wire [4:0] device = config_addr[15:11];
    wire [2:0] func = config_addr[10:8];
    wire [5:0] register = config_addr[7:2];
    wire [2:0] target = !config_enable || bus != 0 ? NONE :
                        device == 0 && func == 0 ? HOST :
                        device == 1 && func == 0 ? ISA :
                        device == 1 && func == 1 ? IDE :
                        device == 3 && func == 0 ? NIC :
                        VIDEO && device == 2 && func == 0 ? VGA :
                        G3D && device == 4 && func == 0 ? ACCEL :
                        VOODOO && device == 5 && func == 0 ? GLIDE : NONE;

    function automatic logic [31:0] header(input logic [2:0] t, input logic [5:0] r);
        case (t)
            HOST: case (r)
                6'h00: return 32'h1237_8086;
                6'h01: return 32'h0280_0006;
                6'h02: return 32'h0600_0002;
                default: return '0;
            endcase
            ISA: case (r)
                6'h00: return 32'h7000_8086;
                6'h01: return 32'h0280_0007;
                6'h02: return 32'h0601_0000;
                6'h03: return 32'h0080_0000;
                default: return '0;
            endcase
            IDE: case (r)
                6'h00: return 32'h7010_8086;
                6'h01: return {16'h0280, 8'h00, ide_command};
                6'h02: return 32'h0101_8000;
                6'h08: return {16'h0, bar4, 4'h1};
                default: return '0;
            endcase
            NIC: case (r)
                6'h00, 6'h0b: return 32'h8029_10ec;
                6'h01: return {16'h0200, 14'h0, nic_command};
                6'h02: return 32'h0200_0000;
                6'h04: return {16'h0, bar0, 5'h01};
                6'h0f: return {16'h0000, 8'h01, nic_line};
                default: return '0;
            endcase
            ACCEL: case (r)
                6'h00, 6'h0b: return 32'h4733_10ee;
                6'h01: return {16'h0280, 14'h0, g3d_command};
                6'h02: return 32'h0380_0001;
                6'h04: return {g3d_base0, 16'h0};
                6'h05: return {g3d_base1, 25'h0};
                6'h0f: return {24'h0, g3d_line};
                default: return '0;
            endcase
            GLIDE: case (r)
                6'h00: return 32'h0001_121a;
                6'h01: return {30'h0, voodoo_command, 1'b0};
                6'h02: return 32'h0400_0002;
                6'h04: return {voodoo_base, 24'h0};
                6'h10: return init_enable;
                default: return '0;
            endcase
            default: return '1;
        endcase
    endfunction

    wire in_scratch = register[5:4] == 2'b01 && target < NONE;
    wire [5:0] scratch_index = {target[1:0], register[3:0]};
    wire [31:0] scratch_reset = scratch_default(target, register[3:0]);
    wire [31:0] scratch_word = written[scratch_index] ? scratch[scratch_index] : scratch_reset;
    wire [31:0] current = target == NONE ? '1 : in_scratch ? scratch_word : header(target, register);
    wire scratch_write = cyc && stb && !ack && !reset && addr && we && target != NONE && in_scratch;

    // The forwarded access: the CPU's write data and lanes hold until the
    // I/O cycle ends, after the reply.
    wire forward = cyc && stb && !ack && addr && target == VGA;
    assign video_cfg_we = we;
    assign video_cfg_reg = register;
    assign video_cfg_sel = sel;
    assign video_cfg_wdata = wdata;

    always_ff @(posedge clk)
        for (int lane = 0; lane < 4; lane++)
            if (scratch_write && (sel[lane] || !written[scratch_index]))
                scratch[scratch_index][8*lane +: 8] <= sel[lane] ? wdata[8*lane +: 8] : scratch_reset[8*lane +: 8];

    always_ff @(posedge clk) begin
        ack <= 1'b0;
        if (reset) begin
            config_enable <= 1'b0;
            config_addr <= '0;
            ide_command <= '0;
            bar4 <= '0;
            nic_command <= '0;
            bar0 <= '0;
            nic_line <= '0;
            {g3d_command, g3d_base0, g3d_base1, g3d_line} <= '0;
            {voodoo_command, voodoo_base, init_enable} <= '0;
            written <= '0;
            pirqc <= 8'h80;
            pirqb <= 8'h80;
            video_cfg_req <= 1'b0;
        end else if (video_cfg_req) begin
            if (video_cfg_ack) begin
                video_cfg_req <= 1'b0;
                ack <= 1'b1;
                rdata <= video_cfg_rdata;
            end
        end else if (forward) begin
            video_cfg_req <= 1'b1;
        end else if (cyc && stb && !ack) begin
            ack <= 1'b1;
            if (!addr) begin
                rdata <= {config_enable, 7'b0, config_addr, 2'b00};
                if (we)
                    {config_enable, config_addr} <= {wdata[31], wdata[23:2]};
            end else begin
                rdata <= current;
                if (we && target != NONE) begin
                    if (in_scratch) begin
                        written[scratch_index] <= 1'b1;
                        if (target == ISA && register[3:0] == 4'h8 && sel[2])
                            pirqc <= wdata[23:16];
                        if (target == ISA && register[3:0] == 4'h8 && sel[1])
                            pirqb <= wdata[15:8];
                    end else if (target == IDE) begin
                        if (register == 6'h01 && sel[0])
                            ide_command <= {5'b0, wdata[2], 1'b0, wdata[0]};
                        if (register == 6'h08) begin
                            if (sel[0]) bar4[7:4] <= wdata[7:4];
                            if (sel[1]) bar4[15:8] <= wdata[15:8];
                        end
                    end else if (target == NIC) begin
                        if (register == 6'h01 && sel[0])
                            nic_command <= wdata[1:0];
                        if (register == 6'h04) begin
                            if (sel[0]) bar0[7:5] <= wdata[7:5];
                            if (sel[1]) bar0[15:8] <= wdata[15:8];
                        end
                        if (register == 6'h0f && sel[0])
                            nic_line <= wdata[7:0];
                    end else if (target == ACCEL) begin
                        if (register == 6'h01 && sel[0]) g3d_command <= wdata[1:0];
                        if (register == 6'h04) begin
                            if (sel[2]) g3d_base0[23:16] <= wdata[23:16];
                            if (sel[3]) g3d_base0[31:24] <= wdata[31:24];
                        end
                        if (register == 6'h05 && sel[3]) g3d_base1 <= wdata[31:25];
                        if (register == 6'h0f && sel[0]) g3d_line <= wdata[7:0];
                    end else if (VOODOO && target == GLIDE) begin
                        if (register == 6'h01 && sel[0]) voodoo_command <= wdata[1];
                        if (register == 6'h04 && sel[3]) voodoo_base <= wdata[31:24];
                        if (register == 6'h10) begin
                            if (sel[0]) init_enable[7:0] <= wdata[7:0];
                            if (sel[1]) init_enable[11:8] <= wdata[11:8];
                            if (sel[2]) init_enable[23:16] <= wdata[23:16];
                            if (sel[3]) init_enable[31:24] <= wdata[31:24];
                        end
                    end
                end
            end
        end
    end
endmodule
