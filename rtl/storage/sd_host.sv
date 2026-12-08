module sd_host #(
    parameter int WB_HZ = 100_000_000
) (
    input  wire         clk, reset,
    output wire         sd_clk,
    inout  wire         sd_cmd, sd_dat0,
    output logic        ready,
    output logic [31:0] last_sector,
    output wire [31:0]  clock_hz,
    input  wire         start, write,
    input  wire [31:0]  sector,
    input  wire [5:0]   count,
    output logic        done,
    output logic [7:0]  error,
    output wire [11:0]  buffer_addr,
    output wire         buffer_we,
    output wire [31:0]  buffer_wdata,
    input  wire [31:0]  buffer_rdata
);
    localparam int INIT_HALF = (WB_HZ + 499_999) / 500_000;
    localparam int DEFAULT_HALF = (WB_HZ + 49_999_999) / 50_000_000;
    localparam int HIGH_SPEED_HALF = (WB_HZ + 99_999_999) / 100_000_000;
    localparam int DIV_BITS = $clog2(INIT_HALF);
    localparam int OP_TIMEOUT_BITS = $clog2(WB_HZ + 1);

    typedef enum logic [4:0] {
        POWER_UP, RESET_CARD, INTERFACE_COND, APP_CMD, OP_COND, CID, RCA, CSD,
        SELECT_CARD, BLOCK_LENGTH, CHECK_SPEED, SWITCH_SPEED, IDLE, READ_BLOCKS,
        STOP_READ, WRITE_BLOCKS, STOP_WRITE, WRITE_STATUS, FAILED
    } state_t;
    state_t state;

    logic [6:0] power_clocks;
    logic [OP_TIMEOUT_BITS-1:0] op_timer;
    logic card_v2, block_addressed, high_speed, transfer_clock;
    logic [15:0] rca;
    logic [31:0] argument_sector;
    logic [5:0] transfer_count;
    logic [7:0] transfer_error;
    logic waiting;
    wire sample_rising, command_done, hs_supported;
    wire [3:0] switch_function;
    wire [7:0] command_error;
    wire [135:0] response;
    wire [31:0] reply = response[39:8];
    wire [4:0] sdsc_sector_shift = {1'b0, response[83:80]} + {2'b0, response[49:47]} - 5'd7;

    wire [DIV_BITS-1:0] half_period = !transfer_clock ? DIV_BITS'(INIT_HALF - 1) :
        high_speed ? DIV_BITS'(HIGH_SPEED_HALF - 1) : DIV_BITS'(DEFAULT_HALF - 1);
    assign clock_hz = high_speed ? WB_HZ / (2 * HIGH_SPEED_HALF) : WB_HZ / (2 * DEFAULT_HALF);

    logic send_command;
    logic [5:0] command, command_blocks;
    logic [31:0] argument;
    always_comb begin
        send_command = !waiting;
        argument = 0;
        command = 0;
        command_blocks = 1;
        case (state)
            RESET_CARD: command = 0;
            INTERFACE_COND: begin command = 8; argument = 32'h1aa; end
            APP_CMD: command = 55;
            OP_COND: begin command = 41; argument = card_v2 ? 32'h40ff_8000 : 32'h00ff_8000; end
            CID: command = 2;
            RCA: command = 3;
            CSD: begin command = 9; argument = {rca, 16'b0}; end
            SELECT_CARD: begin command = 7; argument = {rca, 16'b0}; end
            BLOCK_LENGTH: begin command = 16; argument = 512; end
            CHECK_SPEED: begin command = 6; argument = 32'h00ff_fff1; end
            SWITCH_SPEED: begin command = 6; argument = 32'h80ff_fff1; end
            READ_BLOCKS: begin
                command = transfer_count == 1 ? 6'd17 : 6'd18;
                argument = argument_sector;
                command_blocks = transfer_count;
            end
            STOP_READ: command = 12;
            WRITE_BLOCKS: begin
                command = transfer_count == 1 ? 6'd24 : 6'd25;
                argument = argument_sector;
                command_blocks = transfer_count;
            end
            STOP_WRITE: command = 12;
            WRITE_STATUS: begin command = 13; argument = {rca, 16'b0}; end
            default: send_command = 0;
        endcase
    end

    sd_link #(.WB_HZ(WB_HZ), .INIT_HALF(INIT_HALF)) link (
        .clk, .reset, .half_period, .sd_clk, .sd_cmd, .sd_dat0, .sample_rising,
        .start(send_command), .command, .argument, .blocks(command_blocks),
        .done(command_done), .error(command_error), .response, .hs_supported, .switch_function,
        .buffer_addr, .buffer_we, .buffer_wdata, .buffer_rdata
    );

    always_ff @(posedge clk) begin
        done <= 0;
        if (reset) begin
            state <= POWER_UP;
            waiting <= 0;
            power_clocks <= 0;
            op_timer <= 0;
            ready <= 0;
            error <= 0;
            last_sector <= 0;
            rca <= 0;
            high_speed <= 0;
            transfer_clock <= 0;
        end else begin
            if (send_command)
                waiting <= 1;
            if (command_done)
                waiting <= 0;
            if ((state == APP_CMD || state == OP_COND) && op_timer != OP_TIMEOUT_BITS'(WB_HZ))
                op_timer <= op_timer + 1'b1;

            case (state)
                POWER_UP: if (sample_rising) begin
                    power_clocks <= power_clocks + 1'b1;
                    if (power_clocks == 79)
                        state <= RESET_CARD;
                end
                IDLE: begin
                    ready <= 1;
                    if (start) begin
                        argument_sector <= block_addressed ? sector : sector << 9;
                        transfer_count <= count;
                        error <= 0;
                        transfer_error <= 0;
                        state <= write ? WRITE_BLOCKS : READ_BLOCKS;
                    end
                end
                FAILED: ;
                default: if (command_done) begin
                    case (state)
                        RESET_CARD: state <= INTERFACE_COND;
                        INTERFACE_COND: begin
                            if (command_error == 1 || (command_error == 0 && reply[11:0] == 12'h1aa)) begin
                                card_v2 <= command_error == 0;
                                state <= APP_CMD;
                            end else begin
                                state <= FAILED;
                                error <= command_error == 0 ? 8'd7 : command_error;
                            end
                        end
                        OP_COND: begin
                            if (command_error != 0 || (!reply[31] && op_timer == OP_TIMEOUT_BITS'(WB_HZ))) begin
                                state <= FAILED;
                                error <= command_error == 0 ? 8'd7 : command_error;
                            end else if (reply[31]) begin
                                block_addressed <= reply[30];
                                state <= CID;
                            end else
                                state <= APP_CMD;
                        end
                        RCA: begin
                            if (command_error != 0 || reply[31:16] == 0 || |reply[15:13]) begin
                                state <= FAILED;
                                error <= command_error == 0 ? 8'd7 : command_error;
                            end else begin
                                rca <= reply[31:16];
                                state <= CSD;
                            end
                        end
                        CSD: begin
                            if (command_error != 0) begin
                                state <= FAILED;
                                error <= command_error;
                            end else if (block_addressed && response[127:126] == 1) begin
                                last_sector <= {response[69:48], 10'h3ff};
                                state <= SELECT_CARD;
                            end else if (!block_addressed && response[127:126] == 0 &&
                                         response[83:80] >= 9) begin
                                last_sector <= (({20'b0, response[73:62]} + 32'd1) << sdsc_sector_shift) - 1'b1;
                                state <= SELECT_CARD;
                            end else begin
                                state <= FAILED;
                                error <= 7;
                            end
                        end
                        APP_CMD, CID, SELECT_CARD, BLOCK_LENGTH: begin
                            if (command_error != 0) begin
                                state <= FAILED;
                                error <= command_error;
                            end else if (state == APP_CMD)
                                state <= OP_COND;
                            else if (state == CID)
                                state <= RCA;
                            else if (state == SELECT_CARD && !block_addressed)
                                state <= BLOCK_LENGTH;
                            else begin
                                transfer_clock <= 1;
                                state <= HIGH_SPEED_HALF < DEFAULT_HALF ? CHECK_SPEED : IDLE;
                            end
                        end
                        CHECK_SPEED: state <= command_error == 0 && hs_supported ? SWITCH_SPEED : IDLE;
                        SWITCH_SPEED: begin
                            high_speed <= command_error == 0 && switch_function == 1;
                            state <= IDLE;
                        end
                        READ_BLOCKS: begin
                            if (transfer_count != 1) begin
                                transfer_error <= command_error;
                                state <= STOP_READ;
                            end else begin
                                error <= command_error;
                                done <= 1;
                                state <= IDLE;
                            end
                        end
                        STOP_READ: begin
                            error <= transfer_error != 0 ? transfer_error : command_error;
                            done <= 1;
                            state <= IDLE;
                        end
                        // A multiple block write ends with CMD12 whatever
                        // happened; either kind then checks the card's
                        // status: back in tran and ready for data.
                        WRITE_BLOCKS: begin
                            if (transfer_count != 1) begin
                                transfer_error <= command_error;
                                state <= STOP_WRITE;
                            end else if (command_error == 0)
                                state <= WRITE_STATUS;
                            else begin
                                error <= command_error;
                                done <= 1;
                                state <= IDLE;
                            end
                        end
                        STOP_WRITE: begin
                            if (transfer_error == 0)
                                transfer_error <= command_error;
                            state <= WRITE_STATUS;
                        end
                        WRITE_STATUS: begin
                            error <= transfer_error != 0 ? transfer_error :
                                     command_error != 0 ? command_error :
                                     reply[12:8] == 5'b01001 ? 8'd0 : 8'd7;
                            done <= 1;
                            state <= IDLE;
                        end
                        default: ;
                    endcase
                end
            endcase
        end
    end
endmodule
