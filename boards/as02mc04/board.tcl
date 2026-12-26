# SPDX-License-Identifier: CERN-OHL-S-2.0
#
# Alibaba AS02MC04: Kintex UltraScale+, PCIe Gen3 x8 (256 bits, 250 MHz),
# 2 x SFP28 (25G). Read by vivado/board.tcl, which describes the settings.

set board_name  "Alibaba AS02MC04"
set part        xcku3p-ffvb676-1-e
# Vivado has no board files for this card
set board_part  ""

set top         telconic_as02mc04
set bitstream   1
set sources     [concat \
    [list $board_dir/telconic_as02mc04.sv $board_dir/telconic_as02mc04_core.sv] \
    [read_f $rtl/lib/eth/eth_mac_25g_us.f]]
set ip_scripts  [list $board_dir/ip/pcie4_uscale_plus_0.tcl $board_dir/ip/gty_25g.tcl]
set constraints [concat \
    [list $board_dir/constraints/fpga.xdc $board_dir/constraints/gpio.xdc \
          $board_dir/constraints/pcie.xdc $board_dir/constraints/sfp28.xdc] \
    $cdc_constraints]
