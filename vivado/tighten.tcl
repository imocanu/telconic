# SPDX-License-Identifier: CERN-OHL-S-2.0
#
# Runs before placement (set by bitstream.tcl). Vivado stops improving a path when it
# just meets timing. With 0.1 ns of extra uncertainty on the busiest clocks it goes on
# until there is some margin. relax.tcl takes this away before the results are reported.

set clks [get_clocks -quiet -filter {NAME =~ gtwiz_userclk_*x_srcclk_out* || NAME == pcie_user_clk || NAME == clk_mmcm}]
if {[llength $clks] == 0} {
    error "tighten.tcl: no clocks found"
}
puts "tighten.tcl: 0.1 ns extra for $clks"
set_clock_uncertainty -setup 0.1 $clks
