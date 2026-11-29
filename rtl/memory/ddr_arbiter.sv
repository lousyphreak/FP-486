// Shares the DDR3 controller's Wishbone port between the RAM cache, video
// memory and the SC-55 ROM port. The RAM cache owns the port by default, so
// a CPU miss reaches the controller without arbitration delay. When another
// master waits, the port passes in the order RAM, SC-55, video and back to
// RAM. A turn ends when its owner has no request or after 16 accepted
// requests while another master waits. The port switches only between
// accepted requests. AUX routes each reply to its master, so replies may
// arrive after the port has moved on. A locked RAM sequence takes the port
// back after the current owner's next accepted request and keeps it.
module ddr_arbiter (
    input  wire         clk, reset,
    // The RAM cache offers background work before asserting STB.
    input  wire         ram_cyc, ram_stb, ram_offer, ram_lock, ram_we,
    input  wire [1:0]   ram_id,
    input  wire [27:4]  ram_addr,
    input  wire [15:0]  ram_sel,
    input  wire [127:0] ram_wdata,
    output wire         ram_stall, ram_ack,
    output wire [1:0]   ram_ack_id,
    input  wire         video_cyc, video_stb, video_we,
    input  wire [27:4]  video_addr,
    input  wire [15:0]  video_sel,
    input  wire [127:0] video_wdata,
    output wire         video_stall, video_ack,
    input  wire         sc55_cyc, sc55_stb, sc55_we,
    input  wire [27:4]  sc55_addr,
    input  wire [15:0]  sc55_sel,
    input  wire [127:0] sc55_wdata,
    output wire         sc55_stall, sc55_ack,
    output wire         ctl_cyc, ctl_stb, ctl_we,
    output wire [27:4]  ctl_addr,
    output wire [15:0]  ctl_sel,
    output wire [127:0] ctl_wdata,
    output wire [3:0]   ctl_aux,
    input  wire         ctl_stall, ctl_ack,
    input  wire [3:0]   ctl_ack_aux
);
    typedef enum logic [1:0] {RAM, VIDEO, SC55} owner_t;
    owner_t owner = RAM;
    logic [3:0] turn_beats = '0;
    wire ram_locked = ram_cyc && ram_lock;
    wire video_owner = owner == VIDEO;
    wire sc55_owner = owner == SC55;
    // After video, the RAM cache goes first unless only the SC-55 waits.
    wire owner_t after_video = sc55_stb && !ram_offer && !ram_locked ? SC55 : RAM;
    wire owner_t after_sc55 = video_stb && !ram_locked ? VIDEO : RAM;

    always_ff @(posedge clk) begin
        if (reset) begin
            owner <= RAM;
            turn_beats <= '0;
        end else begin
            case (owner)
                VIDEO: if (!video_stb) begin
                    owner <= after_video;
                    turn_beats <= '0;
                end else if (!ctl_stall) begin
                    turn_beats <= turn_beats + 1'b1;
                    if (ram_locked || (&turn_beats && (ram_offer || sc55_stb))) begin
                        owner <= after_video;
                        turn_beats <= '0;
                    end
                end
                SC55: if (!sc55_stb) begin
                    owner <= after_sc55;
                    turn_beats <= '0;
                end else if (!ctl_stall) begin
                    turn_beats <= turn_beats + 1'b1;
                    if (ram_locked || (&turn_beats && (ram_offer || video_stb))) begin
                        owner <= after_sc55;
                        turn_beats <= '0;
                    end
                end
                default: if (!(video_stb || sc55_stb) || ram_locked) begin
                    turn_beats <= '0;
                end else if (!ram_offer || (ram_stb && !ctl_stall && &turn_beats)) begin
                    owner <= sc55_stb ? SC55 : VIDEO;
                    turn_beats <= '0;
                end else if (ram_stb && !ctl_stall) begin
                    turn_beats <= turn_beats + 1'b1;
                end
            endcase
        end
    end

    assign ctl_cyc = ram_cyc || video_cyc || sc55_cyc;
    assign ctl_stb = video_owner ? video_stb : sc55_owner ? sc55_stb : ram_stb;
    assign ctl_we = video_owner ? video_we : sc55_owner ? sc55_we : ram_we;
    assign ctl_addr = video_owner ? video_addr : sc55_owner ? sc55_addr : ram_addr;
    assign ctl_sel = video_owner ? video_sel : sc55_owner ? sc55_sel : ram_sel;
    assign ctl_wdata = video_owner ? video_wdata : sc55_owner ? sc55_wdata : ram_wdata;
    assign ctl_aux = {sc55_owner, video_owner, ram_id};
    assign ram_stall = ctl_stall || owner != RAM;
    assign video_stall = ctl_stall || !video_owner;
    assign sc55_stall = ctl_stall || !sc55_owner;
    assign ram_ack = ctl_ack && ctl_ack_aux[3:2] == 2'b00;
    assign ram_ack_id = ctl_ack_aux[1:0];
    assign video_ack = ctl_ack && ctl_ack_aux[2];
    assign sc55_ack = ctl_ack && ctl_ack_aux[3];
endmodule
