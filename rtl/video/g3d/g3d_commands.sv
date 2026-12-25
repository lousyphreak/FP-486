// The command processor of a core that only draws for the Voodoo (g3d.sv
// without FULL): the commands of g3d_cp that need no vertices.
//   1 registers   7 fence   11 tables   12 triangles with gradients   13 pixels
module g3d_commands (
    input  wire clk, reset,
    input  wire host_valid,
    input  wire [31:0] host_data,
    output logic host_pop,
    // To the primitive queue
    output logic state_valid,
    output logic [g3d_pkg::SAW-1:0] state_addr,
    output logic [31:0] state_data,
    input  wire state_ready,
    // Gradient triangles and pixels
    output wire grad_valid,
    input  wire grad_ready, grad_last,
    input  wire grad_idle,                 // all are in the primitive queue: what follows may go there
    output wire idle
);
    import g3d_pkg::*;
    typedef enum logic [1:0] {HEAD, VALUES, FENCE, GRAD} state_t;
    state_t state;
    logic [11:0] left;
    logic [3:0] kind;                      // of the values
    logic [7:0] addr;
    wire head_grad = host_data[31:29] == 3'b110;
    assign grad_valid = host_valid && (state == GRAD || (state == HEAD && head_grad));
    assign idle = state == HEAD && !host_valid && !state_valid && grad_idle;
    always_comb begin
        case (state)
            HEAD: host_pop = head_grad ? grad_ready : grad_idle;
            GRAD: host_pop = grad_ready;
            default: host_pop = !state_valid || state_ready;
        endcase
        if (!host_valid) host_pop = 1'b0;
    end
    always_ff @(posedge clk) begin
        if (state_ready) state_valid <= 1'b0;
        if (host_pop)
            case (state)
                HEAD: begin
                    left <= host_data[27:16];
                    addr <= host_data[7:0];
                    kind <= host_data[31:28] == 4'd1 ? K_REG : host_data[15:12] == 4'd0 ? K_PAL : host_data[15:12];
                    case (host_data[31:28])
                        4'd1, 4'd11: if (host_data[27:16] != 0) state <= VALUES;
                        4'd7: state <= FENCE;
                        4'd12, 4'd13: state <= GRAD;
                        default: ;
                    endcase
                end
                GRAD: if (grad_last) state <= HEAD;
                default: begin
                    state_valid <= 1'b1;
                    state_addr <= state == FENCE ? 12'h03f : {kind, addr};
                    state_data <= host_data;
                    addr <= addr + 1'b1;
                    left <= left - 1'b1;
                    if (state == FENCE || left == 12'd1) state <= HEAD;
                end
            endcase
        if (reset) begin
            state <= HEAD;
            state_valid <= 1'b0;
        end
    end
endmodule
