module pc_rtc #(
    parameter int WB_HZ = 100_000_000
) (
    input  wire        clk, reset, cyc, stb, we,
    input  wire [1:0]  sel,
    input  wire [15:0] wdata,
    output logic       ack,
    output logic [31:0] rdata,
    output wire        irq,
    input  wire        seed_valid,
    input  wire [63:0] seed_calendar,
    output wire        calendar_write, calendar_set,
    output wire [63:0] current_calendar
);
    localparam int PHASE_BITS = $clog2(WB_HZ);
    localparam logic [PHASE_BITS:0] PERIOD = (PHASE_BITS+1)'(WB_HZ);
    logic [PHASE_BITS-1:0] phase = '0;
    wire [PHASE_BITS:0] next_phase = {1'b0, phase} + (PHASE_BITS+1)'(32_768);
    wire phase_wrap = next_phase >= PERIOD;
    logic tick_32768 = 1'b0;

    logic [7:0] index_latch = '0;
    logic [6:0] status_a = 7'h26;
    logic [7:0] status_b = 8'h02;
    logic [2:0] events = '0; // Periodic, alarm, update-ended.
    logic [7:0] cmos_ram [0:127];
    initial begin
        for (int i = 0; i < 128; i++)
            cmos_ram[i] = '0;
    end

    // The AT uses the 32.768 kHz time base. Holding its divider in reset
    // makes the first calendar update come half a second after restarting it.
    logic [14:0] divider = '0;
    wire divider_running = status_a[6:4] == 3'b010;
    wire [14:0] next_divider = divider + 1'b1;
    wire [3:0] rate = status_a[3:0];
    wire [3:0] rate_bit = rate <= 2 ? rate + 4'd5 : rate - 4'd2;
    wire periodic_tick = divider_running && tick_32768 && rate != 0 &&
                         divider[rate_bit] && !next_divider[rate_bit];
    wire calendar_running = divider_running && !status_b[7];
    wire updating = calendar_running && (&divider[14:3]);
    wire second_tick = calendar_running && tick_32768 && (&divider);

    always_ff @(posedge clk) begin
        phase <= phase_wrap ? PHASE_BITS'(next_phase - PERIOD) : PHASE_BITS'(next_phase);
        tick_32768 <= phase_wrap;
        if (!divider_running)
            divider <= 15'h4000;
        else if (tick_32768)
            divider <= next_divider;
    end

    // Calendar state is initialized by FPGA configuration. CPU reset only
    // clears the interrupt enables and pending events.
    logic [6:0] seconds = 0, minutes = 0, hours = 0;
    logic [6:0] weekday = 7, day = 1, month = 1, year = 0, century = 20;
    logic [7:0] second_alarm = '0, minute_alarm = '0, hour_alarm = '0;
    wire binary = status_b[2];
    wire hour_24 = status_b[1];

    function automatic logic [7:0] encode(input logic [6:0] value, input logic binary_mode);
        return binary_mode ? {1'b0, value} : {4'(value / 7'd10), 4'(value % 7'd10)};
    endfunction

    function automatic logic [6:0] decode(input logic [7:0] value, input logic binary_mode);
        return binary_mode ? value[6:0] : 7'(value[7:4]) * 7'd10 + 7'(value[3:0]);
    endfunction

    wire [6:0] hour_12 = hours == 0 ? 7'd12 : hours > 12 ? hours - 7'd12 : hours;
    wire [7:0] shown_hour = encode(hour_24 ? hours : hour_12, binary) |
                            (!hour_24 && hours >= 12 ? 8'h80 : 8'h00);
    wire [7:0] shown_minute = encode(minutes, binary);
    wire [7:0] shown_second = encode(seconds, binary);
    wire leap_year = year[1:0] == 0 && (year != 0 || century[1:0] == 0);
    logic [6:0] month_days;
    always_comb begin
        case (month)
            2: month_days = leap_year ? 7'd29 : 7'd28;
            4, 6, 9, 11: month_days = 7'd30;
            default: month_days = 7'd31;
        endcase
    end

    wire access = cyc && stb && !reset;
    wire index_write = access && we && sel[0];
    wire [6:0] index = index_write ? wdata[6:0] : index_latch[6:0];
    wire data_write = access && we && sel[1];
    wire [7:0] value = wdata[15:8];
    wire [6:0] decoded = decode(value, binary);
    wire [6:0] decoded_hour = decode({1'b0, value[6:0]}, binary);
    assign calendar_set = status_b[7];
    assign calendar_write = data_write && (index inside {7'h00,7'h02,7'h04,7'h06,7'h07,7'h08,7'h09,7'h32} ||
                                            (index == 7'h0b && status_b[7] && !value[7]));
    assign current_calendar = {1'b0,century, 1'b0,year, 1'b0,month, 1'b0,day,
                               1'b0,weekday, 1'b0,hours, 1'b0,minutes, 1'b0,seconds};

    always_ff @(posedge clk) begin
        if (second_tick) begin
            seconds <= seconds == 59 ? 7'd0 : seconds + 1'b1;
            if (seconds == 59) begin
                minutes <= minutes == 59 ? 7'd0 : minutes + 1'b1;
                if (minutes == 59) begin
                    hours <= hours == 23 ? 7'd0 : hours + 1'b1;
                    if (hours == 23) begin
                        weekday <= weekday == 7 ? 7'd1 : weekday + 1'b1;
                        day <= day == month_days ? 7'd1 : day + 1'b1;
                        if (day == month_days) begin
                            month <= month == 12 ? 7'd1 : month + 1'b1;
                            if (month == 12) begin
                                year <= year == 99 ? 7'd0 : year + 1'b1;
                                if (year == 99)
                                    century <= century == 99 ? 7'd0 : century + 1'b1;
                            end
                        end
                    end
                end
            end
        end

        if (data_write) begin
            case (index)
                7'h00: seconds <= decoded;
                7'h01: second_alarm <= value;
                7'h02: minutes <= decoded;
                7'h03: minute_alarm <= value;
                7'h04: hours <= hour_24 ? decoded : (decoded_hour == 12 ? 7'd0 : decoded_hour) +
                                                    (value[7] ? 7'd12 : 7'd0);
                7'h05: hour_alarm <= value;
                7'h06: weekday <= decoded;
                7'h07: day <= decoded;
                7'h08: month <= decoded;
                7'h09: year <= decoded;
                7'h32: century <= decoded;
                7'h0a, 7'h0b, 7'h0c, 7'h0d: ;
                default: cmos_ram[index] <= value;
            endcase
        end
        if (seed_valid) begin
            seconds <= seed_calendar[6:0];
            minutes <= seed_calendar[14:8];
            hours <= seed_calendar[22:16];
            weekday <= seed_calendar[30:24];
            day <= seed_calendar[38:32];
            month <= seed_calendar[46:40];
            year <= seed_calendar[54:48];
            century <= seed_calendar[62:56];
        end
    end

    function automatic logic alarm_matches(input logic [7:0] alarm, current);
        return (&alarm[7:6]) || alarm == current;
    endfunction

    logic calendar_updated = 1'b0;
    wire alarm_tick = calendar_updated && alarm_matches(second_alarm, shown_second) &&
                      alarm_matches(minute_alarm, shown_minute) && alarm_matches(hour_alarm, shown_hour);
    wire clear_events = access && !we && sel[1] && index == 7'h0c;
    assign irq = |(events & status_b[6:4]);

    logic [7:0] read_byte;
    always_comb begin
        case (index)
            7'h00: read_byte = shown_second;
            7'h01: read_byte = second_alarm;
            7'h02: read_byte = shown_minute;
            7'h03: read_byte = minute_alarm;
            7'h04: read_byte = shown_hour;
            7'h05: read_byte = hour_alarm;
            7'h06: read_byte = encode(weekday, binary);
            7'h07: read_byte = encode(day, binary);
            7'h08: read_byte = encode(month, binary);
            7'h09: read_byte = encode(year, binary);
            7'h0a: read_byte = {updating, status_a};
            7'h0b: read_byte = status_b;
            7'h0c: read_byte = {irq, events, 4'b0};
            7'h0d: read_byte = 8'h80;
            7'h32: read_byte = encode(century, binary);
            default: read_byte = cmos_ram[index];
        endcase
    end

    always_ff @(posedge clk) begin
        ack <= access;
        if (access && !we)
            rdata <= {16'hffff, sel[1] ? read_byte : 8'hff, sel[0] ? index_latch : 8'hff};
        calendar_updated <= second_tick;

        if (reset) begin
            index_latch <= '0;
            status_b[6:3] <= '0;
            events <= '0;
        end else begin
            if (index_write)
                index_latch <= wdata[7:0];
            if (data_write && index == 7'h0a)
                status_a <= value[6:0];
            if (data_write && index == 7'h0b)
                status_b <= value & (value[7] ? 8'hef : 8'hff);
            events <= (clear_events ? 3'b0 : events) | {periodic_tick, alarm_tick, calendar_updated};
        end
    end
endmodule
