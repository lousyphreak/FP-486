# QMTECH XC7K325T core-board DDR3 pinout. Vector pins are listed from bit 0 up.
set_property PACKAGE_PIN AF5 [get_ports {ddr3_addr[0]}]
set_property PACKAGE_PIN AF2 [get_ports {ddr3_addr[1]}]
set_property PACKAGE_PIN AD6 [get_ports {ddr3_addr[2]}]
set_property PACKAGE_PIN AC6 [get_ports {ddr3_addr[3]}]
set_property PACKAGE_PIN AD4 [get_ports {ddr3_addr[4]}]
set_property PACKAGE_PIN AB6 [get_ports {ddr3_addr[5]}]
set_property PACKAGE_PIN AE2 [get_ports {ddr3_addr[6]}]
set_property PACKAGE_PIN Y5  [get_ports {ddr3_addr[7]}]
set_property PACKAGE_PIN AA4 [get_ports {ddr3_addr[8]}]
set_property PACKAGE_PIN AE6 [get_ports {ddr3_addr[9]}]
set_property PACKAGE_PIN AE3 [get_ports {ddr3_addr[10]}]
set_property PACKAGE_PIN AD5 [get_ports {ddr3_addr[11]}]
set_property PACKAGE_PIN AB4 [get_ports {ddr3_addr[12]}]
set_property PACKAGE_PIN Y6  [get_ports {ddr3_addr[13]}]

set_property PACKAGE_PIN AD3 [get_ports {ddr3_ba[0]}]
set_property PACKAGE_PIN AE1 [get_ports {ddr3_ba[1]}]
set_property PACKAGE_PIN AE5 [get_ports {ddr3_ba[2]}]

set_property PACKAGE_PIN W1  [get_ports {ddr3_dq[0]}]
set_property PACKAGE_PIN V2  [get_ports {ddr3_dq[1]}]
set_property PACKAGE_PIN Y1  [get_ports {ddr3_dq[2]}]
set_property PACKAGE_PIN Y3  [get_ports {ddr3_dq[3]}]
set_property PACKAGE_PIN AC2 [get_ports {ddr3_dq[4]}]
set_property PACKAGE_PIN Y2  [get_ports {ddr3_dq[5]}]
set_property PACKAGE_PIN AB2 [get_ports {ddr3_dq[6]}]
set_property PACKAGE_PIN AA3 [get_ports {ddr3_dq[7]}]
set_property PACKAGE_PIN U1  [get_ports {ddr3_dq[8]}]
set_property PACKAGE_PIN V4  [get_ports {ddr3_dq[9]}]
set_property PACKAGE_PIN U6  [get_ports {ddr3_dq[10]}]
set_property PACKAGE_PIN W3  [get_ports {ddr3_dq[11]}]
set_property PACKAGE_PIN V6  [get_ports {ddr3_dq[12]}]
set_property PACKAGE_PIN U2  [get_ports {ddr3_dq[13]}]
set_property PACKAGE_PIN U7  [get_ports {ddr3_dq[14]}]
set_property PACKAGE_PIN U5  [get_ports {ddr3_dq[15]}]

set_property PACKAGE_PIN V1  [get_ports {ddr3_dm[0]}]
set_property PACKAGE_PIN V3  [get_ports {ddr3_dm[1]}]

set_property PACKAGE_PIN AB1 [get_ports {ddr3_dqs_p[0]}]
set_property PACKAGE_PIN W6  [get_ports {ddr3_dqs_p[1]}]

set_property PACKAGE_PIN AC1 [get_ports {ddr3_dqs_n[0]}]
set_property PACKAGE_PIN W5  [get_ports {ddr3_dqs_n[1]}]

set_property PACKAGE_PIN AA5 [get_ports ddr3_ck_p]
set_property PACKAGE_PIN AB5 [get_ports ddr3_ck_n]
set_property PACKAGE_PIN W4  [get_ports ddr3_reset_n]
set_property PACKAGE_PIN AD1 [get_ports ddr3_cke]
set_property PACKAGE_PIN AC3 [get_ports ddr3_ras_n]
set_property PACKAGE_PIN AC4 [get_ports ddr3_cas_n]
set_property PACKAGE_PIN AF4 [get_ports ddr3_we_n]
set_property PACKAGE_PIN AF3 [get_ports ddr3_odt]

set_property -dict {IOSTANDARD SSTL15 SLEW FAST} [get_ports {
    ddr3_addr[*] ddr3_ba[*] ddr3_dq[*] ddr3_dm[*]
    ddr3_cke ddr3_ras_n ddr3_cas_n ddr3_we_n ddr3_odt
}]
set_property -dict {IOSTANDARD DIFF_SSTL15 SLEW FAST} [get_ports {
    ddr3_dqs_p[*] ddr3_dqs_n[*] ddr3_ck_p ddr3_ck_n
}]
set_property IOSTANDARD LVCMOS15 [get_ports ddr3_reset_n]
set_property INTERNAL_VREF 0.750 [get_iobanks 34]
