# SPDX-License-Identifier: CERN-OHL-S-2.0
#
# Clock crossings of telconic_net_shim. The FIFOs in it have their own file.

foreach inst [get_cells -hier -regexp -filter {(ORIG_REF_NAME =~ "telconic_net_shim(__\w+__\d+)?" ||
        REF_NAME =~ "telconic_net_shim(__\w+__\d+)?")}] {
    puts "Inserting timing constraints for telconic_net_shim instance $inst"

    # configuration (quasi-static) into the MAC RX clock, PFC request into the
    # MAC TX clock (at most one bit changes at a time)
    foreach sync {rx_cfg_sync_1_reg_reg pfc_sync_1_reg_reg} {
        set ffs     [get_cells "$inst/${sync}*"]
        set dst_clk [get_clocks -of_objects $ffs]
        set srcs    [all_fanin -flat -startpoints_only [get_pins -of_objects $ffs -filter {REF_PIN_NAME == D}]]

        foreach src_clk [get_clocks -of_objects $srcs] {
            if {$src_clk in $dst_clk} continue
            set_max_delay -datapath_only -from $src_clk -to $ffs [get_property PERIOD $src_clk]
        }
    }
}
