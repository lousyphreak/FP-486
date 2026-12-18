module pic8259 #(
    parameter bit MASTER = 1'b1
) (
    input  wire       clk, reset,
    input  wire [7:0] irq_inputs,
    input  wire [7:0] elcr,
    input  wire       read, write, data_port,
    input  wire [7:0] wdata,
    output wire [7:0] rdata,
    input  wire       inta_start, inta_end,
    output wire       interrupt_request, poll_acknowledged, cascade_irq2,
    output wire [7:0] vector
);
    typedef enum logic [1:0] {READY, ICW2, ICW3, ICW4} init_state_t;
    init_state_t init_state;
    logic single, need_icw4, level_trigger, master_role;
    logic auto_eoi, rotate_auto, special_mask, special_nested, read_isr;
    logic [4:0] vector_base;
    logic cascade_configured;
    logic [2:0] lowest_priority;
    logic [7:0] imr, isr, edge_requests, previous_inputs;
    logic [3:0] auto_service, poll_result;
    logic poll_pending;

    // Return a valid bit and the highest-priority request.
    function automatic logic [3:0] highest(input logic [7:0] requests, input logic [2:0] lowest);
        logic [2:0] index;
        highest = 4'b0111;
        for (int offset = 0; offset < 8; offset++) begin
            index = lowest - 3'(offset);
            if (requests[index])
                highest = {1'b1, index};
        end
    endfunction

    assign cascade_irq2 = cascade_configured && master_role == MASTER;
    // In edge mode, a new request requires a rising edge, and the line
    // must still be high when the first acknowledge starts. Per-line ELCR
    // bits (4D0h/4D1h) select level triggering for routed PCI IRQs.
    wire [7:0] edge_pending = irq_inputs & (edge_requests | ~previous_inputs);
    wire [7:0] level_mask = level_trigger ? 8'hff : elcr;
    wire [7:0] irr = (level_mask & irq_inputs) | (~level_mask & edge_pending);
    wire [7:0] requests = irr & ~imr;
    wire [7:0] service = isr & ~(special_mask ? imr : 8'b0);
    wire [7:0] nestable = special_nested && cascade_irq2 ? 8'h04 : 8'h00;
    wire [7:0] blockers = service & ~(nestable & requests);
    wire [3:0] candidate = highest(requests | blockers, lowest_priority);
    assign interrupt_request = init_state == READY && candidate[3] && !blockers[candidate[2:0]];
    assign vector = {vector_base, interrupt_request ? candidate[2:0] : 3'd7};

    wire command = write && !data_port;
    wire initialize = command && wdata[4];
    wire ocw2 = init_state == READY && command && !wdata[4] && !wdata[3];
    wire ocw3 = init_state == READY && command && !wdata[4] && wdata[3];
    wire poll_read = poll_pending && read;
    assign poll_acknowledged = poll_read && poll_result[3];
    assign rdata = poll_pending ? {poll_result[3], 4'b0, poll_result[2:0]} :
                   data_port ? imr : read_isr ? isr : irr;

    wire [3:0] in_service = highest(service, lowest_priority);
    wire [3:0] eoi = wdata[6] ? {1'b1, wdata[2:0]} : in_service;
    wire [7:0] eoi_mask = ocw2 && wdata[5] && eoi[3] ? 8'b1 << eoi[2:0] : 8'b0;
    wire [7:0] auto_mask = inta_end && auto_service[3] ? 8'b1 << auto_service[2:0] : 8'b0;
    wire accepted = inta_start && interrupt_request;
    wire [7:0] accepted_mask = accepted ? 8'b1 << candidate[2:0] : 8'b0;
    wire [7:0] poll_mask = poll_acknowledged ? 8'b1 << poll_result[2:0] : 8'b0;

    always_ff @(posedge clk) begin
        previous_inputs <= irq_inputs;
        if (reset || initialize) begin
            init_state <= reset ? READY : ICW2;
            single <= !reset && wdata[1];
            need_icw4 <= !reset && wdata[0];
            level_trigger <= !reset && wdata[3];
            master_role <= MASTER;
            cascade_configured <= 1'b0;
            auto_eoi <= 1'b0;
            auto_service <= '0;
            rotate_auto <= 1'b0;
            special_mask <= 1'b0;
            special_nested <= 1'b0;
            read_isr <= 1'b0;
            poll_pending <= 1'b0;
            lowest_priority <= 3'd7;
            imr <= reset ? 8'hff : 8'h00;
            isr <= '0;
            edge_requests <= '0;
            if (reset)
                vector_base <= MASTER ? 5'h01 : 5'h0e;
        end else begin
            edge_requests <= edge_pending & ~level_mask & ~(accepted_mask | poll_mask);
            isr <= (isr & ~(eoi_mask | auto_mask)) | accepted_mask | (auto_eoi ? 8'b0 : poll_mask);
            if (inta_start)
                auto_service <= {auto_eoi && accepted, candidate[2:0]};
            else if (inta_end)
                auto_service <= '0;

            if (write && data_port) begin
                case (init_state)
                    ICW2: begin
                        vector_base <= wdata[7:3];
                        init_state <= !single ? ICW3 : need_icw4 ? ICW4 : READY;
                    end
                    ICW3: begin
                        cascade_configured <= MASTER ? wdata[2] : wdata[2:0] == 3'd2;
                        init_state <= need_icw4 ? ICW4 : READY;
                    end
                    ICW4: begin
                        master_role <= wdata[3] ? wdata[2] : MASTER;
                        // Special fully nested mode serves the master only.
                        special_nested <= MASTER && wdata[4];
                        auto_eoi <= wdata[1];
                        init_state <= READY;
                    end
                    READY: imr <= wdata;
                endcase
            end

            if (poll_read)
                poll_pending <= 1'b0;
            if (ocw3) begin
                if (wdata[6])
                    special_mask <= wdata[5];
                if (wdata[1])
                    read_isr <= wdata[0];
                if (wdata[2]) begin
                    poll_pending <= 1'b1;
                    poll_result <= interrupt_request ? {1'b1, candidate[2:0]} : 4'b0;
                end
            end

            if (ocw2 && !wdata[6] && !wdata[5])
                rotate_auto <= wdata[7];
            if (ocw2 && wdata[7] && wdata[6])
                lowest_priority <= wdata[2:0];
            else if (ocw2 && wdata[7] && wdata[5] && eoi[3])
                lowest_priority <= eoi[2:0];
            else if (rotate_auto && inta_end && auto_service[3])
                lowest_priority <= auto_service[2:0];
            else if (rotate_auto && auto_eoi && poll_acknowledged)
                lowest_priority <= poll_result[2:0];
        end
    end
endmodule
