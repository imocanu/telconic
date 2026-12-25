# SPDX-License-Identifier: CERN-OHL-S-2.0
#
# Select the board and load its settings. Sourced by create_project.tcl,
# update_project.tcl and synth.tcl; the board is their first -tclargs argument
# (default: vcu118).
#
# boards/<board>/board.tcl sets:
#   board_name   name for messages
#   part         FPGA part
#   board_part   Vivado board files, or "" if there are none
#   top          top module
#   sources      board sources, added to rtl/telconic_pcie_us.f
#   constraints  constraint files, in the order they are read
#   synth_args   extra synth_design options
#   generics     parameters of the top module, NAME=VALUE
# It can use $board_dir (its own directory), $common (boards/common) and $rtl.

set here   [file dirname [file normalize [info script]]]
set root   [file dirname $here]
set rtl    $root/rtl
set common $root/boards/common

set board [expr {[llength $argv] ? [lindex $argv 0] : "vcu118"}]
set board_dir $root/boards/$board
if {![file exists $board_dir/board.tcl]} {
    error "unknown board: $board (no $board_dir/board.tcl)"
}
source $board_dir/board.tcl

set prj_name telconic_$board
set prj_dir  $here/projects/$board
set xpr      $prj_dir/$prj_name.xpr
set rpt_dir  $here/reports/$board

source $here/filelist.tcl

# all design sources of this board
set all_sources [lsort -unique [concat [read_f $rtl/telconic_pcie_us.f] $sources]]

# Settings that can change in board.tcl after the project was created.
proc apply_board_settings {} {
    global top generics synth_args constraints
    set_property top $top [get_filesets sources_1]
    # one line, single spaces: the property is a plain string
    set_property generic [join $generics " "] [get_filesets sources_1]
    set_property -name {STEPS.SYNTH_DESIGN.ARGS.MORE OPTIONS} -value $synth_args \
        -objects [get_runs synth_1]
    # constraints use clocks created by earlier files
    reorder_files -fileset constrs_1 -front $constraints
}
