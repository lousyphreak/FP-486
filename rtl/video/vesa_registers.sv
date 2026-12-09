module vesa_registers (
    input wire clk, reset, cyc, stb, we,
    input wire [4:2] addr,
    input wire [25:0] wdata,
    output logic ack,
    output logic [31:0] rdata,
    output vga_types::vesa_config_t config_o,
    output logic [6:0] bank
);
    import vga_types::*;
    // 32-bit registers at 540h (control), 544h (size), 548h (byte pitch),
    // 54Ch (byte display start), and 550h (64 KiB aperture bank).
    always_ff @(posedge clk) begin
        ack <= !reset && cyc && stb;
        if (reset) begin
            config_o <= '0;
            bank <= '0;
        end else if (cyc && stb) begin
            if (we)
                case (addr)
                    0: begin
                        config_o.format <= vesa_format_t'(wdata[1:0]);
                        config_o.blank <= wdata[2];
                    end
                    1: {config_o.height, config_o.width} <= {wdata[25:16], wdata[10:0]};
                    2: config_o.pitch <= wdata[15:0];
                    3: config_o.origin <= wdata[22:0];
                    4: bank <= wdata[6:0];
                    default: begin end
                endcase
            else
                case (addr)
                    0: rdata <= {29'b0, config_o.blank, config_o.format};
                    1: rdata <= {6'b0, config_o.height, 5'b0, config_o.width};
                    2: rdata <= {16'b0, config_o.pitch};
                    3: rdata <= {9'b0, config_o.origin};
                    4: rdata <= {25'b0, bank};
                    default: rdata <= '1;
                endcase
        end
    end
endmodule
