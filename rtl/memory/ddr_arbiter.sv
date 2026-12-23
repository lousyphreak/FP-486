// Shares the DDR3 controller's Wishbone port between the RAM cache, video
// memory, the SC-55 ROM port and the reads of the display. The RAM cache owns
// the port by default, so a CPU miss reaches the controller without
// arbitration delay. When others wait, the port passes in the order RAM,
// SC-55, video and back to RAM, with a turn of the display after each of
// them. A turn ends when its owner has no request or after 16 accepted
// requests while another master waits. The port switches only between
// accepted requests. AUX routes each reply to its master, so replies may
// arrive after the port has moved on. A locked RAM sequence takes the port
// back after the current owner's next accepted request and keeps it.
//
// The display has a deadline: at 1920x1200 with 32 bits it needs 480 blocks
// every 1351 clocks. When it is urgent, the others only get 2 requests per
// turn. This is enough even if all of these are single blocks in different
// DDR3 rows (make display-bandwidth-test), and a CPU miss still waits for no
// more than one run of the display.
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
    // Only reads
    input  wire         display_cyc, display_stb, display_urgent,
    input  wire [27:4]  display_addr,
    output wire         display_stall, display_ack,
    output wire         ctl_cyc, ctl_stb, ctl_we,
    output wire [27:4]  ctl_addr,
    output wire [15:0]  ctl_sel,
    output wire [127:0] ctl_wdata,
    output wire [3:0]   ctl_aux,
    input  wire         ctl_stall, ctl_ack,
    input  wire [3:0]   ctl_ack_aux
);
    typedef enum logic [1:0] {RAM, VIDEO, SC55, DISPLAY} owner_t;  // Also the upper bits of AUX
    owner_t owner = RAM;
    owner_t last_other = RAM;           // The owner before the display
    logic [3:0] turn_beats = '0;
    wire ram_locked = ram_cyc && ram_lock;
    wire owner_stb = owner == DISPLAY ? display_stb : owner == VIDEO ? video_stb : owner == SC55 ? sc55_stb : ram_stb;
    wire accepted = owner_stb && !ctl_stall;
    wire last_beat = display_urgent && owner != DISPLAY ? turn_beats[0] : &turn_beats;

    // Waiting for a turn, and the next one of them. The RAM cache is also next if there is none.
    logic waiting;
    owner_t next;
    always_comb begin
        case (owner)
            VIDEO: waiting = ram_offer || sc55_stb || display_stb;
            SC55: waiting = ram_offer || video_stb || display_stb;
            DISPLAY: waiting = ram_offer || video_stb || sc55_stb;
            default: waiting = video_stb || sc55_stb || display_stb;
        endcase
        next = RAM;
        if (ram_locked) ;
        else if (display_stb && owner != DISPLAY) next = DISPLAY;
        else case (owner == DISPLAY ? last_other : owner)
            VIDEO: if (sc55_stb && !ram_offer) next = SC55;
                   else if (video_stb && !ram_offer) next = VIDEO;
            SC55: if (video_stb) next = VIDEO;
                  else if (sc55_stb && !ram_offer) next = SC55;
            default: if (sc55_stb) next = SC55;
                     else if (video_stb) next = VIDEO;
        endcase
    end

    logic turn_ends;
    always_comb
        if (owner == RAM)
            turn_ends = waiting && !ram_locked && (!ram_offer || (accepted && last_beat));
        else
            turn_ends = !owner_stb || (accepted && (ram_locked || (last_beat && waiting)));

    always_ff @(posedge clk) begin
        if (turn_ends || (owner == RAM && (!waiting || ram_locked)))
            turn_beats <= '0;
        else if (accepted)
            turn_beats <= turn_beats + 1'b1;
        if (turn_ends) begin
            owner <= next;
            if (owner != DISPLAY) last_other <= owner;
        end
        if (reset) begin
            owner <= RAM;
            last_other <= RAM;
            turn_beats <= '0;
        end
    end

    // The display does not use WE, and SEL and data do not matter for reads.
    assign ctl_cyc = ram_cyc || video_cyc || sc55_cyc || display_cyc;
    assign ctl_stb = owner_stb;
    assign ctl_we = owner == VIDEO ? video_we : owner == SC55 ? sc55_we : owner == RAM && ram_we;
    assign ctl_addr = owner == DISPLAY ? display_addr : owner == VIDEO ? video_addr : owner == SC55 ? sc55_addr : ram_addr;
    assign ctl_sel = owner == VIDEO ? video_sel : owner == SC55 ? sc55_sel : ram_sel;
    assign ctl_wdata = owner == VIDEO ? video_wdata : owner == SC55 ? sc55_wdata : ram_wdata;
    assign ctl_aux = {owner, ram_id};
    assign ram_stall = ctl_stall || owner != RAM;
    assign video_stall = ctl_stall || owner != VIDEO;
    assign sc55_stall = ctl_stall || owner != SC55;
    assign display_stall = ctl_stall || owner != DISPLAY;
    wire owner_t reply_owner = owner_t'(ctl_ack_aux[3:2]);
    assign ram_ack = ctl_ack && reply_owner == RAM;
    assign ram_ack_id = ctl_ack_aux[1:0];
    assign video_ack = ctl_ack && reply_owner == VIDEO;
    assign sc55_ack = ctl_ack && reply_owner == SC55;
    assign display_ack = ctl_ack && reply_owner == DISPLAY;
endmodule
