# SPDX-License-Identifier: CERN-OHL-S-2.0
#
# K7-480T card, YPCB-00338-1P1 (Inspur) / YZCA-00338-104 (Celestica): Kintex-7, no
# network port. RDMA loop test only, see telconic_k7_480t.sv; needs --rdma.
# Read by vivado/board.tcl, which describes the settings.

set board_name  "K7-480T (YPCB-00338 / YZCA-00338)"
set part        xc7k480tffg1156-2
set board_part  ""

if {!$rdma} { error "the K7-480T design is the RDMA loop test: use --rdma" }

set top         telconic_k7_480t
set bitstream   1
set sources     [glob $board_dir/*.sv]
set ip_scripts  [list $board_dir/jtag_axi_0.tcl]
set constraints [concat [list $board_dir/board.xdc $board_dir/loop_net.tcl] $cdc_constraints]
