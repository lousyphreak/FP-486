module vga_memory #(parameter bit COMBINE_WRITES = 1'b0) (
    input  wire clk, reset,
    input  vga_types::aperture_config_t config_i,
    input  wire vesa_active, linear,
    input  wire [6:0] vesa_bank,
    input  wire cyc, stb, we, lock, flush_writes,
    input  wire [22:2] addr,
    input  wire [3:0] sel,
    input  wire [31:0] wdata,
    output logic ack,
    output wire stall, writes_pending,
    output logic [31:0] rdata,

    output wire vram_cyc, vram_stb, vram_we,
    output wire [27:4] vram_addr,
    output wire [15:0] vram_sel,
    output wire [127:0] vram_wdata,
    input  wire vram_stall, vram_ack,
    input  wire [127:0] vram_rdata
);
    import memory_map_pkg::*;
    typedef enum logic [2:0] {IDLE, PREPARE, REQUEST, RESPONSE, READ_DATA} state_t;
    state_t state;
    logic [31:0] latches;
    logic request_write, request_linear, request_lock;
    logic [3:0] request_sel;
    logic [22:2] request_addr;
    logic [31:0] request_data;
    logic [127:0] read_block;
    logic [1:0] request_group [4], request_plane [4];
    logic [16:0] offset;
    logic mapped;
    always_comb begin
        offset = {request_addr, 2'b00};
        mapped = config_i.ram_enable;
        case (config_i.window_select)
            2'd1: mapped = mapped && !request_addr[16];
            2'd2: begin
                mapped = mapped && request_addr[16:15] == 2'b10;
                offset[16:15] = '0;
            end
            2'd3: begin
                mapped = mapped && request_addr[16:15] == 2'b11;
                offset[16:15] = '0;
            end
            default: begin end
        endcase
    end

    wire odd_even = request_write ? config_i.odd_even_write : config_i.odd_even_read;
    // Odd/even selects planes independently of the CRTC address size.
    wire odd_even_word = odd_even && !config_i.byte_addressing;
    wire [15:0] base_group = config_i.chain4 ? {1'b0, offset[16:2]} :
                             odd_even_word ? offset[16:1] : offset[15:0];
    wire [13:0] block_addr = config_i.extended_memory ? base_group[15:2] : {2'b00, base_group[13:2]};
    // The linear window remains readable as reserved DDR3 in VGA modes.
    wire packed_access = request_linear ? (vesa_active || !request_write) :
                                         (vesa_active && !request_addr[16]);
    wire [22:4] packed_block = request_linear ? request_addr[22:4] : {vesa_bank, request_addr[15:4]};

    logic [15:0] write_enables;
    logic [127:0] write_bytes;
    logic [1:0] group_number [4], plane_number [4];
    always_comb begin
        write_enables = '0;
        write_bytes = '0;
        for (int lane = 0; lane < 4; lane++) begin
            logic [3:0] planes;
            logic [7:0] host_byte, rotated, bits_enabled;
            logic [15:0] doubled;
            group_number[lane] = base_group[1:0] +
                                 (config_i.chain4 ? 2'd0 : odd_even_word ? 2'(lane >> 1) :
                                  odd_even && config_i.chain_odd_even ? 2'(lane & 2) : 2'(lane));
            plane_number[lane] = config_i.chain4 ? 2'(lane) :
                                 odd_even ? {config_i.read_plane[1], 1'(lane)} : config_i.read_plane;
            planes = config_i.plane_enable;
            if (config_i.chain4)
                planes &= 4'b0001 << lane;
            else if (odd_even)
                planes &= lane[0] ? 4'b1010 : 4'b0101;
            host_byte = request_data[lane*8 +: 8];
            doubled = {host_byte, host_byte} >> config_i.rotate;
            rotated = doubled[7:0];
            bits_enabled = config_i.write_mode == 3 ? rotated & config_i.bit_mask : config_i.bit_mask;
            for (int plane = 0; plane < 4; plane++) begin
                logic [3:0] byte_index;
                logic [7:0] data_byte, old_byte;
                byte_index = {group_number[lane], 2'(plane)};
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
                if (planes[plane] && request_sel[lane]) begin
                    write_enables[byte_index] = 1'b1;
                    write_bytes[byte_index*8 +: 8] = config_i.write_mode == 1 ? old_byte :
                        (data_byte & bits_enabled) | (old_byte & ~bits_enabled);
                end
            end
        end
    end

    logic [31:0] read_result, next_latches;
    always_comb begin
        read_result = '1;
        next_latches = latches;
        for (int lane = 0; lane < 4; lane++) begin
            logic [31:0] group_data;
            logic [7:0] compare_bits;
            group_data = read_block[request_group[lane]*32 +: 32];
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

    // Buffer physical bytes after applying VGA plane and latch semantics.
    // Bank changes and planar register changes cannot affect a queued store.
    wire [27:4] access_addr = packed_access ? {VESA_VRAM_BASE[27:23], packed_block} :
                                             {VGA_VRAM_BASE[27:18], block_addr};
    wire [15:0] write_mask = packed_access ? {12'b0, request_sel} << {request_addr[3:2], 2'b00} :
                                            write_enables;
    wire [127:0] write_data = packed_access ? {4{request_data}} : write_bytes;
    wire mapped_access = packed_access || (!request_linear && mapped);
    wire bypass = !mapped_access || (request_write && write_mask == 0);
    wire buffer_write = COMBINE_WRITES && request_write && !request_lock;
    wire buffer_ready, drain_ready, draining;
    wire [27:4] drain_addr;
    wire [15:0] drain_sel;
    wire [127:0] drain_data;
    logic drain_issued;
    wire enqueue = state == PREPARE && !bypass && buffer_write && buffer_ready;
    // Freeze the drain payload before asserting STB. The head cannot be
    // merged while scanout owns the port or DDR3 is stalling the request.
    wire start_drain = (state == IDLE || state == PREPARE) && drain_ready && !enqueue;
    if (COMBINE_WRITES) begin : combined
        ddr_write_buffer buffer (
            .clk, .reset, .store(enqueue), .addr(access_addr), .prefetch_addr(24'b0),
            .sel(write_mask), .wdata(write_data),
            .force_drain(flush_writes || (state == PREPARE && (!request_write || request_lock))),
            .drain_start(start_drain), .drain_done(draining && vram_ack),
            .ready(buffer_ready), .next_ready(), .pending(writes_pending), .submitted(draining),
            .next_addr(24'b0), .next_dependency(), .prefetch_pending(), .drain_ready,
            .drain_addr, .drain_sel, .drain_data
        );
    end else begin : unbuffered
        assign {buffer_ready, writes_pending, draining, drain_ready, drain_addr, drain_sel, drain_data} = '0;
    end

    logic [27:4] direct_addr;
    logic [15:0] direct_sel;
    logic [127:0] direct_data;
    assign stall = state != IDLE;
    assign vram_cyc = draining || state == REQUEST || state == RESPONSE;
    assign vram_stb = draining ? !drain_issued : state == REQUEST;
    assign vram_we = draining || request_write;
    assign vram_addr = draining ? drain_addr : direct_addr;
    assign vram_sel = draining ? drain_sel : direct_sel;
    assign vram_wdata = draining ? drain_data : direct_data;

    always_ff @(posedge clk) begin
        if (reset || !draining || vram_ack)
            drain_issued <= 1'b0;
        else if (!vram_stall)
            drain_issued <= 1'b1;
    end

    always_ff @(posedge clk) begin
        ack <= 1'b0;
        if (reset) begin
            state <= IDLE;
            latches <= '0;
        end else begin
            case (state)
                IDLE: if (cyc && stb) begin
                    request_write <= we;
                    request_linear <= linear;
                    request_lock <= lock;
                    request_sel <= sel;
                    request_addr <= addr;
                    request_data <= wdata;
                    state <= PREPARE;
                end
                PREPARE: begin
                    if (bypass || enqueue) begin
                        rdata <= '1;
                        ack <= 1'b1;
                        state <= IDLE;
                    end else if (!buffer_write && !writes_pending) begin
                        // Reads and locked writes observe all earlier stores.
                        request_group <= group_number;
                        request_plane <= plane_number;
                        direct_addr <= access_addr;
                        direct_data <= write_data;
                        direct_sel <= request_write ? write_mask : 16'hffff;
                        state <= REQUEST;
                    end
                end
                REQUEST: if (!vram_stall) state <= RESPONSE;
                RESPONSE: if (vram_ack) begin
                    if (request_write) begin
                        ack <= 1'b1;
                        state <= IDLE;
                    end else begin
                        read_block <= vram_rdata;
                        state <= READ_DATA;
                    end
                end
                READ_DATA: begin
                    if (packed_access)
                        rdata <= read_block[32 * request_addr[3:2] +: 32];
                    else begin
                        rdata <= read_result;
                        latches <= next_latches;
                    end
                    ack <= 1'b1;
                    state <= IDLE;
                end
            endcase
        end
    end
endmodule
