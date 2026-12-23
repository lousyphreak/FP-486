// Register values for reconfiguring a 7 series MMCM at runtime, see XAPP888.
//
// Only what a video clock needs: a fractional feedback multiplier and integer
// output dividers with 50% duty cycle and no phase shift.
package mmcm_settings_pkg;
    // The VCO runs at reference * multiply_eighths / 8 / reference_divide. The serial clock
    // is the VCO divided by serial_divide, the pixel clock is a fifth of that.
    typedef struct packed {
        logic [6:0] reference_divide;  // 1 to 106
        logic [9:0] multiply_eighths;  // 16 to 512 (2.000 to 64.000)
        logic [6:0] serial_divide;     // 1 to 25
    } clock_settings_t;

    function automatic logic settings_valid(input clock_settings_t s);
        return s.reference_divide >= 1 && s.reference_divide <= 106 &&
               s.multiply_eighths >= 16 && s.multiply_eighths <= 512 &&
               s.serial_divide >= 1 && s.serial_divide <= 25;
    endfunction

    typedef struct packed {
        logic [6:0]  address;
        logic [15:0] keep;   // Bits to preserve from the current register value
        logic [15:0] value;
    } register_write_t;

    localparam int REGISTER_WRITES = 14;

    // {edge, no_count, high_time, low_time}
    function automatic logic [13:0] integer_counter(input logic [7:0] divide);
        logic [6:0] high;
        high = divide[7:1];
        return divide == 1 ? {1'b0, 1'b1, 6'd1, 6'd1} : {divide[0], 1'b0, high[5:0], 6'(divide - 8'(high))};
    endfunction

    // {reference and feedback delay, lock count}, indexed by the integer multiplier
    function automatic logic [14:0] lock_settings(input logic [6:0] multiply);
        logic [4:0] delay;
        logic [9:0] count;
        case (multiply)
            7'd1, 7'd2: delay = 5'd6;
            7'd3:       delay = 5'd8;
            7'd4:       delay = 5'd11;
            7'd5:       delay = 5'd14;
            7'd6:       delay = 5'd17;
            7'd7:       delay = 5'd19;
            7'd8:       delay = 5'd22;
            7'd9:       delay = 5'd25;
            7'd10:      delay = 5'd28;
            default:    delay = 5'd31;
        endcase
        if (multiply <= 10)      count = 10'd1000;
        else if (multiply == 11) count = 10'd900;
        else if (multiply == 12) count = 10'd825;
        else if (multiply == 13) count = 10'd750;
        else if (multiply == 14) count = 10'd700;
        else if (multiply == 15) count = 10'd650;
        else if (multiply == 16) count = 10'd625;
        else if (multiply == 17) count = 10'd575;
        else if (multiply == 18) count = 10'd550;
        else if (multiply == 19) count = 10'd525;
        else if (multiply == 20) count = 10'd500;
        else if (multiply == 21) count = 10'd475;
        else if (multiply == 22) count = 10'd450;
        else if (multiply == 23) count = 10'd425;
        else if (multiply <= 25) count = 10'd400;
        else if (multiply == 26) count = 10'd375;
        else if (multiply <= 28) count = 10'd350;
        else if (multiply <= 30) count = 10'd325;
        else if (multiply <= 33) count = 10'd300;
        else if (multiply <= 36) count = 10'd275;
        else                     count = 10'd250;
        return {delay, count};
    endfunction

    // {charge pump, loop filter resistor} for BANDWIDTH = "OPTIMIZED"
    function automatic logic [7:0] filter_settings(input logic [6:0] multiply);
        logic [7:0] result;
        case (multiply)
            7'd1:                       result = 8'b0010_1111;
            7'd2:                       result = 8'b0100_1111;
            7'd3:                       result = 8'b0101_1011;
            7'd4:                       result = 8'b0111_0111;
            7'd5:                       result = 8'b1101_0111;
            7'd6:                       result = 8'b1110_1011;
            7'd7:                       result = 8'b1110_1101;
            7'd8:                       result = 8'b1111_0011;
            7'd9:                       result = 8'b1110_0101;
            7'd10, 7'd17, 7'd18:        result = 8'b1111_0101;
            7'd11, 7'd13, 7'd14, 7'd15, 7'd16: result = 8'b1111_1001;
            7'd12:                      result = 8'b1101_0001;
            7'd19, 7'd20, 7'd21:        result = 8'b1100_0001;
            7'd22, 7'd23, 7'd24, 7'd25: result = 8'b0101_1100;
            7'd42, 7'd43, 7'd44, 7'd45, 7'd46: result = 8'b0010_1000;
            7'd47, 7'd48:               result = 8'b0111_0001;
            7'd49, 7'd50, 7'd51, 7'd52: result = 8'b0100_1100;
            7'd53, 7'd54:               result = 8'b0110_0001;
            7'd55, 7'd56, 7'd57:        result = 8'b0101_0110;
            7'd58, 7'd59, 7'd60, 7'd61: result = 8'b0010_0100;
            7'd62:                      result = 8'b0100_1010;
            7'd63, 7'd64:               result = 8'b0011_1100;
            default:                    result = 8'b0011_0100; // 26 to 41
        endcase
        return result;
    endfunction

    // The write with the given index. All of them are needed, while the MMCM is held in reset.
    function automatic register_write_t register_write(input clock_settings_t s, input logic [3:0] index);
        register_write_t result;
        logic [6:0] multiply;
        logic [2:0] fraction;
        logic [13:0] counter;
        logic [14:0] lock;
        logic [7:0] filter;
        logic fractional, odd;
        logic [3:0] odd_eighths;
        logic [5:0] half;
        multiply = s.multiply_eighths[9:3];
        fraction = s.multiply_eighths[2:0];
        fractional = fraction != 0;
        lock = lock_settings(multiply);
        filter = filter_settings(multiply);
        // A fractional counter splits its odd half and eighths between the two clock phases.
        odd = multiply[0];
        half = multiply[6:1];
        odd_eighths = {odd, fraction};
        case (index)
            4'd0: result = {7'h28, 16'h0000, 16'hffff};  // Power bits, required for all writes
            4'd1, 4'd2: begin                          // CLKOUT0, the serial clock
                counter = integer_counter(8'(s.serial_divide));
                result = index == 1 ? {7'h08, 16'h1000, 4'b0, counter[11:0]} :
                                    {7'h09, 16'h8000, 8'b0, counter[13:12], 6'b0};
            end
            4'd3, 4'd4: begin                          // CLKOUT1, the pixel clock
                counter = integer_counter(8'(s.serial_divide * 5));
                result = index == 3 ? {7'h0a, 16'h1000, 4'b0, counter[11:0]} :
                                    {7'h0b, 16'hfc00, 8'b0, counter[13:12], 6'b0};
            end
            4'd5: begin                                // Input divider
                counter = integer_counter(8'(s.reference_divide));
                result = {7'h16, 16'hc000, 2'b0, counter};
            end
            4'd6, 4'd7: begin                          // Feedback counter
                counter = integer_counter(8'(multiply));
                if (fractional)
                    counter[11:0] = {6'(half - 6'(odd_eighths <= 8)), 6'(half - 6'(odd_eighths <= 9))};
                result = index == 6 ? {7'h14, 16'h1000, 4'b0, counter[11:0]} :
                                      {7'h15, 16'h8000, 1'b0, fraction, fractional,
                                       fractional && odd_eighths <= 8, 2'b0, counter[13:12], 6'b0};
            end
            // The feedback counter's fractional falling edge shares a register with CLKOUT6.
            4'd8: result = {7'h13, 16'hc3ff, 2'b0, fractional ? {odd, fraction[2:1]} : 3'b0,
                          fractional && ((odd_eighths >= 2 && odd_eighths <= 9) ||
                                         (fraction == 1 && multiply == 2)), 10'b0};
            4'd9:  result = {7'h18, 16'hfc00, 6'b0, lock[9:0]};
            4'd10: result = {7'h19, 16'h8000, 1'b0, lock[14:10], 10'd1};
            4'd11: result = {7'h1a, 16'h8000, 1'b0, lock[14:10], 10'd1001};
            4'd12: result = {7'h4e, 16'h66ff, filter[7], 2'b0, filter[6:5], 2'b0, filter[4], 8'b0};
            default: result = {7'h4f, 16'h666f, filter[3], 2'b0, filter[2:1], 2'b0, filter[0], 8'b0};
        endcase
        return result;
    endfunction
endpackage
