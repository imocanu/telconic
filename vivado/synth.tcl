# SPDX-License-Identifier: CERN-OHL-S-2.0
#
# Synthesize the project of a board; reports go to vivado/reports/<board>.
#
#   vivado -mode batch -source vivado/synth.tcl -tclargs <board>

source [file dirname [file normalize [info script]]]/board.tcl

open_project $xpr

reset_run synth_1
launch_runs synth_1 -jobs 8
wait_on_run synth_1
if {[get_property PROGRESS [get_runs synth_1]] ne "100%"} {
    error "synthesis failed, see $prj_dir/$prj_name.runs/synth_1/runme.log"
}

open_run synth_1
file mkdir $rpt_dir
report_utilization -hierarchical -hierarchical_depth 4 -file $rpt_dir/utilization_hier.rpt
report_utilization    -file $rpt_dir/utilization.rpt
report_timing_summary -max_paths 10 -file $rpt_dir/timing.rpt
report_cdc            -file $rpt_dir/cdc.rpt
