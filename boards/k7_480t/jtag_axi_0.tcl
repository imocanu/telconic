# SPDX-License-Identifier: CERN-OHL-S-2.0
#
# JTAG to AXI4 master: how Vivado reaches the loop test.

create_ip -name jtag_axi -vendor xilinx.com -library ip -module_name jtag_axi_0
set_property -dict {
    CONFIG.PROTOCOL 0
    CONFIG.M_AXI_DATA_WIDTH 32
    CONFIG.M_AXI_ADDR_WIDTH 32
    CONFIG.M_AXI_ID_WIDTH 1
} [get_ips jtag_axi_0]
