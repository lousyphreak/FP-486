// Shares wb_ram_arbiter's DMA line port between two masters that each hold
// their request until its acknowledge and drop it the clock after: the ISA
// DMA controllers (a) and the IDE bus masters (b), and in turn the primary
// channel's bus master (a) and the CD-ROM drive (b). A master owns the port
// from its request to the acknowledge; with both waiting, the one that did
// not have the last line goes first.
module dma_line_mux (
    input  wire          clk, reset,
    input  wire          a_req, a_we,
    input  wire [31:4]   a_addr,
    input  wire [127:0]  a_wdata,
    input  wire [15:0]   a_sel,
    output wire          a_ack,
    input  wire          b_req, b_we,
    input  wire [31:4]   b_addr,
    input  wire [127:0]  b_wdata,
    input  wire [15:0]   b_sel,
    output wire          b_ack,
    output wire          req, we,
    output wire [31:4]   addr,
    output wire [127:0]  wdata,
    output wire [15:0]   sel,
    input  wire          ack
);
    logic owned = 1'b0, owner_b = 1'b0;
    always_ff @(posedge clk)
        if (reset)
            owned <= 1'b0;
        else if (owned) begin
            if (ack) owned <= 1'b0;
        end else if (a_req || b_req) begin
            owned <= 1'b1;
            owner_b <= b_req && (!a_req || !owner_b);
        end

    assign req = owned && (owner_b ? b_req : a_req);
    assign we = owner_b ? b_we : a_we;
    assign addr = owner_b ? b_addr : a_addr;
    assign wdata = owner_b ? b_wdata : a_wdata;
    assign sel = owner_b ? b_sel : a_sel;
    assign a_ack = owned && !owner_b && ack;
    assign b_ack = owned && owner_b && ack;
endmodule
