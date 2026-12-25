# SPDX-License-Identifier: CERN-OHL-S-2.0
#
# PTP_CLK_PER_NS = 512/165 -> 322.265625 MHz
create_clock -name ptp_clk -period 3.103 [get_ports ptp_clk]
