# SPDX-License-Identifier: CERN-OHL-S-2.0
#
# Bring an existing project up to date with the .f lists and board.tcl: add new
# files, drop files that no longer exist or that the board no longer uses, set
# the top module, parameters and synthesis options, create changed IP. Files
# from outside the repository that you added yourself are kept.
#
#   vivado -mode batch -source vivado/update_project.tcl -tclargs <board>

source [file dirname [file normalize [info script]]]/board.tcl

open_project $xpr

set added   0
set removed 0
foreach {fileset wanted} [list sources_1 $all_sources constrs_1 $constraints] {
    set have {}
    set gone {}
    foreach f [get_files -quiet -of_objects [get_filesets $fileset]] {
        set p [file normalize $f]
        set in_repo 0
        foreach d {rtl boards constraints hls} {
            if {[string first $root/$d/ $p] == 0} { set in_repo 1 }
        }
        if {$p in $wanted} {
            lappend have $p
        } elseif {$in_repo && ([file extension $p] ne ".svh" || ![file exists $p])} {
            # includes (.svh) are found by Vivado, not listed
            lappend gone $f
        }
    }

    set new {}
    foreach p $wanted {
        if {$p ni $have} {
            lappend new $p
        }
    }

    foreach f $gone { puts "Removing $f" }
    foreach f $new  { puts "Adding $f" }

    if {[llength $gone]} { remove_files -fileset $fileset $gone }
    if {[llength $new]}  { add_files -fileset $fileset -norecurse $new }
    incr added   [llength $new]
    incr removed [llength $gone]
}

apply_board_settings
apply_board_ip
if {$added || $removed} {
    update_compile_order -fileset sources_1
}

puts "Project sources up to date: $added added, $removed removed"
close_project
