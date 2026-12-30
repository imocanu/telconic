# SPDX-License-Identifier: CERN-OHL-S-2.0
#
# Tests A1 to A7 of the loop test on the K7-480T card, see loop_test.tcl.
#
# Memory of each host: 0x00000 queues, SRC data to send, WDST data from the other side,
# RDST data of READs; 64 KB each.

# --- registers -------------------------------------------------------------------

proc counter {n k} { rd [node $n [expr {0x800 + 4*$k}]] }

# attempts, timeouts of the first three and of the later ones in units of 256 cycles
proc retry {attempts first later} {
    foreach n {0 1} { wr [node $n 0x58] [expr {$later << 16 | $first << 4 | $attempts}] }
}

# probabilities for both directions
proc loss {drop damage} {
    set v [expr {int(round(65535*$damage)) << 16 | int(round(65535*$drop))}]
    wr [expr {$::TEST + 8}] $v $v
}

proc wait_for {what timeout cond} {
    set t0 [clock milliseconds]
    while {![uplevel 1 [list expr $cond]]} {
        if {[clock milliseconds] - $t0 > $timeout} { fail "$what: timeout"; return 0 }
    }
    return 1
}

proc expect {what got want} { if {$got != $want} { fail "$what: $got, expected $want" } }

# work queues: t 0 requests, 1 receive buffers
proc wq {t qp a} { expr {0x1000 + 0x200*$t + 32*$qp + $a} }
proc wq_setup {n t qp base log2} { wr [node $n [wq $t $qp 0]] $base 0 [expr {1 << 31 | $log2}] }
proc wq_db    {n t qp prod} { wr [node $n [wq $t $qp 12]] [expr {$prod & 0xffff}] }
proc wq_stat  {n t qp} { rd [node $n [wq $t $qp 16]] }
proc wq_stop {n t qp} {
    wr [node $n [wq $t $qp 8]] 0
    wait_for "stopping queue $t.$qp of host $n" 2000 {!([wq_stat $n $t $qp] >> 30 & 1)}
}
# [31] error, [30] busy, [29] enabled, [15:0] entries
proc check_wq {what n t qp done {err 0} {en 1}} {
    if {![wait_for "$what: busy" 2000 {!([set v [wq_stat $n $t $qp]] >> 30 & 1)}]} return
    if {$v != ($err << 31 | $en << 29 | $done)} { fail "$what: STATUS [format %08x $v], expected $done entries" }
}

# completion queues in host memory
proc cq_setup {n q base log2} { wr [node $n [expr {0xc00 + 32*$q}]] $base 0 [expr {1 << 31 | $log2}] }
proc cq_db    {n q cons {arm 0}} { wr [node $n [expr {0xc0c + 32*$q}]] [expr {$arm << 31 | $cons & 0xffff}] }
proc cq_stat  {n q} { rd [node $n [expr {0xc10 + 32*$q}]] }
proc cq_map   {n qp own received} { wr [node $n 0x310] [expr {$received << 12 | $own << 8 | $qp}] }
# [31] overflow, [30] armed, [29] busy, [28] enabled, [15:0] entries
proc check_cq {what n q done {ovf 0} {armed 0} {en 1}} {
    if {![wait_for "$what: busy" 2000 {!([set v [cq_stat $n $q]] >> 29 & 1)}]} return
    if {$v != ($ovf << 31 | $armed << 30 | $en << 28 | $done)} { fail "$what: STATUS [format %08x $v], expected $done entries" }
}

proc set_mr {n i va len dma write read} {
    set a [node $n [expr {0xa00 + 32*$i}]]
    wr [expr {$a + 0x18}] 0
    wr $a $va [expr {$va >> 32}] $len 0 $dma 0 [expr {$read << 2 | $write << 1 | 1}]
}

# --- memory ------------------------------------------------------------------------

proc put {n a words} {
    for {set k 0} {$k < [llength $words]} {incr k 256} {
        wr [mem $n [expr {$a + 4*$k}]] {*}[lrange $words $k [expr {$k + 255}]]
    }
}
proc get {n a count} {
    set d {}
    for {set k 0} {$k < $count} {incr k 256} {
        lappend d {*}[rd [mem $n [expr {$a + 4*$k}]] [expr {min(256, $count - $k)}]]
    }
    return $d
}
proc clear {n a bytes} { put $n $a [lrepeat [expr {$bytes/4}] 0] }

# 64 KB as the pattern engine writes them
array set pat_cache {}
proc pat_area {seed} {
    if {![info exists ::pat_cache($seed)]} {
        if {[array size ::pat_cache] > 8} { array unset ::pat_cache }
        set w {}
        for {set i 0} {$i < 16384} {incr i} { lappend w [pat_word $seed $i] }
        set ::pat_cache($seed) [binary format i* $w]
    }
    return $::pat_cache($seed)
}

# The area at base (filled with seed 1 before) has these bytes at offset off, and nothing
# else in 'room' bytes from there and 64 bytes on both sides has changed.
proc check_bytes {what n base off data {room 0}} {
    set a [expr {max(0, $off - 64) & ~3}]
    set e [expr {min(65536, ($off + max($room, [string length $data]) + 67) & ~3)}]
    set got [binary format i* [get $n [expr {$base + $a}] [expr {($e - $a)/4}]]]
    set want [string range [pat_area 1] $a [expr {$e - 1}]]
    if {$data ne ""} {
        set want [string replace $want [expr {$off - $a}] [expr {$off - $a + [string length $data] - 1}] $data]
    }
    differ_bytes $what $got $want [expr {$base + $a}]
}
proc differ_bytes {what got want at} {
    if {$got eq $want} return
    for {set i 0} {[string index $got $i] eq [string index $want $i]} {incr i} {}
    binary scan [string range $got $i $i+3] H* g
    binary scan [string range $want $i $i+3] H* w
    fail "$what: wrong data at [format 0x%05x [expr {$at + $i}]]: $g, expected $w"
}

# --- requests ------------------------------------------------------------------------

proc sq_entry {op laddr raddr len {signal 1} {imm 0}} {
    list [expr {$::OP($op) | $signal << 8}] $imm [expr {$laddr & 0xffffffff}] [expr {$laddr >> 32}] \
        [expr {$raddr & 0xffffffff}] [expr {$raddr >> 32}] $len 0
}
proc rq_entry {addr len} { list $addr 0 $len 0 }

# next completion of queue 0 -> 1 if it is as expected
proc expect_cq {what n qp {status 0} {recv 0} {timeout 3000}} {
    set e [cq_pop $what $n $timeout]
    if {$e eq ""} { return 0 }
    if {[cq_qp $e] == $qp && ($e >> 1 & 0xff) == $status && ($e >> 10 & 1) == ($status != 0) && ($e >> 9 & 1) == $recv} { return 1 }
    fail "$what: completion [format %08x $e]: QP [cq_qp $e], status [expr {$e >> 1 & 0xff}], received [expr {$e >> 9 & 1}], expected QP $qp, status $status"
    return 0
}
proc expect_recv {what n qp len {imm 0} {status 0}} {
    if {![expect_cq $what $n $qp $status 1]} return
    lassign [rd [node $n 0x308] 2] l i
    if {$l != $len || $i != $imm} { fail "$what: received $l bytes, immediate [format %08x $i], expected $len, [format %08x $imm]" }
}
proc expect_quiet {what} {
    after 2
    foreach n {0 1} { expect "$what: completions left on host $n" [rd [node $n 0x300]] 0 }
}

# one request of each kind on a QP that must work, with data check
proc works {what qp {hosts {0 1}}} {
    foreach n $hosts {
        set o [expr {1 - $n}]
        fill $n $::SRC 9000 [expr {100 + $n}]
        fill $o $::SRC 9000 [expr {200 + $n}]
        fill $o $::WDST 32768 1
        fill $n $::RDST 32768 1
        post $n WRITE $qp $::SRC $::WDST 9000
        expect_cq "$what: WRITE" $n $qp
        post $n READ $qp $::RDST $::SRC 9000
        expect_cq "$what: READ" $n $qp
        post_recv $o $qp [expr {$::WDST + 16384}] 9000
        post $n SEND $qp $::SRC 0 9000
        expect_recv "$what: receive" $o $qp 9000
        expect_cq "$what: SEND" $n $qp
        check "$what: WRITE data" $o $::WDST 9000 [expr {100 + $n}]
        check "$what: SEND data" $o [expr {$::WDST + 16384}] 9000 [expr {100 + $n}]
        check "$what: READ data" $n $::RDST 9000 [expr {200 + $n}]
    }
    expect_quiet $what
}

# new setup of a QP on both sides
proc renew {qp} {
    set a [expr {int(rand()*0x1000000)}]
    set b [expr {int(rand()*0x1000000)}]
    set_ctx 0 $qp $a $b
    set_ctx 1 $qp $b $a
    foreach n {0 1} { set_conn $n $qp }
    after 1
}

# --- A1: completion queues in host memory ----------------------------------------------

# entries k0 to k0+count-1 of a ring with 'size' entries: finished requests of one QP
proc check_entries {what n base size k0 count qp} {
    set d [get $n $base [expr {4*$size}]]
    for {set k $k0} {$k < $k0 + $count} {incr k} {
        lassign [lrange $d [expr {4*($k % $size)}] [expr {4*($k % $size) + 3}]] e len imm idx
        set want [expr {(($k / $size) % 2 ? 0 : 1) << 31 | ($k & 0xffff)}]
        if {$idx != $want || [cq_qp $e] != $qp || ($e & 0x7ff) != 1} {
            fail "$what: entry $k: [format "%08x, number %08x, expected %08x" $e $idx $want]"
            return
        }
    }
}

proc test_A1 {} {
    section "full queue: loses entries, the other queue continues" {
        start_up 4
        fill 0 0 0x10000 1
        foreach q {1 2} base {0x8000 0x9000} log2 {2 4} {
            clear 0 $base [expr {16 << $log2}]
            cq_setup 0 $q $base $log2
            cq_map 0 $q $q $q
        }
        foreach qp {1 2} { for {set j 0} {$j < 7} {incr j} { post 0 WRITE $qp $::SRC $::WDST 64 } }
        after 5
        check_cq "other queue" 0 2 7
        check_entries "other queue" 0 0x9000 16 0 7 2
        check_cq "full queue" 0 1 4 1
        check_entries "full queue" 0 0x8000 4 0 4 1
        expect "lost completions" [counter 0 24] 3
        # reading does not help, an entry is missing
        cq_db 0 1 4
        post 0 WRITE 1 $::SRC $::WDST 64
        after 5
        check_cq "after an overflow" 0 1 4 1
        # not enabled
        wr [node 0 0xc28] 0
        check_cq "stopped" 0 1 0 0 0 0
        post 0 WRITE 1 $::SRC $::WDST 64
        after 5
        check_cq "not enabled" 0 1 0 1 0 0
        expect "lost completions" [counter 0 24] 5
        expect_quiet "queue 0"
        # nothing around the rings has changed
        set area [pat_area 1]
        foreach {a e} {0x7f00 0x8000  0x8040 0x9000  0x9100 0x9200} {
            differ_bytes "around the queues" [binary format i* [get 0 $a [expr {($e - $a)/4}]]] \
                [string range $area [expr {$a + 0}] [expr {$e - 1}]] $a
        }
    }
    section "queue set up again, always exactly full" {
        clear 0 0x8000 64
        cq_setup 0 1 0x8000 2
        for {set k 0} {$k < 80} {incr k 4} {
            for {set j 0} {$j < 4} {incr j} { post 0 WRITE 1 $::SRC $::WDST 64 }
            wait_for "4 entries" 1000 {([cq_stat 0 1] & 0xffff) == $k + 4}
            check_entries "always full" 0 0x8000 4 $k 4 1
            cq_db 0 1 [expr {$k + 4}]
        }
        check_cq "always full" 0 1 80
        expect "lost completions" [counter 0 24] 5
    }
    section "arming a queue" {
        foreach n {0 1} {
            clear $n 0x8000 256
            cq_setup $n 15 0x8000 4
            cq_map $n 3 15 0
            cq_db $n 15 0 1
            check_cq "armed" $n 15 0 0 1
            post $n WRITE 3 $::SRC $::WDST 64
            after 2
            # one entry: the interrupt is raised, no longer armed
            check_cq "one entry" $n 15 1
            # an entry that is not read yet raises it at once
            cq_db $n 15 0 1
            check_cq "armed with an entry waiting" $n 15 1
            cq_db $n 15 1 1
            check_cq "armed again" $n 15 1 0 1
        }
    }
    section "71680 completions on each side through rings of 1024, the numbers wrap" {
        start_up 6
        set d {}
        for {set k 0} {$k < 1024} {incr k} { lappend d {*}[sq_entry [expr {$k % 3 ? "WRITE" : "READ"}] [expr {$k % 3 ? $::SRC : $::RDST}] [expr {$k % 3 ? $::WDST : $::SRC}] 64] }
        foreach n {0 1} qp {1 2} {
            put $n 0 $d
            clear $n 0x8000 16384
            wq_setup $n 0 $qp 0 10
            cq_setup $n 5 0x8000 10
            cq_map $n $qp 5 0
        }
        for {set k 1024} {$k <= 71680 && $::errors == 0} {incr k 1024} {
            foreach n {0 1} qp {1 2} { wq_db $n 0 $qp $k }
            foreach n {0 1} qp {1 2} {
                if {![wait_for "1024 entries" 5000 {([cq_stat $n 5] & 0xffff) == ($k & 0xffff)}]} break
                check_entries "host $n" $n 0x8000 1024 [expr {$k - 1024}] 1024 $qp
                cq_db $n 5 $k
            }
        }
        foreach n {0 1} { expect "lost completions" [counter $n 24] 0 }
        expect_quiet "queue 0"
    }
}

# --- A2: receive buffers and SENDs from host memory --------------------------------------

proc test_A2 {} {
    section "40 receive buffers with one doorbell" {
        start_up 4
        fill 1 $::WDST 0x10000 1
        fill 0 $::SRC 0x10000 5
        set r {}; set s {}
        for {set j 0} {$j < 40} {incr j} {
            lappend r {*}[rq_entry [expr {$::WDST + 256*$j}] 144]
            lappend s {*}[sq_entry SEND [expr {$::SRC + 256*$j}] 0 [expr {100 + $j}]]
        }
        put 1 0x8000 $r
        put 0 0 $s
        wq_setup 1 1 1 0x8000 6
        wq_setup 0 0 1 0 6
        wq_db 1 1 1 40
        after 2
        set v [expr {[wq_stat 1 1 1] & 0xffff}]
        if {$v < 13 || $v > 16} { fail "$v buffers on the card, expected 13 to 16" }
        wq_db 0 0 1 40
        for {set j 0} {$j < 40} {incr j} { expect_recv "SEND $j" 1 1 [expr {100 + $j}] }
        for {set j 0} {$j < 40} {incr j} { expect_cq "SEND $j" 0 1 }
        for {set j 0} {$j < 40} {incr j} {
            check_bytes "SEND $j" 1 $::WDST [expr {256*$j}] [string range [pat_area 5] [expr {256*$j}] [expr {256*$j + 99 + $j}]] 144
        }
        check_wq "receive buffers" 1 1 1 40
        check_wq "requests" 0 0 1 40
        expect "SENDs without a buffer" [counter 1 20] 0
        expect_quiet "SEND"
    }
    section "message longer than its buffer" {
        fill 1 $::WDST 0x10000 1
        post_recv 1 2 $::WDST 5000
        post 0 SEND 2 $::SRC 0 9000
        expect_recv "SEND" 1 2 9000 0 5
        expect_cq "SEND" 0 2
        check_bytes "SEND" 1 $::WDST 0 [string range [pat_area 5] 0 4095] 9000
        expect "length errors" [counter 1 22] 1
        works "afterwards" 2
    }
    section "SEND before its buffer is there" {
        retry 15 40 400
        post 0 SEND 3 $::SRC 0 3000
        after 1
        post_recv 1 3 $::WDST 3000
        expect_recv "SEND" 1 3 3000
        expect_cq "SEND" 0 3
        if {[counter 1 20] == 0} { fail "the SEND was not dropped" }
    }
    section "errors stop only their queue" {
        start_up 4
        set w {}
        for {set j 0} {$j < 8} {incr j} { lappend w {*}[sq_entry WRITE $::SRC $::WDST 64] }
        put 0 0 $w
        put 0 0x3ff80 [lrange $w 0 31]
        # the ring of QP 1 ends behind the memory: the second read fails
        wq_setup 0 0 1 0x3ff80 3
        wq_setup 0 0 2 0 3
        set ::bad_allowed 1
        wq_db 0 0 1 7
        wq_db 0 0 2 6
        set got {0 0 0}
        for {set j 0} {$j < 10} {incr j} {
            set e [cq_pop "request $j" 0]
            if {$e eq ""} break
            if {[cq_err $e]} { fail "completion [format %08x $e]" }
            set q [cq_qp $e]
            lset got $q [expr {[lindex $got $q] + 1}]
        }
        if {$got ne {0 4 6}} { fail "completions $got, expected 4 and 6" }
        check_wq "failed read" 0 0 1 4 1
        check_wq "other queue" 0 0 2 6
        expect "queue errors" [counter 0 25] 1
        # doorbell ahead of the ring
        foreach t {0 1} {
            wq_stop 0 $t 1
            wq_setup 0 $t 1 0 3
            wq_db 0 $t 1 9
            after 1
            check_wq "wrong doorbell" 0 $t 1 0 1
            wq_stop 0 $t 1
        }
        expect "queue errors" [counter 0 25] 3
        expect_quiet "stopped queues"
        works "afterwards" 1
    }
    foreach {v p} {4 0  6 0  4 0.01  6 0.01  4 0.05  6 0.05} {
        section "IPv$v: SENDs in both directions from rings, [expr {100*$p}]% lost and [expr {100*$p}]% damaged" {
            start_up $v
            retry 15 100 400
            loss $p $p
            send_rings 60 [expr {$v + int(1000*$p)}]
        }
    }
}

# QP 1 of both hosts: 1024 SENDs at a time, of 16 lengths, into 16 buffers. The receive
# completions go to host memory.
proc send_rings {rounds seed} {
    expr {srand($seed)}
    set lens {}
    for {set j 0} {$j < 16} {incr j} { lappend lens [expr {$j == 0 ? 4096 : 1 + int(rand()*4096)}] }
    set s {}; set r {}
    for {set k 0} {$k < 1024} {incr k} {
        set a [expr {4096*($k % 16)}]
        lappend s {*}[sq_entry SEND [expr {$::SRC + $a}] 0 [lindex $lens [expr {$k % 16}]] [expr {$k == 1023}]]
        lappend r {*}[rq_entry [expr {$::WDST + $a}] 4096]
    }
    foreach n {0 1} {
        put $n 0 $s
        put $n 0x8000 $r
        clear $n 0xc000 16384
        wq_setup $n 0 1 0 10
        wq_setup $n 1 1 0x8000 10
        cq_setup $n 1 0xc000 10
        cq_map $n 1 0 1
    }
    for {set i 1} {$i <= $rounds && $::errors == 0} {incr i} {
        foreach n {0 1} {
            fill $n $::SRC 0x10000 [expr {1000*$seed + 2*$i + $n}]
            fill $n $::WDST 0x10000 1
        }
        foreach n {0 1} { wq_db $n 1 1 [expr {1024*$i}] }
        foreach n {0 1} { wq_db $n 0 1 [expr {1024*$i}] }
        foreach n {0 1} { if {![expect_cq "SENDs of host $n" $n 1 0 0 20000]} return }
        foreach n {0 1} {
            if {![wait_for "receive completions of host $n" 2000 {([cq_stat $n 1] & 0xffff) == (1024*$i & 0xffff)}]} return
            set d [get $n 0xc000 4096]
            for {set k 0} {$k < 1024} {incr k} {
                set e [lindex $d [expr {4*$k}]]
                set len [lindex $d [expr {4*$k + 1}]]
                set idx [lindex $d [expr {4*$k + 3}]]
                if {$len != [lindex $lens [expr {$k % 16}]] || [cq_qp $e] != 1 || ($e & 0x7ff) != 0x201
                        || $idx != (($i & 1) << 31 | (1024*($i - 1) + $k & 0xffff))} {
                    fail "host $n, message $k: [format %08x $e], $len bytes, number [format %08x $idx]"
                    return
                }
            }
            cq_db $n 1 [expr {1024*$i}]
            set data [pat_area [expr {1000*$seed + 2*$i + 1 - $n}]]
            set want [pat_area 1]
            # the last round byte by byte, the others by the engine (rows of 64 bytes)
            if {$i == $rounds} {
                for {set j 0} {$j < 16} {incr j} {
                    set e [expr {4096*$j + [lindex $lens $j] - 1}]
                    set want [string replace $want [expr {4096*$j}] $e [string range $data [expr {4096*$j}] $e]]
                }
                differ_bytes "host $n" [binary format i* [get $n $::WDST 16384]] $want $::WDST
            } else {
                check "host $n, first buffer" $n $::WDST 4096 [expr {1000*$seed + 2*$i + 1 - $n}]
            }
        }
    }
    expect_quiet "SENDs"
}

# --- A3: immediate data, messages without data --------------------------------------------

proc test_A3 {} {
    foreach {v p} {4 0  6 0  4 0.1  6 0.1} {
        section "IPv$v: WRITE and SEND with immediate, 0 to 65400 bytes, [expr {100*$p}]% lost" {
            start_up $v
            retry 15 40 100
            loss $p 0
            expr {srand($v)}
            set seed 300
            foreach len {0 1 4 64 65 1000 4095 4096 4097 8192 20000 65400} {
                foreach op {WRITE_IMM SEND_IMM} {
                    foreach n {0 1} {
                        set o [expr {1 - $n}]
                        set qp [expr {1 + int(rand()*4)}]
                        set so [expr {int(rand()*64)}]
                        set do [expr {int(rand()*64)}]
                        set imm [expr {int(rand()*0x100000000)}]
                        incr seed
                        fill $n $::SRC 0x10000 $seed
                        fill $o $::WDST 0x10000 1
                        fill $o $::RDST 256 1
                        # the buffer of a WRITE stays empty
                        if {$op eq "SEND_IMM"} { post_recv $o $qp [expr {$::WDST + $do}] $len } else { post_recv $o $qp $::RDST 128 }
                        post $n $op $qp [expr {$::SRC + $so}] [expr {$op eq "SEND_IMM" ? 0 : $::WDST + $do}] $len $imm
                        set what "$op of $len bytes from host $n"
                        expect_recv $what $o $qp $len $imm
                        expect_cq $what $n $qp
                        check_bytes $what $o $::WDST $do [string range [pat_area $seed] $so [expr {$so + $len - 1}]]
                        check $what $o $::RDST 256 1
                    }
                }
            }
            expect_quiet "immediate data"
        }
    }
    section "WRITE, READ and SEND without data, memory regions on" {
        start_up 4
        foreach n {0 1} {
            # no region at all, and addresses outside of the memory: neither is used
            wr [node $n 0x48] 1
            fill $n 0x10000 0x30000 1
        }
        for {set k 0} {$k < 20} {incr k} {
            foreach n {0 1} {
                foreach op {WRITE READ} { post $n $op 1 0xfff00000 0xfff00000 0; expect_cq "$op without data" $n 1 }
                post_recv [expr {1 - $n}] 1 $::WDST 256
                post $n SEND 1 0xfff00000 0 0
                expect_recv "SEND without data" [expr {1 - $n}] 1 0
                expect_cq "SEND without data" $n 1
            }
        }
        expect_quiet "no data"
        foreach n {0 1} {
            check "memory of host $n" $n 0x10000 0x30000 1
            expect "violations" [expr {[counter $n 16] + [counter $n 17]}] 0
            expect "packets sent again" [counter $n 7] 0
        }
    }
}

# --- A4: memory regions ---------------------------------------------------------------------

proc test_A4 {} {
    set V 0x5a0000000000
    foreach n {0 1} {
        set o [expr {1 - $n}]
        section "WRITE and READ of host $n through a region with another address" {
            start_up [expr {$n ? 6 : 4}]
            fill $n 0x10000 0x10000 11
            fill $o 0x10000 0x10000 12
            fill $o $::WDST 0x10000 1
            fill $n $::RDST 0x10000 1
            # read only, write only; the local side of a READ needs one too
            set_mr $o 0 [expr {$V + 0x10000}] 0x10000 $::SRC 0 1
            set_mr $o 1 [expr {$V + 0x80000}] 0x8000 $::WDST 1 0
            set_mr $n 0 [expr {$V + 0x40000}] 0x8000 $::RDST 1 0
            foreach i {0 1} { wr [node $i 0x48] 1 }
            post $n WRITE 1 $::SRC [expr {$V + 0x80000 + 100}] 20000
            expect_cq "WRITE" $n 1
            after 1
            check_bytes "WRITE" $o $::WDST 100 [string range [pat_area 11] 0 19999]
            post $n READ 2 [expr {$V + 0x40000 + 7}] [expr {$V + 0x10000 + 33}] 20000
            expect_cq "READ" $n 2
            check_bytes "READ" $n $::RDST 7 [string range [pat_area 12] 33 20032]
            # up to the last byte
            fill $o $::WDST 0x10000 1
            post $n WRITE 1 $::SRC [expr {$V + 0x88000 - 1000}] 1000
            expect_cq "WRITE to the end" $n 1
            after 1
            check_bytes "WRITE to the end" $o $::WDST [expr {0x8000 - 1000}] [string range [pat_area 11] 0 999]
            foreach i {0 1} { expect "violations" [expr {[counter $i 16] + [counter $i 17]}] 0 }
            # a SEND goes where software wants, without a region
            post_recv $o 1 [expr {$::WDST + 0x9000}] 3000
            post $n SEND 1 $::SRC 0 3000
            expect_recv "SEND" $o 1 3000
            expect_cq "SEND" $n 1
            check_bytes "SEND" $o $::WDST 0x9000 [string range [pat_area 11] 0 2999]
        }
        section "blocked: outside, wrong direction, region switched off (host $n)" {
            fill $o $::WDST 0x10000 1
            foreach {what va len} [list \
                "one byte behind the end" [expr {$V + 0x88000 - 999}] 1000 \
                "one byte before the start" [expr {$V + 0x80000 - 1}] 1000 \
                "no region" 0x20000 64 \
                "region without write" [expr {$V + 0x10000}] 64] {
                set c [counter $o 17]
                post $n WRITE 1 $::SRC $va $len
                expect_cq "WRITE, $what" $n 1
                after 1
                expect "WRITE, $what: violations" [expr {[counter $o 17] - $c}] 1
                check "WRITE, $what" $o $::WDST 0x10000 1
                check "WRITE, $what" $o $::SRC 0x10000 12
            }
            foreach {what va len} [list \
                "one byte behind the end" [expr {$V + 0x20000 - 999}] 1000 \
                "region without read" [expr {$V + 0x80000}] 64] {
                fill $n $::RDST 0x10000 1
                set c [counter $o 16]
                post $n READ 2 [expr {$V + 0x40000}] $va $len
                expect_cq "READ, $what" $n 2
                expect "READ, $what: violations" [expr {[counter $o 16] - $c}] 1
                # zeros instead of the data
                check_bytes "READ, $what" $n $::RDST 0 [string repeat \0 $len]
            }
            # switched off, then on again
            set va [expr {$V + 0x80000}]
            wr [node $o 0xa38] 0
            set c [counter $o 17]
            post $n WRITE 1 $::SRC $va 64
            expect_cq "WRITE, region off" $n 1
            after 1
            expect "WRITE, region off: violations" [expr {[counter $o 17] - $c}] 1
            check "WRITE, region off" $o $::WDST 0x10000 1
            wr [node $o 0xa38] 3
            post $n WRITE 1 $::SRC $va 64
            expect_cq "WRITE, region on again" $n 1
            after 1
            check "WRITE, region on again" $o $::WDST 64 11
        }
    }
    section "all 16 regions, the first match wins" {
        start_up 4
        fill 0 $::SRC 0x10000 11
        fill 1 $::WDST 0x10000 1
        # region i: 4 KB, to block 15-i. Region 15 covers everything.
        for {set i 0} {$i < 15} {incr i} { set_mr 1 $i [expr {$V + 0x100000*$i}] 4096 [expr {$::WDST + 4096*(15 - $i)}] 1 0 }
        set_mr 1 15 $V 0x1000000 $::WDST 1 0
        wr [node 1 0x48] 1
        for {set i 0} {$i < 15} {incr i} {
            post 0 WRITE [expr {1 + $i % 4}] [expr {$::SRC + 4096*$i}] [expr {$V + 0x100000*$i}] 4096
            expect_cq "region $i" 0 [expr {1 + $i % 4}]
        }
        post 0 WRITE 1 [expr {$::SRC + 4096*15}] [expr {$V + 0x2000 - 0x1000 + 0}] 0
        expect_cq "no data" 0 1
        after 1
        set area [pat_area 11]
        set want [string range [pat_area 1] 0 4095]
        for {set b 1} {$b < 16} {incr b} { append want [string range $area [expr {4096*(15 - $b)}] [expr {4096*(16 - $b) - 1}]] }
        differ_bytes "regions" [binary format i* [get 1 $::WDST 16384]] $want $::WDST
        expect "violations" [counter 1 17] 0
    }
}

# --- A5: dead connections ----------------------------------------------------------------------

# requests of different kinds on QP 1 and WRITEs on QP 2, from rings of host 0
proc dead_rings {} {
    set d {}
    foreach {op len signal} {WRITE 100 0  WRITE 5000 1  READ 3000 1  WRITE 200 1  WRITE 60000 1  READ 40000 1  SEND 9000 0  SEND 61 1} {
        lappend d {*}[sq_entry $op [expr {$op eq "READ" ? $::RDST : $::SRC}] [expr {$op eq "READ" ? $::SRC : $op eq "SEND" ? 0 : $::WDST}] $len $signal]
    }
    put 0 0 $d
    set d {}
    for {set j 0} {$j < 8} {incr j} { lappend d {*}[sq_entry WRITE $::SRC [expr {$::WDST + 0x8000}] 5000] }
    put 0 0x1000 $d
    wq_setup 0 0 1 0 3
    wq_setup 0 0 2 0x1000 3
    wq_db 0 0 1 8
    wq_db 0 0 2 8
}

proc test_A5 {} {
    foreach v {4 6} {
        section "IPv$v: the other side does not answer on QP 1, QP 2 continues" {
            start_up $v
            expr {srand($v)}
            retry 2 20 20
            for {set k 1} {$k <= 5} {incr k} {
                set_ctx 1 1 0 0 5
                fill 0 $::SRC 0x10000 7
                fill 1 $::WDST 0x10000 1
                dead_rings
                set st {}
                for {set j 0} {$j < 14} {incr j} {
                    set e [cq_pop "completion $j" 0]
                    if {$e eq ""} break
                    if {[cq_qp $e] == 1} { lappend st [cq_err $e] } elseif {[cq_qp $e] != 2 || [cq_err $e]} { fail "completion [format %08x $e]" }
                }
                # 2: no answer, 4: failed before
                if {$st ne {2 4 4 4 4 4}} { fail "errors on QP 1: $st, expected 2 4 4 4 4 4" }
                expect "QP_ERR" [rd [node 0 0x80]] 2
                expect "STATUS bit 10" [expr {[rd [node 0 0x20]] >> 10 & 1}] 1
                expect "failed QPs" [counter 0 23] $k
                check_bytes "QP 2" 1 $::WDST 0x8000 [string range [pat_area 7] 0 4999]
                check "QP 1" 1 $::WDST 0x7000 1
                # later requests fail at once
                foreach op {WRITE READ SEND} { post 0 $op 1 $::SRC $::WDST 3000; expect_cq "later $op" 0 1 4 }
                expect_quiet "dead QP"
                foreach qp {1 2} { wq_stop 0 0 $qp }
                renew 1
                expect "QP_ERR after a new setup" [rd [node 0 0x80]] 0
                works "after a new setup" 1
                works "other QP" 2
            }
        }
    }
    section "nothing arrives, on all QPs of both sides; then new setups" {
        start_up 4
        retry 3 20 20
        for {set k 1} {$k <= 5} {incr k} {
            loss 1 0
            foreach n {0 1} { foreach qp {1 2 3 4} { post $n [expr {$qp % 2 ? "WRITE" : "READ"}] $qp [expr {$qp % 2 ? $::SRC : $::RDST}] [expr {$qp % 2 ? $::WDST : $::SRC}] 10000 } }
            foreach n {0 1} {
                set qps {}
                for {set j 0} {$j < 4} {incr j} {
                    set e [cq_pop "completion $j of host $n" $n]
                    if {$e eq ""} break
                    if {[cq_err $e] != 2} { fail "completion [format %08x $e]" }
                    lappend qps [cq_qp $e]
                }
                if {[lsort $qps] ne {1 2 3 4}} { fail "completions of QPs $qps" }
                expect "QP_ERR" [rd [node $n 0x80]] 0x1e
            }
            expect_quiet "dead link"
            loss 0 0
            foreach qp {1 2 3 4} { renew $qp }
            foreach qp {1 2 3 4} { works "after a new setup" $qp [expr {$qp % 2}] }
        }
    }
    section "default timeouts" {
        start_up 4
        loss 1 0
        set t0 [clock milliseconds]
        post 0 WRITE 1 $::SRC $::WDST 64
        expect_cq "WRITE" 0 1 2 0 5000
        set t [expr {[clock milliseconds] - $t0}]
        loss 0 0
        renew 1
        works "after a new setup" 1
    }
    puts "       the QP failed after $t ms (at $::mhz MHz)"
}

# --- A6: reset and new QP setup in the middle of traffic ------------------------------------------

proc all_rings {} { foreach {n qp base} {0 1 0  0 2 0x8000  1 3 0  1 4 0x8000} { ring_regs $n $qp $base } }

proc test_A6 {} {
    set busy 0
    section "200 resets" {
        start_up 4
        start_rings
        for {set k 0} {$k < 200 && $::errors == 0} {incr k} {
            expr {srand($k)}
            set lossy [expr {$k % 2}]
            start_up [expr {$k % 4 < 2 ? 4 : 6}]
            retry 15 100 400
            if {$lossy} { loss 0.01 0.01 }
            all_rings
            foreach {n qp} {0 1  0 2  1 3  1 4} { wq_db $n 0 $qp 1024 }
            after [expr {int(rand()*4)}]
            if {([wq_stat 1 0 4] & 0xffff) < 1024} { incr busy }
            start_up [expr {$k % 4 < 2 ? 6 : 4}]
            retry 15 100 400
            if {$lossy} { loss 0.01 0.01 }
            all_rings
            run_rings "after reset $k" 0.001 [expr {10*$k}] 2
        }
    }
    puts "       $busy of $k resets came before the last request was sent"
    set busy 0
    section "200 new setups of one QP, the others continue" {
        start_up 4
        retry 15 100 400
        start_rings
        array set prod {1 0 2 0 3 0 4 0}
        for {set k 0} {$k < 200 && $::errors == 0} {incr k} {
            expr {srand(1000 + $k)}
            if {$k == 100} { loss 0.01 0.01 }
            foreach n {0 1} {
                fill $n $::SRC 16384 [expr {5000 + 2*$k + $n}]
                fill $n $::WDST 16384 1
                fill $n $::RDST 16384 1
            }
            foreach qp {1 2 3 4} { set prod($qp) [expr {($prod($qp) + 1024) & 0xffff}] }
            set q [expr {1 + int(rand()*4)}]
            set n [expr {$q > 2}]
            foreach qp {1 2 3 4} { if {$qp != $q} { wq_db [expr {$qp > 2}] 0 $qp $prod($qp) } }
            wq_db $n 0 $q $prod($q)
            after [expr {int(rand()*3)}]
            # stop it on both sides
            wr [node $n [wq 0 $q 8]] 0
            foreach i [expr {$k % 2 ? {0 1} : {1 0}}] { set_ctx $i $q 0 0 5 }
            wq_stop $n 0 $q
            # its completions: at most the last one, normal or stopped
            set others 0
            set finished 0
            while {$others < 3} {
                set found 0
                foreach i {0 1} {
                    if {![rd [node $i 0x300]]} continue
                    set found 1
                    set e [rd [node $i 0x304]]
                    set t0 [clock milliseconds]
                    if {[cq_qp $e] == $q && [cq_err $e] in {0 4}} { set finished [expr {[cq_err $e] == 0}]; continue }
                    if {[cq_err $e] || [cq_qp $e] == $q} { fail "setup $k: completion [format %08x $e]" }
                    incr others
                }
                if {$found} { set t0 [clock milliseconds] }
                if {![info exists t0]} { set t0 [clock milliseconds] }
                if {[clock milliseconds] - $t0 > 20000} { fail "setup $k of QP $q: $others of 3 QPs finished"; break }
            }
            unset -nocomplain t0
            after 1
            foreach i {0 1} { while {[rd [node $i 0x300]]} { set e [rd [node $i 0x304]]; if {[cq_qp $e] != $q} { fail "setup $k: completion [format %08x $e]" } elseif {![cq_err $e]} { set finished 1 } } }
            if {!$finished} { incr busy }
            renew $q
            ring_regs $n $q [expr {$q % 2 ? 0 : 0x8000}]
            set prod($q) 1024
            wq_db $n 0 $q 1024
            completion "QP $q after setup $k" $n $q
            foreach i {0 1} {
                check "setup $k: WRITE to host $i" $i $::WDST 16384 [expr {5000 + 2*$k + 1 - $i}]
                check "setup $k: READ of host $i" $i $::RDST 16384 [expr {5000 + 2*$k + 1 - $i}]
                expect "QP_ERR of host $i" [rd [node $i 0x80]] 0
            }
        }
    }
    puts "       $busy of $k QPs were stopped before their last request was finished"
}

# --- A7: random requests -----------------------------------------------------------------------------

# Four QPs, requests from both sides on each. Per QP and side a ring of 256 requests: 16
# random ones, repeated, so every pass writes the same data to the same place. Each has its
# own place in the 16 KB that the QP has in WDST and RDST. Both are cleared before every
# pass, or an earlier pass would hide missing data.
# extra: more settings, after the link is set up
proc random_round {seed ms {extra {}}} {
    expr {srand($seed)}
    # the first values of similar seeds are similar
    for {set i 0} {$i < 10} {incr i} { rand_to 1 }
    start_up [expr {rand() < 0.5 ? 4 : 6}]
    retry 15 100 400
    set p [lindex {0 0 0.001 0.01 0.05} [rand_to 4]]
    loss $p [expr {rand() < 0.5 ? $p : 0}]
    eval $extra
    set V [expr {rand() < 0.5 ? 0 : 0x123400000000}]
    if {$V} {
        foreach n {0 1} {
            set_mr $n 0 [expr {$V + 0x10000}] 0x30000 0x10000 1 1
            wr [node $n 0x48] 1
        }
    }
    foreach n {0 1} {
        fill $n $::SRC 0x10000 [expr {2*$seed + $n + 10}]
        clear $n 0 0x10000
        set want($n,W) [pat_area 1]
        set want($n,R) [pat_area 1]
    }

    foreach n {0 1} {
        set o [expr {1 - $n}]
        set data($n) [pat_area [expr {2*$seed + $n + 10}]]
        set data($o) [pat_area [expr {2*$seed + $o + 10}]]
        foreach qp {1 2 3 4} {
            # this many of the 16 need a receive buffer (the rings must repeat too)
            set m [lindex {0 1 2 4 8 16} [rand_to 5]]
            set kinds [concat [lrepeat $m 1] [lrepeat [expr {16 - $m}] 0]]
            for {set j 15} {$j > 0} {incr j -1} {
                set x [rand_to $j]
                set t [lindex $kinds $j]
                lset kinds $j [lindex $kinds $x]
                lset kinds $x $t
            }
            set at(W) [expr {16384*($qp - 1)}]
            set at(R) $at(W)
            set end [expr {$at(W) + 16384}]
            set sq {}; set rq {}; set msgs($o,$qp) {}
            foreach kind $kinds {
                set op [lindex [expr {$kind ? {SEND SEND_IMM WRITE_IMM} : {READ WRITE WRITE}}] [rand_to 2]]
                set area [expr {$op eq "READ" ? "R" : "W"}]
                switch [rand_to 5] {
                    0 { set len 0 }
                    1 { set len [rand_to 80] }
                    2 { set len 4096 }
                    3 { set len [expr {4090 + [rand_to 20]}] }
                    4 { set len [rand_to 10000] }
                    5 { set len [rand_to 1500] }
                }
                set to [expr {min($at($area) + [rand_to 70], $end)}]
                set len [expr {min($len, $end - $to)}]
                set at($area) [expr {$to + $len}]
                set so [rand_to [expr {65536 - $len}]]
                set imm [expr {$op in {SEND_IMM WRITE_IMM} ? [rand_to 0xffffffff] : 0}]
                set src [expr {$::SRC + $so}]
                if {$len} {
                    set from [expr {$op eq "READ" ? $o : $n}]
                    set dest [expr {$op eq "READ" ? "$n,R" : "$o,W"}]
                    set want($dest) [string replace $want($dest) $to [expr {$to + $len - 1}] [string range $data($from) $so [expr {$so + $len - 1}]]]
                }
                switch $op {
                    READ    { set a [list [expr {$V + $::RDST + $to}] [expr {$V + $src}]] }
                    SEND    -
                    SEND_IMM { set a [list $src 0] }
                    default { set a [list $src [expr {$V + $::WDST + $to}]] }
                }
                lappend sq [list $op {*}$a $len 0 $imm]
                if {$kind} {
                    # the buffer of a WRITE is never used
                    lappend rq {*}[expr {$op eq "WRITE_IMM" ? [rq_entry 0xfff00000 64] : [rq_entry [expr {$::WDST + $to}] $len]}]
                    lappend msgs($o,$qp) $len $imm $op
                }
            }
            set d {}
            for {set k 0} {$k < 256} {incr k} { lappend d {*}[sq_entry {*}[lreplace [lindex $sq [expr {$k % 16}]] 4 4 [expr {$k == 255}]]] }
            put $n [expr {0x2000*($qp - 1)}] $d
            wq_setup $n 0 $qp [expr {0x2000*($qp - 1)}] 8
            if {$m} { put $o [expr {0x8000 + 0x1000*($qp - 1)}] [concat {*}[lrepeat [expr {256/$m}] $rq]] }
            wq_setup $o 1 $qp [expr {0x8000 + 0x1000*($qp - 1)}] 8
            cq_setup $o $qp [expr {0xc000 + 0x1000*($qp - 1)}] 8
            cq_map $o $qp 0 $qp
            set recv($o,$qp) [expr {16*$m}]
        }
    }

    set passes 0
    set t0 [clock milliseconds]
    foreach n {0 1} { set rings($n) [get $n 0 0x3000] }
    while {[clock milliseconds] - $t0 < $ms} {
        incr passes
        foreach n {0 1} { foreach a [list $::WDST $::RDST] { fill $n $a 0x10000 1 } }
        foreach n {0 1} { foreach qp {1 2 3 4} { if {$recv($n,$qp)} { wq_db $n 1 $qp [expr {$passes*$recv($n,$qp)}] } } }
        foreach n {0 1} { foreach qp {1 2 3 4} { wq_db $n 0 $qp [expr {$passes*256}] } }
        foreach n {0 1} {
            set qps {}
            foreach qp {1 2 3 4} {
                set e [cq_pop "host $n" $n 20000]
                if {$e eq ""} return
                if {[cq_err $e]} { fail "completion [format %08x $e]"; return }
                lappend qps [cq_qp $e]
            }
            if {[lsort $qps] ne {1 2 3 4}} { fail "completions of QPs $qps"; return }
        }
        foreach n {0 1} {
            foreach qp {1 2 3 4} {
                if {!$recv($n,$qp)} continue
                set done [expr {$passes*$recv($n,$qp) & 0xffff}]
                if {![wait_for "received messages of QP $qp" 2000 {([set v [cq_stat $n $qp]] & 0xffff) == $done}]} return
                if {$v >> 31} { fail "completion queue $qp of host $n is full"; return }
                cq_db $n $qp $done
            }
        }
    }
    loss 0 0
    # an ACK can come before the data is in the memory
    after 1

    foreach n {0 1} {
        if {[get $n 0 0x3000] ne $rings($n)} { fail "the work queues of host $n have changed" }
        check "source data of host $n" $n $::SRC 0x10000 [expr {2*$seed + $n + 10}]
        differ_bytes "WRITE and SEND to host $n" [binary format i* [get $n $::WDST 16384]] $want($n,W) $::WDST
        differ_bytes "READ of host $n" [binary format i* [get $n $::RDST 16384]] $want($n,R) $::RDST
        foreach qp {1 2 3 4} {
            set r $recv($n,$qp)
            set d [get $n [expr {0xc000 + 0x1000*($qp - 1)}] 1024]
            for {set k [expr {($passes - 1)*$r}]} {$k < $passes*$r} {incr k} {
                lassign [lrange $d [expr {4*($k % 256)}] [expr {4*($k % 256) + 3}]] e len imm idx
                set j [expr {3*($k % ($r/16))}]
                lassign [lrange $msgs($n,$qp) $j [expr {$j + 2}]] wlen wimm op
                set wop [expr {$e >> 27}]
                set long [expr {$wlen > 4096}]
                set opcode [dict get {SEND {4 2} SEND_IMM {5 3} WRITE_IMM {11 9}} $op]
                if {$len != $wlen || $op ne "SEND" && ($imm != $wimm || $wop != [lindex $opcode $long]) || [cq_qp $e] != $qp || ($e & 0x7ff) != 0x201
                        || $idx != (($k/256 % 2 ? 0 : 1) << 31 | ($k & 0xffff))} {
                    fail "host $n, QP $qp, message $k: [format "%08x, %d bytes, immediate %08x, number %08x" $e $len $imm $idx], expected $op, $wlen bytes, [format %08x $wimm]"
                    break
                }
            }
        }
        expect "failed QPs of host $n" [rd [node $n 0x80]] 0
        expect "violations of host $n" [expr {[counter $n 16] + [counter $n 17]}] 0
        expect "lost completions of host $n" [counter $n 24] 0
        expect "queue errors of host $n" [counter $n 25] 0
    }
    expect_quiet "end of the round"
    check_access
    foreach i {0 1} {
        lassign [link_stat $i] a b c d
        incr ::soak_packets $a
        incr ::soak_lost [expr {$c + $d}]
    }
    incr ::soak_requests [expr {$passes*2048}]
}
proc rand_to {n} { expr {int(rand()*($n + 1))} }

proc test_A7 {} {
    foreach v {packets lost requests} { set ::soak_$v 0 }
    set t0 [clock seconds]
    set shown $t0
    set round 0
    while {1} {
        set seed [expr {$::seed0 + $round}]
        set e0 $::errors
        random_round $seed 5000
        incr round
        if {$::errors > $e0} { puts "       (seed $seed: repeat it with -tests A7 -seed $seed -minutes 0)" }
        set now [clock seconds]
        set last [expr {$now - $t0 >= 60*$::minutes}]
        if {$last || $now - $shown >= 300} {
            set shown $now
            puts "[expr {$::errors ? "FAIL" : "ok  "}] [expr {($now - $t0)/60}] min, $round rounds, $::soak_requests requests, $::soak_packets packets, $::soak_lost lost or damaged, [temperature] C"
            flush stdout
        } else { temperature }
        if {$last} break
    }
}
