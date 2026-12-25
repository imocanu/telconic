# SPDX-License-Identifier: CERN-OHL-S-2.0
#
# PTP_CLK_PER_NS = 32/5 -> 156.25 MHz, the SFP28 transceiver reference clock
create_clock -name ptp_clk -period 6.400 [get_ports ptp_clk]
