# SPDX-License-Identifier: CERN-OHL-S-2.0
#
# RDMA loop test on the K7-480T card, over JTAG.
#
#   vivado -mode batch -nolog -nojournal -source boards/k7_480t/loop_test.tcl \
#       [-tclargs [-load <file.bit>] [-tests <list>] [-seconds <n>] [-minutes <n>] [-seed <n>]]
#
# -load      load this bitstream first (into the FPGA only, not into the flash)
# -tests     which tests, for example basic,A2,A5 (default: all but A7)
# -seconds   length of each of the long runs of the basic test (default 10)
# -minutes   length of A7 (default 10)
# -seed      first seed of the random tests, to repeat a run
#
#   basic   WRITE, READ and SEND, alignment, all queues with lost packets, speed
#   A1      completion queues in host memory
#   A2      receive buffers and SENDs from host memory, with lost packets
#   A3      immediate data, messages without data
#   A4      memory regions
#   A5      dead connections: errors, then a new setup
#   A6      reset and new QP setup in the middle of traffic, 200 times each
#   A7      random requests, for a long time
#   B1      congestion control: marks, CNPs, each step of the rate, speed on the link
#   B2      packets out of order, sent twice and late
#   B3      slow host memory and a link that stops for some time
#   B5      Ethernet between the two ends: network blocks, other frames, a slow receiver,
#           flow control
#
# Ends with a table and PASS, or with an error. The registers are described in
# telconic_loop_core.sv and docs/RDMA.md. The tests A1 to A7 are in loop_tests_a.tcl,
# B1, B2, B3 and B5 in loop_tests_b.tcl.
# tb/loop does the steps of the basic test in simulation, tb/rdma has tests like the others.

set file ""
set seconds 10
set minutes 10
set seed0 1
set ids {basic A1 A2 A3 A4 A5 A6 A7 B1 B2 B3 B5}
set tests {basic A1 A2 A3 A4 A5 A6 B1 B2 B3 B5}
foreach {opt val} $argv {
    switch -- $opt {
        -load    { set file [file normalize $val] }
        -tests   { set tests [split $val ,] }
        -seconds { set seconds $val }
        -minutes { set minutes $val }
        -seed    { set seed0 $val }
        default  { error "unknown option: $opt" }
    }
}
foreach t $tests { if {$t ni $ids} { error "unknown test: $t (there are $ids)" } }
if {$file ne "" && ![file exists $file]} { error "no such file: $file" }

# --- card ------------------------------------------------------------------

open_hw_manager -quiet
connect_hw_server -quiet
set cable [get_hw_targets -quiet]
if {[llength $cable] != 1} { error "need exactly one JTAG cable, found: $cable" }
current_hw_target $cable
set_property PARAM.FREQUENCY 15000000 $cable
open_hw_target -quiet
set dev [get_hw_devices]
if {$dev ne "xc7k480t_0"} { error "need only an xc7k480t on the cable, found: $dev" }
current_hw_device $dev
if {$file ne ""} {
    puts "Loading $file"
    set_property PROGRAM.FILE $file $dev
    program_hw_devices $dev
}
refresh_hw_device -quiet $dev
set axi [get_hw_axis -quiet]
if {[llength $axi] != 1} { error "the loop test is not loaded, use -load" }
reset_hw_axi $axi

proc temperature {} {
    set s [lindex [get_hw_sysmons -of_objects $::dev] 0]
    refresh_hw_sysmon $s
    set t [get_property TEMPERATURE $s]
    # the card has only a passive heatsink
    if {$t > 90} { error "the FPGA is too hot: $t C" "" HOT }
    return $t
}

# --- 32-bit access -----------------------------------------------------------

proc wr {a args} {
    # the first word is on the right
    set d ""
    foreach w [lreverse $args] { append d [format %08x [expr {$w & 0xffffffff}]] }
    create_hw_axi_txn -quiet -force t $::axi -type write -address [format %08x $a] -len [llength $args] -data $d
    run_hw_axi -quiet [get_hw_axi_txns t]
}

proc rd {a {n 1}} {
    create_hw_axi_txn -quiet -force t $::axi -type read -address [format %08x $a] -len $n
    run_hw_axi -quiet [get_hw_axi_txns t]
    set d [get_property DATA [get_hw_axi_txns t]]
    set r {}
    for {set i [expr {8*$n - 8}]} {$i >= 0} {incr i -8} { lappend r [expr "0x[string range $d $i $i+7]"] }
    return $r
}

set TEST 0x02000000
set SRC  0x10000
set WDST 0x20000
set RDST 0x30000
array set OP {READ 0 WRITE 1 SEND 2 WRITE_IMM 3 SEND_IMM 4}

proc node {n a} { expr {($n << 24) + $a} }
proc mem  {n a} { expr {($n << 24) + 0x800000 + $a} }

set errors 0
proc fail {s} {
    puts "ERROR: $s"
    if {[incr ::errors] >= 10} { error "FAIL: too many errors" }
}
proc section {name body} {
    set e0 $::errors
    set t0 [clock milliseconds]
    uplevel 1 $body
    puts [format "%-4s %s (%.1f s, %s C)" [expr {$::errors == $e0 ? "ok" : "FAIL"}] $name \
        [expr {([clock milliseconds] - $t0) / 1000.0}] [temperature]]
}

proc pat_word {seed i} {
    set x [expr {($seed ^ $i) & 0xffffffff}]
    set x [expr {($x ^ ($x << 13)) & 0xffffffff}]
    set x [expr {$x ^ ($x >> 17)}]
    return [expr {($x ^ ($x << 5)) & 0xffffffff}]
}

# the pattern engine: cmd 1 fill, 2 compare
proc pattern {n cmd addr len seed} {
    set b [expr {$::TEST + 0x80 + 32*$n}]
    wr $b $addr $len $seed $cmd
    while {[rd [expr {$b + 12}]]} {}
}
proc fill {n addr len seed} { pattern $n 1 $addr $len $seed }
proc differ {n addr len seed} {
    pattern $n 2 $addr $len $seed
    return [rd [expr {$::TEST + 0x90 + 32*$n}]]
}
proc check {what n addr len seed {want 0}} {
    set v [differ $n $addr $len $seed]
    if {$v != $want} { fail "$what: $v rows of 64 bytes differ, expected $want" }
}

# --- RDMA ----------------------------------------------------------------------

proc ip_words {n} {
    set ip [expr {0x0a000001 + $n}]
    if {$::ipv == 4} { return [list $ip 0 0 0] }
    return [list $ip 0x55667788 0x11223344 0x20010db8]
}

# value, width pairs from the lowest bit up -> n words
proc pack {n args} {
    set x 0
    set at 0
    foreach {v w} $args { set x [expr {$x | (($v & ((1 << $w) - 1)) << $at)}]; incr at $w }
    set r {}
    for {set i 0} {$i < $n} {incr i} { lappend r [expr {($x >> (32*$i)) & 0xffffffff}] }
    return $r
}

# the structures of telconic_pkg.sv, last field first
proc qp_ctx {qp tx_psn rx_psn {state 3}} { pack 6 $state 32 $qp 24 $tx_psn 24 $rx_psn 24 }
proc sq_wqe {op qp laddr raddr len {imm 0}} { pack 7 $imm 32 $len 32 $raddr 64 $laddr 64 1 1 $qp 16 $op 5 }
proc rq_wqe {qp addr len} { pack 4 $len 32 $addr 64 $qp 16 }

proc set_ctx {n qp tx rx {state 3}} {
    wr [node $n 0x100] {*}[qp_ctx $qp $tx $rx $state]
    wr [node $n 0x118] 0
}
proc set_conn {n qp} {
    set ip 0
    foreach w [lreverse [ip_words [expr {1-$n}]]] { set ip [expr {($ip << 32) | $w}] }
    # local QP, remote QP, address, UDP port
    wr [node $n 0x140] {*}[pack 6 $qp 16 $qp 24 $ip 128 4791 16]
    wr [node $n 0x158] 0
}

# accesses outside of the memory since the last reset; both hosts
# (1: do not check, there may be old ones)
set bad_allowed 1
proc check_access {} {
    set v [rd [expr {$::TEST + 0x18}]]
    if {$v && !$::bad_allowed} { fail "accesses outside of the memory: [format %08x $v]" }
    set ::bad_allowed 0
}

# reset, then four connections; PSNs of one direction wrap around soon
proc start_up {version} {
    check_access
    set ::ipv $version
    wr [expr {$::TEST + 4}] 1
    wr [expr {$::TEST + 4}] 0
    after 10
    wr [expr {$::TEST + 0x08}] 0 0 0
    wr [expr {$::TEST + 0x64}] 0 0 0 0
    wr [expr {$::TEST + 0xc0}] 0 0 0 0 0 0 0 0 0
    foreach n {0 1} {
        wr [node $n 0x10] [expr {$version == 4 ? 1 : 2}]
        if {$version == 4} { wr [node $n 0x14] [lindex [ip_words $n] 0] } else { wr [node $n 0x30] {*}[ip_words $n] }
        for {set q 1} {$q <= 4} {incr q} {
            set tx [expr {$n ? 0x2000 : 0xfffff0}]
            set rx [expr {$n ? 0xfffff0 : 0x2000}]
            set_ctx $n $q $tx $rx
            set_conn $n $q
        }
    }
    after 10
}

proc cq_pop {what n {timeout 3000}} {
    set t0 [clock milliseconds]
    while {![rd [node $n 0x300]]} {
        if {[clock milliseconds] - $t0 > $timeout} { fail "$what: no completion"; return "" }
    }
    return [rd [node $n 0x304]]
}
# last 1, status 8, recv 1, error 1, QP 16, opcode 5
proc cq_qp  {e} { expr {($e >> 11) & 0xffff} }
proc cq_err {e} { expr {($e >> 10) & 1 ? ($e >> 1) & 0xff : 0} }
proc completion {what n qp} {
    set e [cq_pop $what $n]
    if {$e ne "" && ([cq_qp $e] != $qp || [cq_err $e])} { fail "$what: completion [format %08x $e]" }
}

proc post {n op qp laddr raddr len {imm 0}} {
    wr [node $n 0x200] {*}[sq_wqe $::OP($op) $qp $laddr $raddr $len $imm]
    wr [node $n 0x21c] 0
}
proc post_recv {n qp addr len} {
    wr [node $n 0x240] {*}[rq_wqe $qp $addr $len]
    wr [node $n 0x250] 0
}

# A ring of 1024 requests in the memory of host n; they use 'pieces' ranges in turn. Only
# the last one gives a completion.
proc ring {n qp op base len pieces} {
    set data {}
    for {set k 0} {$k < 1024} {incr k} {
        set o [expr {($k % $pieces) * $len}]
        set local  [expr {($op eq "READ" ? $::RDST : $::SRC) + $o}]
        set remote [expr {($op eq "READ" ? $::SRC : $::WDST) + $o}]
        lappend data [expr {$::OP($op) | (($k == 1023) << 8)}] 0 $local 0 $remote 0 $len 0
    }
    for {set k 0} {$k < 8192} {incr k 256} { wr [mem $n [expr {$base + 4*$k}]] {*}[lrange $data $k $k+255] }
    ring_regs $n $qp $base
}
proc ring_regs {n qp base} { wr [node $n [expr {0x1000 + 32*$qp}]] $base 0 [expr {(1 << 31) | 10}] }

# All four rings (WRITE and READ from both ends) for some time, in batches with new data.
# Returns the number of requests.
proc run_rings {what seconds seed0 {rounds 20}} {
    set rings {{0 1} {0 2} {1 3} {1 4}}
    set total 0
    set prod 0
    set seed $seed0
    set t0 [clock milliseconds]
    while {[clock milliseconds] - $t0 < 1000*$seconds} {
        incr seed 2
        foreach n {0 1} {
            fill $n $::SRC 16384 [expr {$seed + $n}]
            fill $n $::WDST 16384 1
            fill $n $::RDST 16384 1
        }
        for {set r 0} {$r < $rounds} {incr r} {
            set prod [expr {($prod + 1024) & 0xffff}]
            foreach x $rings { wr [node [lindex $x 0] [expr {0x100c + 32*[lindex $x 1]}]] $prod }
            foreach n {0 1} {
                set got {}
                foreach k {1 2} {
                    set e [cq_pop $what $n 20000]
                    if {$e eq ""} { return $total }
                    if {[cq_err $e]} { fail "$what: completion [format %08x $e]"; return $total }
                    lappend got [cq_qp $e]
                }
                if {[lsort $got] ne ($n ? "3 4" : "1 2")} { fail "$what: completions of QPs $got" }
            }
            incr total 4096
        }
        foreach n {0 1} {
            check "$what, WRITE to host $n" $n $::WDST 16384 [expr {$seed + 1 - $n}]
            check "$what, READ of host $n" $n $::RDST 16384 [expr {$seed + 1 - $n}]
        }
        temperature
    }
    foreach x $rings {
        lassign $x n qp
        set v [rd [node $n [expr {0x1010 + 32*$qp}]]]
        if {($v & 0xffff) != $prod} { fail "$what: queue of QP $qp: status [format %08x $v], expected $prod" }
    }
    foreach n {0 1} {
        set v [rd [node $n 0x80]]
        if {$v} { fail "$what: host $n: failed QPs [format %x $v]" }
    }
    return $total
}

proc start_rings {} {
    foreach n {0 1} qp {1 3} {
        ring $n $qp WRITE 0 4096 4
        ring $n [expr {$qp + 1}] READ 0x8000 4096 4
    }
}

# {packets beats dropped damaged cycles} of both directions
proc link_stat {i} { rd [expr {$::TEST + 0x20 + 32*$i}] 5 }
proc link_clear {} { wr [expr {$::TEST + 0x10}] 0 }

# --- tests ---------------------------------------------------------------------

proc test_basic {} {
    section "memory and pattern engine" {
        start_up 4
        foreach n {0 1} {
            if {[rd [node $n 0]] != 0x54434e01} { fail "RDMA block $n: wrong ID" }
            set d {}
            for {set i 0} {$i < 256} {incr i} { lappend d [pat_word 0xabcd $i] }
            wr [mem $n 0x3f000] {*}$d
            if {[rd [mem $n 0x3f000] 256] ne $d} { fail "memory of host $n" }
            if {[rd [mem $n 0x3f004]] != [pat_word 0xabcd 1]} { fail "order of the words" }
            check "pattern" $n 0x3f000 1024 0xabcd
            check "wrong seed" $n 0x3f000 1024 0xabce 16
            fill $n 0 0x40000 [expr {0x1000 + $n}]
            check "whole memory" $n 0 0x40000 [expr {0x1000 + $n}]
        }
    }

    foreach v {4 6} {
        section "IPv$v: WRITE, READ and SEND of 1 to 65535 bytes" {
            start_up $v
            set seed 100
            foreach len {1 64 1000 4096 4097 20000 65535} {
                foreach {op n qp} {WRITE 0 1  WRITE 1 1  READ 0 2  READ 1 2  SEND 0 3  SEND 1 3} {
                    set o [expr {1-$n}]
                    incr seed
                    fill [expr {$op eq "READ" ? $o : $n}] $::SRC $len $seed
                    set to [expr {$op eq "READ" ? $n : $o}]
                    fill $to $::WDST $len 1
                    if {$op eq "SEND"} { post_recv $o $qp $::WDST $len; after 1 }
                    if {$op eq "READ"} { post $n READ $qp $::WDST $::SRC $len } else { post $n $op $qp $::SRC $::WDST $len }
                    completion "$op of $len bytes" $n $qp
                    if {$op eq "SEND"} { completion "receiving $len bytes" $o $qp }
                    check "$op of $len bytes from host $n" $to $::WDST $len $seed
                }
            }
        }
    }

    section "WRITE with any alignment" {
        expr {srand(1)}
        for {set k 0} {$k < 60} {incr k} {
            set n [expr {$k % 2}]
            set so [expr {int(rand()*64)}]
            set do [expr {int(rand()*64)}]
            set len [expr {1 + int(rand()*150)}]
            set src {}
            for {set i 0} {$i < 64} {incr i} { lappend src [pat_word $k $i] }
            wr [mem $n $::SRC] {*}$src
            wr [mem [expr {1-$n}] $::WDST] {*}[lrepeat 64 0xeeeeeeee]
            post $n WRITE 1 [expr {$::SRC + $so}] [expr {$::WDST + $do}] $len
            completion "WRITE $so -> $do" $n 1
            set got [rd [mem [expr {1-$n}] $::WDST] 64]
            for {set b 0} {$b < 256} {incr b} {
                set want 0xee
                if {$b >= $do && $b < $do + $len} {
                    set i [expr {$so + $b - $do}]
                    set want [expr {([lindex $src [expr {$i/4}]] >> (8*($i%4))) & 255}]
                }
                if {(([lindex $got [expr {$b/4}]] >> (8*($b%4))) & 255) != $want} {
                    fail "WRITE $so -> $do, $len bytes: byte $b is wrong"
                    break
                }
            }
        }
    }

    foreach {v loss} {4 0  6 0  4 0.001  6 0.001  4 0.01  6 0.01} {
        set name "IPv$v, all queues"
        if {$loss} { append name ", [expr {100*$loss}]% lost and [expr {100*$loss}]% damaged" }
        section $name {
            start_up $v
            start_rings
            set p [expr {int(round(65536*$loss))}]
            wr [expr {$::TEST + 8}] [expr {$p << 16 | $p}] [expr {$p << 16 | $p}]
            link_clear
            set total [run_rings $name $::seconds [expr {$v*1000}] [expr {$loss ? 4 : 20}]]
            set pk 0; set dr 0; set da 0
            foreach i {0 1} {
                lassign [link_stat $i] a b c d
                incr pk $a; incr dr $c; incr da $d
            }
            if {$loss == 0 ? $dr + $da : !$dr || !$da} { fail "$dr packets lost, $da damaged" }
        }
        puts "       $total requests, [expr {$total/256}] MB, $pk packets, $dr lost, $da damaged"
    }

    section "speed of WRITEs in one direction" {
        start_up 4
        ring 0 1 WRITE 0 4096 4
        fill 0 $::SRC 16384 77
        link_clear
        wr [node 0 0x102c] 1024
        completion "speed" 0 1
        check "speed" 1 $::WDST 16384 77
        lassign [link_stat 0] pk beats dr da cycles
    }
    puts [format "       %.1f Gbit/s of data at %d MHz" [expr {1024*4096*8.0*$::mhz/$cycles/1000}] $::mhz]
}

foreach g {a b} { source [file join [file dirname [file normalize [info script]]] loop_tests_$g.tcl] }

# --- run -----------------------------------------------------------------------

set id [rd $TEST]
if {$id != 0x4b374c50} { error "wrong ID [format %08x $id]" }
set mhz [rd [expr {$TEST + 0x14}]]
puts "Loop test at $mhz MHz, built [clock format [rd [expr {$TEST + 0x1c}]] -format {%Y-%m-%d %H:%M}], commit [format %08x [rd [expr {$TEST + 0x60}]]], FPGA at [temperature] C"

set result {}
foreach t $tests {
    puts "\n--- $t"
    set errors 0
    set t0 [clock milliseconds]
    if {[catch { test_$t; check_access } msg opt]} {
        puts "ERROR: $msg"
        incr errors
        if {[dict get $opt -errorcode] eq "HOT"} {
            # stop the traffic
            wr [expr {$TEST + 4}] 1
            exit 1
        }
        # the next test starts with a reset
        reset_hw_axi -quiet $axi
        set bad_allowed 1
    }
    lappend result [format "%-6s %-5s %7.1f s" $t [expr {$errors ? "FAIL" : "ok"}] [expr {([clock milliseconds] - $t0) / 1000.0}]]
}
close_hw_target
disconnect_hw_server

puts "\n[join $result \n]"
if {[lsearch -glob $result "*FAIL*"] >= 0} { error "FAIL" }
puts "PASS"
