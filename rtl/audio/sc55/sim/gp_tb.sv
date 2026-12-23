// The GP with its delay memory, for the replay and filter checks.
module sc55_gp_tb (
    input  wire        clk, reset, sample_tick, gp4,
    input  wire        reg_valid, reg_write,
    input  wire [5:0]  reg_address,
    input  wire [7:0]  reg_wdata,
    output wire        reg_ready,
    output wire [7:0]  reg_rdata,
    output wire        irq, frame_missed,
    output wire        wave_valid,
    output wire [21:0] wave_address,
    input  wire        wave_ready,
    input  wire [7:0]  wave_data,
    output wire        pcm_valid,
    input  wire        pcm_ready,
    output wire signed [15:0] pcm_left, pcm_right
);
    wire [13:0] delay_address;
    wire delay_write;
    wire [15:0] delay_wdata, delay_rdata;
    // The GP stays in reset until its memories are clear.
    logic [14:0] clear_count;
    wire clearing = reset || !clear_count[14];
    always_ff @(posedge clk) clear_count <= reset ? '0 : clear_count + 15'(clearing);
    sc55_gp gp (
        .clk, .reset(clearing), .clear_address(clear_count[8:0]), .sample_tick, .gp4, .reg_valid, .reg_write, .reg_address, .reg_wdata, .reg_ready, .reg_rdata,
        .irq, .oversampling(), .last_voice_slot(), .frame_missed, .wave_valid, .wave_address, .wave_ready, .wave_data,
        .delay_address, .delay_write, .delay_wdata, .delay_rdata,
        .pcm_valid, .pcm_ready, .pcm_left, .pcm_right, .dac_left(), .dac_right()
    );
    synth_delay_ram delay_ram (
        .clk, .address_a(clearing ? clear_count[13:0] : delay_address), .write_a(clearing || delay_write),
        .wdata_a(clearing ? 16'b0 : delay_wdata), .rdata_a(delay_rdata),
        .address_b(14'b0), .write_b(1'b0), .wdata_b(16'b0), .rdata_b()
    );
endmodule
