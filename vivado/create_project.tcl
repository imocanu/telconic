# SPDX-License-Identifier: CERN-OHL-S-2.0
#
# Create the telconic Vivado project of a board (in vivado/projects/<board>).
#
#   vivado -mode batch -source vivado/create_project.tcl -tclargs <board>
#
# Stops if the project already exists; delete its directory to rebuild it.
# The sources are referenced in place (rtl/, boards/, constraints/), not copied.

source [file dirname [file normalize [info script]]]/board.tcl

if {[file exists $prj_dir]} {
    error "$prj_dir already exists; delete it to create the project again"
}

# create_project fails if two boards create this directory at the same time
file mkdir $here/projects
create_project $prj_name $prj_dir -part $part
if {$board_part ne ""} {
    set_property board_part $board_part [current_project]
}

add_files -norecurse $all_sources
set_property include_dirs [list $rtl/engine/roce] [get_filesets sources_1]
add_files -fileset constrs_1 -norecurse $constraints
apply_board_settings
apply_board_ip

update_compile_order -fileset sources_1
puts "Created $xpr for $board_name"
