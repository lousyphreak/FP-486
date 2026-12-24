// BIU status registers (databook 22, 23): Subsystem Status/Control (MM8504),
// Advanced Function Control (MM850C) and the video DMA registers (MM8580-
// MM8588). The command DMA has its own (virge_cmd_dma.sv).
// They sit in the BIU, so host reads and writes reach them at once, without
// waiting for either FIFO.
//
// Interrupt status bits set on events and are cleared by writing 1 to them.
// Each bit has its own enable, at the positions the databook gives (the HD
// enable is bit 7, the CD and 3DF enables bits 12 and 13). All enabled
// sources and the VGA vertical interrupt are combined onto INTA#, gated by
// CR32 bit 4.
//
// Not built (documented): command FIFO overflow never happens because a full
// FIFO stalls the host; the host (video) DMA is register-only, so its done
// bit never sets; the LPB interrupt (bit 7) is always 0.
module virge_status (
    input  wire clk, reset,
    input  wire write,
    input  wire [7:2] addr,            // offset bits 7-2 within 8500h-85FFh
    input  wire [3:0] sel,
    input  wire [31:0] wdata,
    output logic [31:0] rdata,
    // Events, one clock each.
    input  wire vsync_event,
    input  wire s3d_done_event,
    input  wire command_empty_event,
    input  wire s3d_empty_event,
    input  wire command_dma_event,
    // FIFO levels for the status fields.
    input  wire [4:0] s3d_free,        // 0-16, 16 when empty
    input  wire [3:0] command_free,    // 0-8
    input  wire s3d_idle,
    input  wire int_enable,            // CR32 bit 4
    input  wire vga_irq,
    output logic irq,
    output logic engine_hold,          // MM8504 bits 15-14 = 10b until 01b
    output logic enhanced,             // MM850C bit 0
    output logic linear_enable         // MM850C bit 4
);
    logic [6:0] status;
    logic [6:0] enable;
    logic [4:0] advanced;              // bits 4 and 1-0 kept at their positions
    logic [31:0] dma [4];

    wire status_write = write && addr == 6'h01;
    wire [6:0] clear = status_write && sel[0] ? wdata[6:0] : '0;
    wire [6:0] events = {s3d_empty_event, command_dma_event, 1'b0, command_empty_event, 1'b0, s3d_done_event, vsync_event};

    always_ff @(posedge clk) begin
        if (reset) begin
            status <= '0;
            enable <= '0;
            engine_hold <= 1'b0;
            advanced <= '0;
            for (int i = 0; i < 4; i++) dma[i] <= '0;
        end else begin
            status <= (status & ~clear) | events;
            if (status_write) begin
                if (sel[0]) enable[4] <= wdata[7];
                if (sel[1]) begin
                    {enable[3], enable[2], enable[1], enable[0]} <= wdata[11:8];
                    {enable[6], enable[5]} <= wdata[13:12];
                    if (wdata[15:14] == 2'b10) engine_hold <= 1'b1;
                    else if (wdata[15:14] == 2'b01) engine_hold <= 1'b0;
                end
            end
            if (write && addr == 6'h03 && sel[0])
                advanced <= {wdata[4], 2'b00, wdata[1:0]};
            if (write && addr[7:4] == 4'h8)
                dma[addr[3:2]] <= virge_pkg::merge32(dma[addr[3:2]], wdata, sel);
        end
    end

    always_comb begin
        case (addr)
            6'h01: rdata = {18'h0, s3d_idle, s3d_free, 1'b0, status};
            6'h03: rdata = {22'h0, command_free, 1'b0, advanced};
            default: rdata = addr[7:4] == 4'h8 ? dma[addr[3:2]] : 32'hFFFF_FFFF;
        endcase
    end

    always_ff @(posedge clk)
        irq <= !reset && int_enable && (|(status & enable) || vga_irq);

    assign enhanced = advanced[0];
    assign linear_enable = advanced[4];
endmodule
