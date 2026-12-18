module dual_pic (
    input  wire         clk, reset, cyc, stb, we, slave_port, elcr_port,
    input  wire [1:0]   sel,
    input  wire [15:0]  wdata,
    output logic        ack = 1'b0,
    output logic [31:0] rdata,
    input  wire [15:0]  irq_inputs,
    input  wire         inta_start, inta_second,
    output logic        irq = 1'b0,
    output logic [7:0]  irq_vector
);
    wire access = !reset && cyc && stb && |sel;
    wire pic_access = access && !elcr_port;
    wire data_port = !sel[0];
    wire [7:0] write_byte = data_port ? wdata[15:8] : wdata[7:0];
    wire [7:0] master_data, slave_data, master_vector, slave_vector;
    wire master_irq, slave_irq, master_cascade, slave_cascade, slave_poll_ack;
    typedef enum logic [1:0] {IDLE, ACK_MASTER, ACK_SLAVE} ack_state_t;
    ack_state_t ack_state;
    logic cascade_request;
    // PIIX3 Edge/Level Control Registers (4D0h master, 4D1h slave).
    // IRQs 0-2, 8 and 13 stay edge-triggered.
    logic [7:0] elcr_master = 8'h00, elcr_slave = 8'h00;

    wire select_slave = master_cascade && master_vector[2:0] == 3'd2;
    wire slave_start = inta_start && select_slave && slave_cascade;
    pic8259 master (
        .clk, .reset, .irq_inputs({irq_inputs[7:3], cascade_request, irq_inputs[1:0]}),
        .elcr(elcr_master),
        .read(pic_access && !we && !slave_port), .write(pic_access && we && !slave_port), .data_port,
        .wdata(write_byte), .rdata(master_data), .inta_start, .inta_end(inta_second),
        .interrupt_request(master_irq), .poll_acknowledged(), .cascade_irq2(master_cascade),
        .vector(master_vector)
    );
    // IRQ 2 takes the cascade, so as on the AT bus a device on IRQ 2 raises
    // IRQ 9.
    pic8259 #(.MASTER(1'b0)) slave (
        .clk, .reset, .irq_inputs({irq_inputs[15:10], irq_inputs[9] || irq_inputs[2], irq_inputs[8]}),
        .elcr(elcr_slave),
        .read(pic_access && !we && slave_port), .write(pic_access && we && slave_port), .data_port,
        .wdata(write_byte), .rdata(slave_data), .inta_start(slave_start),
        .inta_end(inta_second && ack_state == ACK_SLAVE),
        .interrupt_request(slave_irq), .poll_acknowledged(slave_poll_ack), .cascade_irq2(slave_cascade),
        .vector(slave_vector)
    );

    wire [7:0] read_byte = slave_port ? slave_data : master_data;
    always_ff @(posedge clk) begin
        ack <= access;
        if (access && !we)
            rdata <= elcr_port ? {16'hffff, elcr_slave, elcr_master} :
                     data_port ? {16'hffff, read_byte, 8'hff} : {24'hffffff, read_byte};

        irq <= !reset && ack_state == IDLE && !inta_start && master_irq;
        // Release the cascade during INTA so an already pending slave IRQ
        // can raise a fresh edge after the acknowledge sequence.
        cascade_request <= !reset && slave_irq && !slave_poll_ack && !slave_start && ack_state != ACK_SLAVE;
        if (reset) begin
            ack_state <= IDLE;
            irq_vector <= 8'h0f;
            elcr_master <= 8'h00;
            elcr_slave <= 8'h00;
        end else begin
            if (access && we && elcr_port) begin
                if (sel[0]) elcr_master <= wdata[7:0] & 8'hf8;
                if (sel[1]) elcr_slave <= wdata[15:8] & 8'hde;
            end
            if (inta_start) begin
                ack_state <= slave_start ? ACK_SLAVE : ACK_MASTER;
                irq_vector <= !select_slave ? master_vector : slave_cascade ? slave_vector : 8'hff;
            end else if (inta_second) begin
                ack_state <= IDLE;
            end
        end
    end
endmodule
