// PCI configuration mechanism #1 for the board's chipset as software sees
// it: an i440FX host bridge (00:00.0) and a PIIX3 (00:01.0 ISA bridge,
// 00:01.1 IDE), the pair BIOSes and operating systems know from QEMU and
// 86Box. Nothing sits behind them but the devices the board already has:
// the PCI functions only describe them, and 00:01.1 places and enables the
// IDE bus master (ide_busmaster).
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
module pci_config (
    input  wire         clk, reset,
    input  wire         cyc, stb, we,
    input  wire         addr,
    input  wire [3:0]   sel,
    input  wire [31:0]  wdata,
    output logic        ack = 1'b0,
    output logic [31:0] rdata,
    output wire [15:4]  bmiba,
    output wire         bm_io_enable, bm_master_enable
);
    localparam logic [1:0] HOST = 0, ISA = 1, IDE = 2, NONE = 3;

    logic config_enable = 1'b0;
    logic [23:2] config_addr = '0;
    logic [7:0] ide_command = '0;
    logic [15:4] bar4 = '0;
    logic [31:0] scratch [3][16];

    assign bmiba = bar4;
    assign bm_io_enable = ide_command[0];
    assign bm_master_enable = ide_command[2];

    // Reset values of 40h-7Fh, per function and dword.
    function automatic logic [31:0] scratch_default(input logic [1:0] f, input logic [3:0] r);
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
    wire [1:0] target = !config_enable || bus != 0 ? 2'(NONE) :
                        device == 0 && func == 0 ? 2'(HOST) :
                        device == 1 && func == 0 ? 2'(ISA) :
                        device == 1 && func == 1 ? 2'(IDE) : 2'(NONE);

    function automatic logic [31:0] header(input logic [1:0] t, input logic [5:0] r, input logic [7:0] command,
                                           input logic [15:4] bar);
        case (t)
            2'(HOST): case (r)
                6'h00: return 32'h1237_8086;
                6'h01: return 32'h0280_0006;
                6'h02: return 32'h0600_0002;
                default: return '0;
            endcase
            2'(ISA): case (r)
                6'h00: return 32'h7000_8086;
                6'h01: return 32'h0280_0007;
                6'h02: return 32'h0601_0000;
                6'h03: return 32'h0080_0000;
                default: return '0;
            endcase
            2'(IDE): case (r)
                6'h00: return 32'h7010_8086;
                6'h01: return {16'h0280, 8'h00, command};
                6'h02: return 32'h0101_8000;
                6'h08: return {16'h0, bar, 4'h1};
                default: return '0;
            endcase
            default: return '1;
        endcase
    endfunction

    wire in_scratch = register[5:4] == 2'b01;
    wire [31:0] current = target == NONE ? '1 :
                          in_scratch ? scratch[target][register[3:0]] : header(target, register, ide_command, bar4);

    always_ff @(posedge clk) begin
        ack <= 1'b0;
        if (reset) begin
            config_enable <= 1'b0;
            config_addr <= '0;
            ide_command <= '0;
            bar4 <= '0;
            for (int f = 0; f < 3; f++)
                for (int r = 0; r < 16; r++)
                    scratch[f][r] <= scratch_default(2'(f), 4'(r));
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
                        for (int lane = 0; lane < 4; lane++)
                            if (sel[lane])
                                scratch[target][register[3:0]][8*lane +: 8] <= wdata[8*lane +: 8];
                    end else if (target == IDE) begin
                        if (register == 6'h01 && sel[0])
                            ide_command <= {5'b0, wdata[2], 1'b0, wdata[0]};
                        if (register == 6'h08) begin
                            if (sel[0]) bar4[7:4] <= wdata[7:4];
                            if (sel[1]) bar4[15:8] <= wdata[15:8];
                        end
                    end
                end
            end
        end
    end
endmodule
