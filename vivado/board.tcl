# SPDX-License-Identifier: CERN-OHL-S-2.0
#
# Select the board and load its settings. Sourced by the other scripts here;
# the board is their first -tclargs argument (default: vcu118). With "rdma" as
# the second one, the RoCE core is part of the design; that is a project of its
# own, <board>-rdma. Generate the core with hls/build.sh first.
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
#   ip_scripts   scripts that create the Vivado IP of the board
#   bitstream    1 for a complete design; 0 for one that is only synthesized
# synth_args, generics, ip_scripts and bitstream can be left out.
# It can use $board_dir (its own directory), $common (boards/common), $rtl,
# $cdc_constraints (clock crossing constraints of all modules) and read_f.

set here   [file dirname [file normalize [info script]]]
set root   [file dirname $here]
set rtl    $root/rtl
set common $root/boards/common

# Use every processor thread. Vivado's own default is 8; it allows at most 32,
# and 8 for synthesis. Runs started with launch_runs get the same setting.
if {![catch {exec nproc} threads]} {
    set_param general.maxThreads [expr {min($threads, 32)}]
    set_param synth.maxThreads   [expr {min($threads, 8)}]
}

set board [expr {[llength $argv] ? [lindex $argv 0] : "vcu118"}]
set rdma  [expr {[lindex $argv 1] eq "rdma"}]
set board_dir $root/boards/$board
if {![file exists $board_dir/board.tcl]} {
    error "unknown board: $board (no $board_dir/board.tcl)"
}
source $here/filelist.tcl

set cdc_constraints [lsort [glob $root/constraints/*.tcl]]
set synth_args {}
set generics   {}
set ip_scripts {}
set bitstream  0
source $board_dir/board.tcl

set variant  [expr {$rdma ? "$board-rdma" : $board}]
set prj_name telconic_$variant
set prj_dir  $here/projects/$variant
set xpr      $prj_dir/$prj_name.xpr
set rpt_dir  $here/reports/$variant

if {$rdma} {
    set core [glob -nocomplain $root/hls/build/$part/verilog/*.v]
    if {![llength $core]} {
        error "no RoCE core for $part, run: hls/build.sh $part"
    }
    set sources [concat $sources [read_f $rtl/engine/engine_hls.f] $core]
}

# all design sources of this board
set all_sources [lsort -unique [concat [read_f $rtl/telconic_pcie_us.f] $sources]]

# Settings that can change in board.tcl after the project was created.
proc apply_board_settings {} {
    global top generics synth_args constraints rdma
    set_property top $top [get_filesets sources_1]
    if {$rdma} {
        set_property verilog_define TELCONIC_ROCE_HLS=1 [get_filesets sources_1]
    }
    # Build date and hash are added by synth.tcl. Leave them in place when
    # nothing else changed, or a finished synthesis would become out of date.
    set old [lsearch -all -inline -not -regexp \
        [get_property generic [get_filesets sources_1]] {^(BUILD_DATE|GIT_HASH)=}]
    if {[join $old " "] ne [join $generics " "]} {
        # one line, single spaces: the property is a plain string
        set_property generic [join $generics " "] [get_filesets sources_1]
    }
    set_property -name {STEPS.SYNTH_DESIGN.ARGS.MORE OPTIONS} -value $synth_args \
        -objects [get_runs synth_1]
    # constraints use clocks created by earlier files
    reorder_files -fileset constrs_1 -front $constraints
}

# Create the IP of the board. ip_scripts.txt in the project keeps the names of
# the IP and the scripts they came from: if a script changed, the IP is made
# again. IP that you added to the project yourself is kept.
proc apply_board_ip {} {
    global ip_scripts prj_dir
    set stamp $prj_dir/ip_scripts.txt

    set text ""
    foreach f $ip_scripts {
        set fh [open $f]
        append text [read $fh]
        close $fh
    }

    set old_names {}
    set old_text  ""
    if {[file exists $stamp]} {
        set fh [open $stamp]
        gets $fh old_names
        set old_text [read $fh]
        close $fh
    }
    if {$text eq $old_text} return

    remove_ip $old_names
    file delete $stamp

    set before [get_ips -quiet]
    set failed 0
    foreach f $ip_scripts {
        puts "Creating IP with $f"
        if {[catch {uplevel #0 [list source $f]} msg]} {
            set failed 1
            break
        }
    }
    set names {}
    foreach ip [get_ips -quiet] {
        if {$ip ni $before} { lappend names [get_property NAME $ip] }
    }
    if {$failed} {
        # the next run starts from the beginning
        remove_ip $names
        error "creating the IP failed: $msg"
    }

    set fh [open $stamp w]
    puts $fh $names
    puts -nonewline $fh $text
    close $fh
}

proc remove_ip {names} {
    foreach name $names {
        set ip [get_ips -quiet $name]
        if {[llength $ip]} {
            puts "Removing IP $name"
            set xci [get_property IP_FILE $ip]
            remove_files [get_files $xci]
            file delete -force [file dirname $xci]
        }
    }
}
