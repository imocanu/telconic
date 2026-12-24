# SPDX-License-Identifier: CERN-OHL-S-2.0
#
# Synthesize the project out of context; reports go to vivado/reports.
#
#   vivado -mode batch -source vivado/synth.tcl

set here [file dirname [file normalize [info script]]]
open_project $here/project/telconic.xpr

reset_run synth_1
launch_runs synth_1 -jobs 8
wait_on_run synth_1
if {[get_property PROGRESS [get_runs synth_1]] ne "100%"} {
    error "synthesis failed, see vivado/project/telconic.runs/synth_1/runme.log"
}

open_run synth_1
file mkdir $here/reports
report_utilization -hierarchical -hierarchical_depth 4 -file $here/reports/utilization_hier.rpt
report_utilization    -file $here/reports/utilization.rpt
report_timing_summary -max_paths 10 -file $here/reports/timing.rpt
report_cdc            -file $here/reports/cdc.rpt
