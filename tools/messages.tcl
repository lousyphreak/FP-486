# Synthesis warnings that are expected, lowered to INFO so that the log
# shows only warnings that need attention. Every rule is scoped by message
# ID or text to the code it covers, so a new warning elsewhere stays one.

# Vendored code is kept as published. Its unused ports, constant outputs
# and trimmed registers come from features this design does not use. The
# rules match the source path in the message, or the module name where
# Vivado reports none.
foreach source {
    rtl/cpu/picorv32.v
    {module picorv32}
    rtl/audio/opl3/
    rtl/video/hdmi/
    {design packet_picker}
    UberDDR3/rtl/
    {design ddr3_controller}
    /data/ip/xpm/
} {
    set_msg_config -severity WARNING -string [list $source] -new_severity INFO
}

# The 486 pins IGNNE# and FLUSH# are held inactive on purpose.
foreach port {cpu_ignne_n cpu_flush_n} {
    set_msg_config -id {Synth 8-3917} -string [list "design qmtech_486 has port $port driven by constant"] -new_severity INFO
}
# The snoop state machine's default branch becomes an unreachable one-hot
# state, which synthesis then removes.
set_msg_config -id {Synth 8-3332} -string {FSM_onehot_snoop_state_reg} -new_severity INFO

# Interfaces kept as wide as the chips they model, whose top bits the
# model does not need: the LA32's 16-bit PCM ROM data and the MT-32 reverb
# chip's control byte and sample inputs.
foreach port {
    {Port pcm_data[15] in module la32 }
    {Port ctrl_data[4] in module mt32_reverb }
    {Port ctrl_data[5] in module mt32_reverb }
    {Port ctrl_data[6] in module mt32_reverb }
    {Port ctrl_data[7] in module mt32_reverb }
    {Port input4[0] in module mt32_reverb }
    {Port input20[0] in module mt32_reverb }
} {
    set_msg_config -id {Synth 8-7129} -string [list $port] -new_severity INFO
}
# Byte-written memories deeper than 4K entries: each block RAM holds a single
# byte lane, so one write enable per RAM is all they need.
foreach ram {(rom_reg) (sound/reverb/rom_reg) (fw_ram_reg) (buf_even_reg) (buf_odd_reg)} {
    set_msg_config -id {Synth 8-6841} -string [list "Block RAM $ram"] -new_severity INFO
}
# Leftovers of DSP inference: the GP interpolation coefficient register is
# absorbed into its DSP, and the resampler's product bits below its shift
# are dropped.
set_msg_config -id {Synth 8-6014} -string {rtl/audio/sc55/gp.sv:536]} -new_severity INFO
set_msg_config -id {Synth 8-3332} -string {(delta_product_reg) is unused and will be removed from module sb_resampler} -new_severity INFO
# The ViRGE's pipelines pass whole span, pass and command structs from stage
# to stage, and its divider and multiplier stages share one width. Synthesis
# drops the fields and the always-zero bits that no later stage reads.
foreach id {{Synth 8-6014} {Synth 8-3936}} {
    set_msg_config -id $id -string {rtl/video/virge/} -new_severity INFO
}
# After mapping the texture unit's U and V products into DSPs, synthesis
# drops one bit of their delay line in two stages; the bit-exact texture
# tests check the result.
foreach reg {p_u_reg[1][8] p_u_reg[2][8] p_v_reg[1][8] p_v_reg[2][8]} {
    set_msg_config -id {Synth 8-3332} -string [list "s3d_unit/tex/$reg)"] -new_severity INFO
}
# The 486 pin multicycle paths reach every register, the cache data RAMs
# included, so physical optimization leaves those RAMs' registers alone.
set_msg_config -id {Physopt 32-558} -string {ram/generate_ram.cached.cache/} -new_severity INFO
