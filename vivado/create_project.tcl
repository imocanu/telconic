# SPDX-License-Identifier: CERN-OHL-S-2.0
#
# Create the telconic Vivado project for VCU118 (in vivado/project).
#
#   vivado -mode batch -source vivado/create_project.tcl
#
# Stops if the project already exists; delete vivado/project to rebuild it.
# The sources are referenced in place (rtl/), not copied.

set here    [file dirname [file normalize [info script]]]
set rtl     [file normalize $here/../rtl]
set top     telconic_vcu118_ooc
set prj_dir $here/project

if {[file exists $prj_dir]} {
    error "$prj_dir already exists; delete it to create the project again"
}

# expand .f file lists (paths are relative to each list's directory)
proc read_f {f} {
    set out {}
    set fh [open $f]
    set items [split [read $fh]]
    close $fh
    foreach i $items {
        if {$i eq ""} continue
        set p [file normalize [file join [file dirname $f] $i]]
        if {[file extension $p] eq ".f"} {
            lappend out {*}[read_f $p]
        } else {
            lappend out $p
        }
    }
    return $out
}

create_project telconic $prj_dir -part xcvu9p-flga2104-2L-e
set_property board_part xilinx.com:vcu118:part0:2.4 [current_project]

add_files -norecurse [lsort -unique [read_f $rtl/telconic_pcie_us.f]]
add_files -norecurse $here/$top.sv
set_property include_dirs $rtl/engine/roce [get_filesets sources_1]
set_property top $top [get_filesets sources_1]

add_files -fileset constrs_1 -norecurse $here/$top.tcl

# the wrapper has far more ports than the FPGA has pins
set_property -name {STEPS.SYNTH_DESIGN.ARGS.MORE OPTIONS} -value {-mode out_of_context} \
    -objects [get_runs synth_1]

update_compile_order -fileset sources_1
puts "Created [get_property DIRECTORY [current_project]]/telconic.xpr"
