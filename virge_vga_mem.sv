// VGA graphics controller on the CPU's path to video memory, adapted from
// rtl/video/vga_memory.sv (the board's VGA core, left unchanged there).
//
// Every CPU memory access, through the VGA aperture or the linear window,
// passes through here, as in the chip: with the identity settings that
// enhanced modes use (chain 4, write mode 0, no set/reset, rotate 0, no
// ALU function, bit mask FFh, all planes enabled) it is a plain byte path.
//
// Video memory holds the four VGA planes in bytes 0-3 of each dword
// ("group"), so chain 4 maps CPU byte address A to group A/4, plane A mod 4,
// and planar modes address groups directly. The CPU base address (bank,
// CR6A or CR35/CR51) adds bank * 2^14 to the group address (databook 18-6,
// 18-28), for 64 KiB of video memory per step in every mode.
//
// A write becomes one 16-byte line with byte enables: a CPU dword covers at
// most four consecutive groups, all inside one line. Reads fetch the line,
// return the selected planes or the colour compare, and load the latches.
module virge_vga_mem (
    input  wire clk, reset,
    input  virge_pkg::vga_aperture_t config_i,

    // Writes from the command FIFO, in order. addr is the CPU address
    // inside the window (or the linear window offset); bank is added in
    // group units.
    input  wire wr_valid,
    output wire wr_ready,
    input  wire [21:0] wr_addr,
    input  wire [5:0] wr_bank,
    input  wire [3:0] wr_sel,
    input  wire [31:0] wr_data,
    // No translated write is waiting for the CPU port.
    output wire wr_idle,

    // Line writes to the CPU port.
    output logic out_valid,
    input  wire out_ready,
    output virge_pkg::line_t out_line,
    output logic [15:0] out_sel,
    output logic [127:0] out_data,

    // Reads, one at a time, once the write path has drained.
    input  wire rd_valid,
    input  wire [21:0] rd_addr,
    input  wire [5:0] rd_bank,
    input  wire [3:0] rd_sel,
    output logic rd_done,
    output logic [31:0] rd_data,

    output logic line_rd_valid,
    output virge_pkg::line_t line_rd_line,
    input  wire line_rd_done,
    input  wire [127:0] line_rd_data,

    // The four plane latches, for GRF8h-GRFBh.
    output logic [31:0] latches
);
    import virge_pkg::*;

    // Group address and per-lane group/plane numbers for one access.
    typedef struct packed {
        logic [19:0] group;
        logic [3:0][1:0] lane_group;
        logic [3:0][1:0] lane_plane;
        logic odd_even;
    } mapping_t;

    function automatic mapping_t map_access(input logic [21:0] addr, input logic [5:0] bank,
                                            input logic write);
        mapping_t m;
        logic odd_even_word;
        logic [19:0] base;
        m.odd_even = write ? config_i.odd_even_write : config_i.odd_even_read;
        // Odd/even selects planes independently of the CRTC address size.
        odd_even_word = m.odd_even && !config_i.byte_addressing;
        base = config_i.chain4 ? addr[21:2] : odd_even_word ? addr[20:1] : addr[19:0];
        m.group = base + {bank, 14'h0};
        for (int lane = 0; lane < 4; lane++) begin
            m.lane_group[lane] = m.group[1:0] +
                                 (config_i.chain4 ? 2'd0 : odd_even_word ? 2'(lane >> 1) :
                                  m.odd_even && config_i.chain_odd_even ? 2'(lane & 2) : 2'(lane));
            m.lane_plane[lane] = config_i.chain4 ? 2'(lane) :
                                 m.odd_even ? {config_i.read_plane[1], 1'(lane)} : config_i.read_plane;
        end
        return m;
    endfunction

    // ------------------------------------------------------------ writes
    wire mapping_t wmap = map_access(wr_addr, wr_bank, 1'b1);
    logic [15:0] write_enables;
    logic [127:0] write_bytes;
    always_comb begin
        write_enables = '0;
        write_bytes = '0;
        for (int lane = 0; lane < 4; lane++) begin
            logic [3:0] planes;
            logic [7:0] host_byte, rotated, bits_enabled;
            logic [15:0] doubled;
            planes = config_i.plane_enable;
            if (config_i.chain4)
                planes &= 4'b0001 << lane;
            else if (wmap.odd_even)
                planes &= lane[0] ? 4'b1010 : 4'b0101;
            host_byte = wr_data[lane*8 +: 8];
            doubled = {host_byte, host_byte} >> config_i.rotate;
            rotated = doubled[7:0];
            bits_enabled = config_i.write_mode == 3 ? rotated & config_i.bit_mask : config_i.bit_mask;
            for (int plane = 0; plane < 4; plane++) begin
                logic [3:0] byte_index;
                logic [7:0] data_byte, old_byte;
                byte_index = {wmap.lane_group[lane], 2'(plane)};
                old_byte = latches[plane*8 +: 8];
                case (config_i.write_mode)
                    0: data_byte = config_i.enable_set_reset[plane] ?
                                   {8{config_i.set_reset[plane]}} : rotated;
                    2: data_byte = {8{host_byte[plane]}};
                    default: data_byte = {8{config_i.set_reset[plane]}};
                endcase
                case (config_i.alu_op)
                    1: data_byte &= old_byte;
                    2: data_byte |= old_byte;
                    3: data_byte ^= old_byte;
                    default: begin end
                endcase
                if (planes[plane] && wr_sel[lane]) begin
                    write_enables[byte_index] = 1'b1;
                    write_bytes[byte_index*8 +: 8] = config_i.write_mode == 1 ? old_byte :
                        (data_byte & bits_enabled) | (old_byte & ~bits_enabled);
                end
            end
        end
    end

    // One register stage between the FIFO and the CPU port. A write that
    // enables no byte is consumed without reaching memory.
    assign wr_ready = !out_valid || out_ready;
    assign wr_idle = !out_valid;
    always_ff @(posedge clk) begin
        if (reset)
            out_valid <= 1'b0;
        else if (wr_ready) begin
            out_valid <= wr_valid && write_enables != '0;
            out_line <= wmap.group[19:2];
            out_sel <= write_enables;
            out_data <= write_bytes;
        end
    end

    // ------------------------------------------------------------- reads
    wire mapping_t rmap = map_access(rd_addr, rd_bank, 1'b0);
    logic [3:0][1:0] request_group, request_plane;
    logic [3:0] request_sel;
    logic reading;
    logic [31:0] read_result, next_latches;
    always_comb begin
        read_result = '1;
        next_latches = latches;
        for (int lane = 0; lane < 4; lane++) begin
            logic [31:0] group_data;
            logic [7:0] compare_bits;
            group_data = line_rd_data[request_group[lane]*32 +: 32];
            compare_bits = '1;
            for (int plane = 0; plane < 4; plane++)
                if (config_i.color_care[plane])
                    compare_bits &= group_data[plane*8 +: 8] ^ {8{!config_i.color_compare[plane]}};
            if (request_sel[lane]) begin
                next_latches = group_data;
                read_result[lane*8 +: 8] = config_i.read_compare ? compare_bits :
                                           group_data[request_plane[lane]*8 +: 8];
            end
        end
    end

    always_ff @(posedge clk) begin
        rd_done <= 1'b0;
        if (reset) begin
            reading <= 1'b0;
            line_rd_valid <= 1'b0;
            latches <= '0;
        end else begin
            line_rd_valid <= 1'b0;
            if (rd_valid && !reading) begin
                reading <= 1'b1;
                line_rd_valid <= 1'b1;
                line_rd_line <= rmap.group[19:2];
                request_group <= rmap.lane_group;
                request_plane <= rmap.lane_plane;
                request_sel <= rd_sel;
            end
            if (reading && line_rd_done) begin
                reading <= 1'b0;
                rd_done <= 1'b1;
                rd_data <= read_result;
                latches <= next_latches;
            end
        end
    end
endmodule
