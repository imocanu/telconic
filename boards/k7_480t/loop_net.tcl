# SPDX-License-Identifier: CERN-OHL-S-2.0
#
# Clock crossings of telconic_loop_net: settings and statistics that do not change while they
# are used, and the reset. The network blocks in it have their own files in constraints/.

foreach inst [get_cells -hier -regexp -filter {(ORIG_REF_NAME =~ "telconic_loop_net(__\w+__\d+)?" ||
        REF_NAME =~ "telconic_loop_net(__\w+__\d+)?")}] {
    puts "Inserting timing constraints for telconic_loop_net instance $inst"
    foreach sync {rst_sync_1_reg_reg[0] cfg_sync_1_reg_reg[*] side[*].ip_sync_1_reg_reg[*]
            side[*].own_sync_1_reg_reg[*] side[*].stat_sync_1_reg_reg[*][*]} {
        set ffs [get_cells -quiet "$inst/$sync"]
        if {[llength $ffs] == 0} {
            puts "WARNING: no registers $sync in $inst"
            continue
        }
        set_false_path -to [get_pins -of_objects $ffs -filter {REF_PIN_NAME == D}]
    }
}
