module isa_dma (
    input  wire        clk, reset, cyc, stb, we, page_port,
    input  wire [3:2]  addr,
    input  wire [3:0]  sel,
    input  wire [31:0] wdata,
    output logic       ack,
    output logic [31:0] rdata,
    input  wire        dreq,
    output wire        dack, terminal,
    output wire [7:0]  data,
    output wire        mem_req, mem_we,
    output wire [23:0] mem_addr,
    input  wire        mem_busy, mem_ack,
    input  wire [31:0] mem_rdata
);
    localparam int SOUND_CHANNEL = 1;
    logic [15:0] current_addr [4], current_count [4];
    logic [7:0] page [4];
    logic [15:0] base_addr, base_count;
    logic [5:0] mode;
    logic [3:0] masked, software_request;
    logic high_byte, disabled, tc, block_active;

    wire access = cyc && stb && !reset && !mem_busy;
    wire [1:0] lane = sel[0] ? 2'd0 : sel[1] ? 2'd1 : sel[2] ? 2'd2 : 2'd3;
    wire [3:0] port_index = {addr, lane};
    wire [7:0] byte_out = wdata[8 * lane +: 8];
    wire [1:0] channel = port_index[2:1];
    wire [1:0] page_channel = addr[2] ? 2'd0 : lane == 1 ? 2'd2 : lane == 2 ? 2'd3 : 2'd1;
    wire master_clear = access && we && !page_port && port_index == 4'hd;
    wire [15:0] current = port_index[0] ? current_count[channel] : current_addr[channel];
    wire [7:0] register_byte = high_byte ? current[15:8] : current[7:0];
    wire [3:0] requests = software_request | {2'b0, dreq, 1'b0};
    wire block_mode = mode[5:4] == 2'b10;
    wire auto_init = mode[2];

    // Channel 1 is connected to the Sound Blaster for both transfer directions.
    assign mem_we = mode[1:0] == 2'b01;
    assign mem_req = !disabled && mode[5:4] != 2'b11 && (mem_we || mode[1:0] == 2'b10) &&
                     ((!masked[SOUND_CHANNEL] && (dreq || block_active)) ||
                      (block_mode && software_request[SOUND_CHANNEL]));
    assign mem_addr = {page[SOUND_CHANNEL], current_addr[SOUND_CHANNEL]};
    assign dack = mem_ack && !reset;
    assign terminal = dack && current_count[SOUND_CHANNEL] == 0;
    assign data = mem_rdata[8 * current_addr[SOUND_CHANNEL][1:0] +: 8];

    logic [7:0] byte_in;
    always_comb begin
        byte_in = 8'hff;
        if (page_port)
            byte_in = page[page_channel];
        else if (!port_index[3])
            byte_in = register_byte;
        else if (port_index == 4'h8)
            byte_in = {requests, 2'b0, tc, 1'b0};
        else if (port_index == 4'hd)
            byte_in = 8'h00;  // The temporary register is used for memory-to-memory DMA.
        else if (port_index == 4'hf)
            byte_in = {4'hf, masked};
    end

    always_ff @(posedge clk) begin
        ack <= access;
        if (access && !we) begin
            rdata <= '1;
            rdata[8 * lane +: 8] <= byte_in;
        end

        if (reset) begin
            for (int i = 0; i < 4; i++) begin
                current_addr[i] <= '0;
                current_count[i] <= '0;
                page[i] <= '0;
            end
            base_addr <= '0;
            base_count <= '0;
            mode <= '0;
        end else if (access && we) begin
            if (page_port) begin
                page[page_channel] <= byte_out;
            end else if (!port_index[3]) begin
                if (port_index[0]) begin
                    current_count[channel][8 * high_byte +: 8] <= byte_out;
                    if (channel == 2'(SOUND_CHANNEL))
                        base_count[8 * high_byte +: 8] <= byte_out;
                end else begin
                    current_addr[channel][8 * high_byte +: 8] <= byte_out;
                    if (channel == 2'(SOUND_CHANNEL))
                        base_addr[8 * high_byte +: 8] <= byte_out;
                end
            end else if (port_index == 4'hb && byte_out[1:0] == 2'(SOUND_CHANNEL)) begin
                mode <= byte_out[7:2];
            end
        end else if (dack) begin
            current_addr[SOUND_CHANNEL] <= terminal && auto_init ? base_addr :
                                      mode[3] ? current_addr[SOUND_CHANNEL] - 1'b1 : current_addr[SOUND_CHANNEL] + 1'b1;
            current_count[SOUND_CHANNEL] <= terminal && auto_init ? base_count : current_count[SOUND_CHANNEL] - 1'b1;
        end

        if (reset || master_clear) begin
            masked <= '1;
            software_request <= '0;
            high_byte <= 1'b0;
            disabled <= 1'b0;
            tc <= 1'b0;
            block_active <= 1'b0;
        end else if (access && !page_port) begin
            if (!port_index[3])
                high_byte <= !high_byte;
            else if (we) begin
                case (port_index)
                    4'h8: disabled <= byte_out[2];
                    4'h9: software_request[byte_out[1:0]] <= byte_out[2];
                    4'ha: masked[byte_out[1:0]] <= byte_out[2];
                    4'hb: if (byte_out[1:0] == 2'(SOUND_CHANNEL)) block_active <= 1'b0;
                    4'hc: high_byte <= 1'b0;
                    4'he: masked <= '0;
                    4'hf: masked <= byte_out[3:0];
                    default: ;
                endcase
            end else if (port_index == 4'h8)
                tc <= 1'b0;
        end else if (dack) begin
            block_active <= block_mode && !terminal;
            if (terminal) begin
                tc <= 1'b1;
                software_request[SOUND_CHANNEL] <= 1'b0;
                if (!auto_init)
                    masked[SOUND_CHANNEL] <= 1'b1;
            end
        end
    end
endmodule
