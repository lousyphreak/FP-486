module sbpro_mixer (
    input  wire        clk, reset, cyc, stb, we,
    input  wire [1:0]  sel,
    input  wire [15:0] wdata,
    output logic       ack,
    output logic [31:0] rdata,
    output logic [5:0] master_volume, fm_volume, pcm_volume, line_volume,
    output logic       pcm_stereo, pcm_filter_bypass
);
    localparam logic [5:0] RESET_MASTER_VOLUME = {3'd2, 3'd2};
    localparam logic [5:0] RESET_SOURCE_VOLUME = {3'd4, 3'd4};
    logic [7:0] index;
    // CT1345 controls for the board's unconnected analog sources. Line in
    // carries the SC-55.
    logic [5:0] cd_volume;
    logic [1:0] mic_volume;
    logic [3:0] input_control;
    wire access = cyc && stb && !reset;
    wire index_write = access && we && sel[0];
    wire data_write = access && we && sel[1];
    // A word write to 224h sends the new index before its data byte.
    wire [7:0] reg_index = index_write ? wdata[7:0] : index;
    wire reset_mixer = data_write && reg_index == 8'h00;
    wire [5:0] write_volume = {wdata[15:13], wdata[11:9]};

    logic [7:0] read_byte;
    always_comb begin
        case (index)
            8'h04: read_byte = {pcm_volume[5:3], 1'b0, pcm_volume[2:0], 1'b0};
            8'h0a: read_byte = {5'b0, mic_volume, 1'b0};
            8'h0c: read_byte = {2'b0, input_control[3], 1'b0, input_control[2:0], 1'b0};
            8'h0e: read_byte = {2'b0, pcm_filter_bypass, 3'b0, pcm_stereo, 1'b0};
            8'h22: read_byte = {master_volume[5:3], 1'b0, master_volume[2:0], 1'b0};
            8'h26: read_byte = {fm_volume[5:3], 1'b0, fm_volume[2:0], 1'b0};
            8'h28: read_byte = {cd_volume[5:3], 1'b0, cd_volume[2:0], 1'b0};
            8'h2e: read_byte = {line_volume[5:3], 1'b0, line_volume[2:0], 1'b0};
            default: read_byte = 8'h00;
        endcase
    end

    always_ff @(posedge clk) begin
        ack <= access;
        if (access && !we)
            rdata <= {16'hffff, sel[1] ? read_byte : 8'hff, 8'hff};

        if (reset)
            index <= '0;
        else if (index_write)
            index <= wdata[7:0];

        if (reset || reset_mixer) begin
            master_volume <= RESET_MASTER_VOLUME;
            fm_volume <= RESET_SOURCE_VOLUME;
            pcm_volume <= RESET_SOURCE_VOLUME;
            cd_volume <= '0;
            line_volume <= '0;
            mic_volume <= '0;
            input_control <= '0;
            pcm_stereo <= 1'b0;
            pcm_filter_bypass <= 1'b0;
        end else if (data_write) begin
            case (reg_index)
                8'h04: pcm_volume <= write_volume;
                8'h0a: mic_volume <= wdata[10:9];
                8'h0c: input_control <= {wdata[13], wdata[11:9]};
                8'h0e: {pcm_filter_bypass, pcm_stereo} <= {wdata[13], wdata[9]};
                8'h22: master_volume <= write_volume;
                8'h26: fm_volume <= write_volume;
                8'h28: cd_volume <= write_volume;
                8'h2e: line_volume <= write_volume;
                default: ;
            endcase
        end
    end
endmodule
