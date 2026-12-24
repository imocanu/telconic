# SPDX-License-Identifier: CERN-OHL-S-2.0
#
# Bring the source list of an existing project up to date with the .f lists:
# add new files, drop files that no longer exist. Nothing else is changed.
#
#   vivado -mode batch -source vivado/update_project.tcl

set here [file dirname [file normalize [info script]]]
set rtl  [file normalize $here/../rtl]

source $here/filelist.tcl

open_project $here/project/telconic.xpr

set have {}
set gone {}
foreach f [get_files -quiet -of_objects [get_filesets sources_1]] {
    set p [file normalize $f]
    if {[file exists $p]} {
        lappend have $p
    } elseif {[string first $rtl/ $p] == 0} {
        lappend gone $f
    }
}

set new {}
foreach p [lsort -unique [read_f $rtl/telconic_pcie_us.f]] {
    if {$p ni $have} {
        lappend new $p
    }
}

foreach f $gone { puts "Removing $f" }
foreach f $new  { puts "Adding $f" }

if {[llength $gone]} { remove_files $gone }
if {[llength $new]}  { add_files -norecurse $new }
if {[llength $gone] || [llength $new]} {
    update_compile_order -fileset sources_1
}

puts "Project sources up to date: [llength $new] added, [llength $gone] removed"
close_project
