# SPDX-License-Identifier: CERN-OHL-S-2.0
#
# Read a .f file list, including nested lists. Paths are relative to the
# directory of each list. Used by create_project.tcl and update_project.tcl.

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
