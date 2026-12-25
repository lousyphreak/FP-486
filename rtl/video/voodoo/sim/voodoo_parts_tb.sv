// The Voodoo's derivation of the core's registers, and where texels go, for
// voodoo_parts_tb.cpp
module voodoo_parts_tb (
    input  wire clk,
    input  wire [27:0] color_path, input wire [5:0] fog_mode, input wire [31:0] alpha_mode, input wire [20:0] fbz_mode,
    input  wire [23:0] fog_color, chroma, input wire [31:0] color0, color1, texture_mode, tlod, input wire [18:0] base, input wire identify,
    input  wire [1:0] mode,
    input  wire [5:0] state,
    output wire [7:0] number,
    output wire [31:0] value,
    output wire [1:0] use_texture,
    output wire use_color, use_z,
    // Texels
    input  wire [20:2] addr,
    output wire [21:2] at,
    output wire [1:0] half,
    output wire low, present,
    // Conversions
    input  wire is_float,
    input  wire [4:0] fraction,
    input  wire [31:0] d,
    output wire [31:0] q,
    output wire [15:0] coordinate
);
    import voodoo_pkg::*;
    regs_t regs;
    always_comb begin
        regs = '0;
        {regs.color_path, regs.fog_mode, regs.alpha_mode, regs.fbz_mode, regs.color1} =
            {color_path, fog_mode, alpha_mode, fbz_mode, color1};
        regs.unit[0].texture_mode = texture_mode;
        regs.unit[0].tlod = tlod;
        regs.unit[0].base = base;
        regs.identify = identify;
    end
    // The table of voodoo.sv
    wire [4:0] stored_n;
    logic [31:0] stored;
    always_comb
        case (stored_n)
            5'h0b: stored = 32'(fog_color);
            5'h0d: stored = 32'(chroma);
            5'h11: stored = color0;
            5'h12: stored = color1;
            default: stored = '0;
        endcase
    assign number = register_of(state);
    voodoo_state derive (
        .clk, .regs, .mode(mode_t'(mode)), .raw_color(1'b1), .raw_depth(1'b1), .fill(1'b0), .lfb(1'b0), .front(2'd0), .back(2'd1), .origin(10'd479),
        .no_texture(1'b0), .state, .value, .stored_n, .stored, .use_texture, .use_color, .use_z, .use_bank()
    );
    voodoo_texture place (
        .clk, .addr, .tlod, .base, .wide(texture_mode[11]), .sequential(texture_mode[31]), .at, .half, .low, .present
    );
    voodoo_float convert (.clk, .is_float, .fraction, .d, .q);
    voodoo_coordinate coordinates (.clk, .is_float, .d, .q(coordinate));
endmodule
