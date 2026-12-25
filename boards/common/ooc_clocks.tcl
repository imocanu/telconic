# SPDX-License-Identifier: CERN-OHL-S-2.0
#
# Clocks for out-of-context synthesis of telconic_ooc, shared by all boards.
# The PTP clock differs per board: boards/<board>/ptp_clock.tcl creates it and
# must be read before this file.

create_clock -name pcie_clk       -period 4.000 [get_ports pcie_clk]
create_clock -name ptp_sample_clk -period 8.000 [get_ports ptp_sample_clk]

# 25G MAC, 64 bits at 390.625 MHz
set clks {pcie_clk ptp_clk ptp_sample_clk}
for {set p 0} {$p < 2} {incr p} {
    foreach d {tx rx} {
        create_clock -name mac_${d}_clk_$p -period 2.560 [get_ports "mac_${d}_clk\[$p\]"]
        lappend clks mac_${d}_clk_$p
    }
}

# All clocks are unrelated. Bound every crossing by the source clock period
# (keeps Gray-coded FIFO pointers valid). This is a blanket constraint for size
# and timing estimates; a board build needs per-module CDC constraints and
# a report_cdc review.
foreach a $clks {
    foreach b $clks {
        if {$a ne $b} {
            set_max_delay -quiet -datapath_only -from [get_clocks $a] -to [get_clocks $b] \
                [get_property PERIOD [get_clocks $a]]
        }
    }
}
