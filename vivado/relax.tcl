# SPDX-License-Identifier: CERN-OHL-S-2.0
#
# Runs after the last optimization (set by bitstream.tcl): takes away the extra
# uncertainty of tighten.tcl, so that the reports show the real timing.

set_clock_uncertainty -setup 0 \
    [get_clocks -filter {NAME =~ gtwiz_userclk_*x_srcclk_out* || NAME == pcie_user_clk || NAME == clk_mmcm}]
