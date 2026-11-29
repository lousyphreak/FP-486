// Roland MPU-401 in UART mode at 330h (data) and 331h (status and command).
// Intelligent-mode commands are acknowledged but not executed. The version
// (ACh) and revision (ADh) requests return 15h and 01h. Command handling
// follows the DOSBox MPU-401 model. The board has no MIDI input, so the read
// queue holds only command replies.
module mpu401 (
    input  wire        clk, reset, cyc, stb, we,
    input  wire [1:0]  sel,
    input  wire [15:0] wdata,
    output logic       ack,
    output logic [31:0] rdata,
    // Raised while a reply waits to be read.
    output logic       irq,
    output logic       midi_valid,
    output logic [7:0] midi_data,
    input  wire        midi_ready
);
    localparam logic [7:0] ACK = 8'hfe;
    logic uart_mode;
    logic [7:0] replies [0:3];
    logic [2:0] reply_count;

    wire access = cyc && stb && !reset;
    wire data_write = access && we && sel[0];
    wire command_write = access && we && sel[1];
    wire data_read = access && !we && sel[0];
    wire [7:0] command = wdata[15:8];
    // Bit 7 clear: data is ready to read. Bit 6 clear: the port accepts a byte.
    wire [7:0] status = {reply_count == 0, !midi_ready, 6'h3f};

    always_ff @(posedge clk) begin : port
        logic [2:0] count;
        ack <= access;
        midi_valid <= 1'b0;
        if (access && !we)
            rdata <= {16'hffff, sel[1] ? status : 8'hff,
                      sel[0] && reply_count != 0 ? replies[0] : 8'hff};
        if (reset) begin
            uart_mode <= 1'b0;
            reply_count <= '0;
            irq <= 1'b0;
        end else begin
            count = reply_count;
            if (data_read && count != 0) begin
                for (int i = 0; i < 3; ++i) replies[i] <= replies[i + 1];
                count = count - 1'b1;
            end
            if (data_write && uart_mode && midi_ready) begin
                midi_valid <= 1'b1;
                midi_data <= wdata[7:0];
            end
            // In UART mode only a reset is recognized, and it sends no
            // acknowledge. Other commands queue an acknowledge and any data.
            if (command_write && uart_mode) begin
                if (command == 8'hff) begin
                    uart_mode <= 1'b0;
                    count = '0;
                end
            end else if (command_write) begin
                if (command == 8'hff) count = '0;
                if (command == 8'h3f) uart_mode <= 1'b1;
                if (count < 4) begin
                    replies[2'(count)] <= ACK;
                    count = count + 1'b1;
                end
                if ((command == 8'hac || command == 8'had) && count < 4) begin
                    replies[2'(count)] <= command == 8'hac ? 8'h15 : 8'h01;
                    count = count + 1'b1;
                end
            end
            reply_count <= count;
            irq <= count != 0;
        end
    end
endmodule
