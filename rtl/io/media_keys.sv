// The keyboard's volume keys as master volume controls, between the Pico
// link and the i8042 on the keyboard port. In scan set 2 the keys send
// E0 32 (Volume Up), E0 21 (Volume Down) and E0 23 (Mute), and E0 F0 xx when
// released. The filter holds an E0 or E0 F0 prefix until the next byte
// shows what follows. A volume key's sequence is taken out of the stream,
// so DOS programs that ignore E0 do not read it as B, C or D. Every other
// sequence reaches the i8042 unchanged and in order.
//
// Volume Up and Down pulse volume_up and volume_down, which step the
// mixer's master volume (sb_mixer.sv), and unmute. The keyboard's typematic
// repeat keeps stepping while the key is held. Mute toggles on each press and
// ignores the repeats. The CT1745 has no master mute, so audio_mixer silences
// its output instead.
//
// The filter follows the scan set of the keyboard: after a successful F0 n
// command with n = 1 or 3 it passes every byte, after F0 02 or a keyboard
// reset (FF) it filters again. A CPU reset clears a held prefix and returns
// to scan set 2. The mute survives it.
module media_keys (
    input  wire        clk, reset, kbd_reset,
    // From the Pico link.
    input  wire        in_valid,
    input  wire [7:0]  in_data,
    output wire        in_ready,
    // To the i8042.
    output wire        out_valid,
    output wire [7:0]  out_data,
    input  wire        out_ready,
    // Commands the i8042 sends to the keyboard.
    input  wire        tx_done, tx_failed,
    input  wire [7:0]  tx_data,
    output logic       volume_up, volume_down,
    output logic       mute, capture_key
);
    localparam logic [7:0] VOLUME_UP = 8'h32, VOLUME_DOWN = 8'h21, MUTE = 8'h23;

    // Bytes waiting for the i8042, oldest first.
    logic [7:0] queue [0:2];
    logic [1:0] queued;
    // Held prefix: E0, and E0 F0 when f0_held is set too.
    logic e0_held, f0_held;
    logic set2, scan_set_arg, mute_down;

    assign in_ready = queued == 0;
    assign out_valid = queued != 0;
    assign out_data = queue[0];

    wire accept = in_valid && in_ready;
    wire media = in_data == VOLUME_UP || in_data == VOLUME_DOWN || in_data == MUTE;

    // Observe Ctrl+Alt+F12 in set 2 without consuming the game's keystrokes.
    // The E0-prefixed right modifiers use the same codes as the left ones.
    logic ctrl_down, alt_down, key_break;
    always_ff @(posedge clk) begin
        capture_key <= 1'b0;
        if (reset || kbd_reset || !set2)
            {ctrl_down, alt_down, key_break} <= '0;
        else if (accept) begin
            key_break <= in_data == 8'hf0;
            case (in_data)
                8'h14: ctrl_down <= !key_break;
                8'h11: alt_down <= !key_break;
                8'h07: capture_key <= ctrl_down && alt_down && !key_break;
                default: ;
            endcase
        end
    end

    always_ff @(posedge clk) begin
        volume_up <= 1'b0;
        volume_down <= 1'b0;
        if (reset)
            mute <= 1'b0;
        if (reset || kbd_reset) begin
            queued <= '0;
            {e0_held, f0_held} <= '0;
            set2 <= 1'b1;
            scan_set_arg <= 1'b0;
            mute_down <= 1'b0;
        end else begin
            if (out_valid && out_ready) begin
                queue[0] <= queue[1];
                queue[1] <= queue[2];
                queued <= queued - 1'b1;
            end
            if (accept) begin
                if (!set2) begin
                    queue[0] <= in_data;
                    queued <= 2'd1;
                end else if (!e0_held) begin
                    if (in_data == 8'he0)
                        e0_held <= 1'b1;
                    else begin
                        queue[0] <= in_data;
                        queued <= 2'd1;
                    end
                end else if (!f0_held && in_data == 8'hf0) begin
                    f0_held <= 1'b1;
                end else if (media) begin
                    {e0_held, f0_held} <= '0;
                    if (!f0_held) begin
                        case (in_data)
                            VOLUME_UP: begin
                                mute <= 1'b0;
                                volume_up <= 1'b1;
                            end
                            VOLUME_DOWN: begin
                                mute <= 1'b0;
                                volume_down <= 1'b1;
                            end
                            default: begin
                                if (!mute_down) mute <= !mute;
                                mute_down <= 1'b1;
                            end
                        endcase
                    end else if (in_data == MUTE)
                        mute_down <= 1'b0;
                end else begin
                    {e0_held, f0_held} <= '0;
                    queue[0] <= 8'he0;
                    if (!f0_held) begin
                        queue[1] <= in_data;
                        queued <= 2'd2;
                    end else begin
                        queue[1] <= 8'hf0;
                        queue[2] <= in_data;
                        queued <= 2'd3;
                    end
                end
            end
            // A failed byte ends the command: the i8042 sends no argument.
            if (tx_done) begin
                scan_set_arg <= !tx_failed && !scan_set_arg && tx_data == 8'hf0;
                if (!tx_failed) begin
                    if (scan_set_arg && (tx_data == 8'h01 || tx_data == 8'h03)) begin
                        set2 <= 1'b0;
                        {e0_held, f0_held} <= '0;
                    end else if (scan_set_arg ? tx_data == 8'h02 : tx_data == 8'hff)
                        set2 <= 1'b1;
                end
            end
        end
    end
endmodule
