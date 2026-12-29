# SPDX-License-Identifier: CERN-OHL-S-2.0
#
# Place and route the synthesized project of a board and write its bitstream;
# reports go to vivado/reports/<board>. Run synth.tcl first.
#
#   vivado -mode batch -source vivado/bitstream.tcl -tclargs <board>
#
# Ends with an error if timing is not met.

source [file dirname [file normalize [info script]]]/board.tcl

if {!$bitstream} {
    error "$board_name has no complete design yet, only synthesis"
}

open_project $xpr
if {[get_property PROGRESS [get_runs synth_1]] ne "100%"} {
    error "no finished synthesis, run synth.tcl first"
}

# more placement and routing effort: the 25G MACs run at 402.8 MHz
set_property strategy Performance_ExplorePostRoutePhysOpt [get_runs impl_1]
# place and route for some margin, report the real timing
set hooks [file dirname [file normalize [info script]]]
set_property STEPS.PLACE_DESIGN.TCL.PRE $hooks/tighten.tcl [get_runs impl_1]
set_property STEPS.POST_ROUTE_PHYS_OPT_DESIGN.TCL.POST $hooks/relax.tcl [get_runs impl_1]
# .bin: for the configuration flash
set_property STEPS.WRITE_BITSTREAM.ARGS.BIN_FILE true [get_runs impl_1]
reset_run impl_1
launch_runs impl_1 -to_step write_bitstream -jobs 8
wait_on_run impl_1
if {[get_property PROGRESS [get_runs impl_1]] ne "100%"} {
    error "implementation failed, see $prj_dir/$prj_name.runs/impl_1/runme.log"
}

open_run impl_1
file mkdir $rpt_dir
report_utilization -hierarchical -hierarchical_depth 4 -file $rpt_dir/impl_utilization_hier.rpt
report_utilization    -file $rpt_dir/impl_utilization.rpt
report_timing_summary -max_paths 10 -file $rpt_dir/impl_timing.rpt
report_bus_skew       -file $rpt_dir/impl_bus_skew.rpt
report_cdc -details   -file $rpt_dir/impl_cdc.rpt
report_drc            -file $rpt_dir/impl_drc.rpt

set wns [get_property SLACK [get_timing_paths -setup]]
set whs [get_property SLACK [get_timing_paths -hold]]
puts "Bitstream: $prj_dir/$prj_name.runs/impl_1/$top.bit"
puts "Worst slack: setup $wns ns, hold $whs ns"
if {$wns < 0 || $whs < 0} {
    error "timing is not met, see $rpt_dir/impl_timing.rpt"
}
# clock crossings of multi-bit values, not part of the slack above
if {[string match *VIOLATED* [report_bus_skew -return_string]]} {
    error "bus skew is not met, see $rpt_dir/impl_bus_skew.rpt"
}
