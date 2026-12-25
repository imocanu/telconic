# SPDX-License-Identifier: CERN-OHL-S-2.0
#
# AMD VCU118: Virtex UltraScale+, PCIe Gen3 x16 (512 bits, 250 MHz), 2 x 25G.
# Read by vivado/board.tcl, which describes the settings.

set board_name  "AMD VCU118"
set part        xcvu9p-flga2104-2L-e
set board_part  xilinx.com:vcu118:part0:2.4

set top         telconic_ooc
set sources     [list $common/telconic_ooc.sv]
set constraints [list $board_dir/ptp_clock.tcl $common/ooc_clocks.tcl]
set synth_args  {-mode out_of_context}

set generics {
    FAMILY="virtexuplus"
    PORTS=2
    PCIE_DATA_W=512
    PTP_CLK_PER_NS_NUM=512
    PTP_CLK_PER_NS_DEN=165
}
