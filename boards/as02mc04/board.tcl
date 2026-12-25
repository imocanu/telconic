# SPDX-License-Identifier: CERN-OHL-S-2.0
#
# Alibaba AS02MC04: Kintex UltraScale+, PCIe Gen3 x8 (256 bits, 250 MHz),
# 2 x SFP28 (25G). Read by vivado/board.tcl, which describes the settings.

set board_name  "Alibaba AS02MC04"
set part        xcku3p-ffvb676-1-e
# Vivado has no board files for this card
set board_part  ""

set top         telconic_ooc
set sources     [list $common/telconic_ooc.sv]
set constraints [list $board_dir/ptp_clock.tcl $common/ooc_clocks.tcl]
set synth_args  {-mode out_of_context}

set generics {
    FAMILY="kintexuplus"
    PORTS=2
    PCIE_DATA_W=256
    PTP_CLK_PER_NS_NUM=32
    PTP_CLK_PER_NS_DEN=5
}
