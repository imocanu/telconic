# SPDX-License-Identifier: CERN-OHL-S-2.0
#
# Synthesize the project of a board; reports go to vivado/reports/<board>.
#
#   vivado -mode batch -source vivado/synth.tcl -tclargs <board>

source [file dirname [file normalize [info script]]]/board.tcl

open_project $xpr

# identify the build in the registers of a complete design
if {$bitstream} {
    set ids [list BUILD_DATE=[clock seconds]]
    if {![catch {exec git -C $root rev-parse --short=8 HEAD} hash]} {
        lappend ids GIT_HASH=32'h[string range $hash 0 7]
    }
    set_property generic [join [concat $generics $ids] " "] [get_filesets sources_1]
}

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
