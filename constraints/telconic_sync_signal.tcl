# SPDX-License-Identifier: CERN-OHL-S-2.0
# telconic: derived from taxi/src/sync/syn/vivado/taxi_sync_signal.tcl (renamed). Original notices kept below.
#
# Copyright (c) 2020-2025 FPGA Ninja, LLC
#
# Authors:
# - Alex Forencich
#

# signal synchronizer timing constraints

foreach inst [get_cells -hier -filter {(ORIG_REF_NAME == telconic_sync_signal || REF_NAME == telconic_sync_signal)}] {
    puts "Inserting timing constraints for telconic_sync_signal instance $inst"

    set_false_path -to [get_cells -hier "sync_reg_reg[0][*]" -filter "PARENT == $inst"]
}
