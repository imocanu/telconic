# SPDX-License-Identifier: CERN-OHL-S-2.0
#
# Tests B1 and B2 of the loop test on the K7-480T card, see loop_test.tcl. They use the
# helpers of loop_tests_a.tcl.

# --- link ------------------------------------------------------------------------

# Probabilities for both directions: hold a packet back, send a copy later; both leave after
# up to 2**delay_log2 cycles. Mark a packet (ECN).
# full 1: a full link loses packets, like Ethernet without flow control; 0: the sender waits.
# Waiting on both sides can stop both for good, see "Known limits" in docs/RDMA.md.
array set late_cfg {hold 0 copy 0 delay 0 mark0 0 mark1 0 full 0}
proc late_write {} {
    foreach i {0 1} {
        wr [expr {$::TEST + 0x64 + 4*$i}] [expr {int(round(65535*$::late_cfg(copy))) << 16 | int(round(65535*$::late_cfg(hold)))}]
        wr [expr {$::TEST + 0x6c + 4*$i}] [expr {$::late_cfg(full) << 20 | $::late_cfg(delay) << 16 | int(round(65535*$::late_cfg(mark$i)))}]
    }
}
proc disorder {hold copy delay_log2} {
    array set ::late_cfg [list hold $hold copy $copy delay $delay_log2 full 1]
    late_write
}
proc mark {link0 link1} {
    array set ::late_cfg [list mark0 $link0 mark1 $link1]
    late_write
}
# after start_up, which switches all of it off
proc late_off {} { array set ::late_cfg {hold 0 copy 0 delay 0 mark0 0 mark1 0 full 0} }
# {held back, copied, marked}
proc link_late {i} { rd [expr {$::TEST + 0x34 + 32*$i}] 3 }

# --- B1: congestion control ----------------------------------------------------------

array set CC {ctrl 0x600 line 0x604 min 0x608 ai 0x60c hai 0x610 t 0x614 k 0x618 bytes 0x61c param 0x620 interval 0x624 burst 0x628}
proc cc {n args} { foreach {name v} $args { wr [node $n $::CC($name)] $v } }

# {current rate, target rate, alpha, limited} of a QP
proc cc_state {n qp} {
    wr [node $n 0x630] $qp
    lassign [rd [node $n 0x634] 3] rc rt a
    return [list $rc $rt [expr {$a & 0x7ff}] [expr {$a >> 31}]]
}

# the timers as long as possible (65 ms), so that nothing changes while JTAG looks
proc cc_slow {line args} {
    cc 0 ctrl 0
    cc 0 line $line min 10 ai 40 hai 100 t 65535 k 65535 bytes 0xffffffff param 0x805 {*}$args
    cc 0 ctrl 2
    cc 1 interval 1 ctrl 1
}

# one marked packet: one CNP for the QP
proc one_cnp {qp} {
    set c [counter 0 13]
    mark 1 0
    post 0 WRITE $qp $::SRC $::WDST 64
    expect_cq "marked WRITE" 0 $qp
    mark 0 0
    expect "CNPs for one marked packet" [expr {[counter 0 13] - $c}] 1
}

# what the reaction point has to do. State: rate, target, alpha, timer and byte stages
proc model_cnp {s} {
    lassign $s rc rt a
    set new [expr {max(10, $rc - ($rc*$a >> 11))}]
    list $new $rc [expr {min(1024, $a - ($a >> 8) + 4)}] 0 0
}
proc model_up {s what line ai hai f} {
    lassign $s rc rt a ts bs
    incr [expr {$what eq "timer" ? "ts" : "bs"}]
    if {$ts >= $f && $bs >= $f} { set rt [expr {min($line, $rt + $hai)}] } elseif {$ts >= $f || $bs >= $f} { set rt [expr {min($line, $rt + $ai)}] }
    list [expr {($rt + $rc) >> 1}] $rt $a $ts $bs
}
proc check_cc {what qp s} {
    set v [cc_state 0 $qp]
    if {[lrange $v 0 2] ne [lrange $s 0 2] || ![lindex $v 3]} { fail "$what: rate, target, alpha, limited: $v, expected [lrange $s 0 2] 1" }
}

# how often the byte counter reaches its limit with WRITEs of one packet of 4096 bytes
proc byte_events {packets limit} {
    set len [expr {$::ipv == 4 ? 4156 : 4176}]
    set sum 0; set n 0
    for {set i 0} {$i < $packets} {incr i} { incr sum $len; if {$sum >= $limit} { incr n; set sum 0 } }
    return $n
}

# a ring of 2**log2 WRITEs of 4096 bytes, the last one signaled
proc write_ring {n qp log2 base} {
    set d {}
    for {set k 0} {$k < 1 << $log2} {incr k} {
        set a [expr {4096*($k % 4)}]
        lappend d {*}[sq_entry WRITE [expr {$::SRC + $a}] [expr {$::WDST + $a}] 4096 [expr {$k == (1 << $log2) - 1}]]
    }
    put $n $base $d
    wq_setup $n 0 $qp $base $log2
}

proc test_B1 {} {
    foreach v {4 6} {
        section "IPv$v: every mark is counted, CNPs go to the right QP" {
            start_up $v; late_off
            foreach n {0 1} { cc $n ctrl 0 t 65535 k 65535 bytes 0xffffffff interval 1; cc $n ctrl 3 }
            foreach {what n op qp to} {WRITE 0 WRITE 1 0  WRITE 1 WRITE 2 1  READ 0 READ 3 1  READ 1 READ 4 0} {
                # 'to' sends the data, so its rate goes down
                set from [expr {1 - $to}]
                link_clear
                foreach k {11 12 14} { set c$k [counter $from $k] }
                set c13 [counter $to 13]
                fill [expr {$op eq "READ" ? 1 - $n : $n}] $::SRC 40000 [expr {50 + $qp}]
                if {$to} { mark 0 1 } else { mark 1 0 }
                post $n $op $qp [expr {$op eq "READ" ? $::RDST : $::SRC}] [expr {$op eq "READ" ? $::SRC : $::WDST}] 40000
                expect_cq "marked $what" $n $qp
                after 1
                mark 0 0
                set marked [lindex [link_late $to] 2]
                if {$marked < 10} { fail "$what: only $marked packets marked" }
                set sent [expr {[counter $from 12] - $c12}]
                expect "$what: marks counted" [expr {[counter $from 11] - $c11}] $marked
                expect "$what: CNPs sent and left out" [expr {$sent + [counter $from 14] - $c14}] $marked
                if {!$sent} { fail "$what: no CNP" }
                expect "$what: CNPs received" [expr {[counter $to 13] - $c13}] $sent
                foreach q {1 2 3 4} {
                    lassign [cc_state $to $q] rc rt a limited
                    # QPs of this side that sent marked data before
                    set want [expr {$q == $qp || ($to ? $q == 2 && $qp == 3 : $q == 1 && $qp == 4)}]
                    if {$limited != $want || ($rc < 25000) != $want} { fail "$what: QP $q of host $to: rate $rc, limited $limited, expected $want" }
                }
                check "$what" [expr {$op eq "READ" ? $n : 1 - $n}] [expr {$op eq "READ" ? $::RDST : $::WDST}] 40000 [expr {50 + $qp}]
            }
            set c [expr {[counter 0 12] + [counter 1 12]}]
            foreach qp {1 2 3 4} { works "without marks" $qp }
            expect "CNPs without marks" [expr {[counter 0 12] + [counter 1 12] - $c}] 0
            # switched off: marks do nothing
            foreach n {0 1} { cc $n ctrl 0 }
            mark 1 1
            works "congestion control off" 1
            mark 0 0
            expect "CNPs when it is off" [expr {[counter 0 12] + [counter 1 12] - $c}] 0
        }
    }

    section "time between CNPs of a QP" {
        start_up 4; late_off
        write_ring 0 1 10 0
        set prod 0
        mark 1 0
        foreach us {20 50 100 200} {
            cc 1 interval $us ctrl 1
            set c [counter 1 12]
            link_clear
            incr prod 1024
            wq_db 0 0 1 $prod
            expect_cq "WRITEs" 0 1
            after 1
            set sent [expr {[counter 1 12] - $c}]
            set t [expr {double([lindex [link_stat 0] 4])/$::mhz}]
            # the next one goes with the first packet after that time, 2.7 us each
            if {$sent < $t/($us + 4) - 2 || $sent > $t/$us + 2} { fail "$sent CNPs in [format %.0f $t] us, one in $us us is allowed" }
        }
    }

    section "rate after each CNP, down to the lowest" {
        start_up 4; late_off
        cc_slow 25000
        set s {25000 25000 1024 0 0}
        for {set i 1} {$i <= 14} {incr i} {
            one_cnp 1
            set s [model_cnp $s]
            check_cc "CNP $i" 1 $s
        }
        expect "lowest rate" [lindex $s 0] 10
        expect "QP 2" [cc_state 0 2] {25000 25000 1024 0}
    }

    section "alpha falls without CNPs, a CNP then takes less" {
        cc_slow 25000
        one_cnp 1
        check_cc "first CNP" 1 {12500 25000 1024}
        cc 0 k 1
        after 5
        cc 0 k 65535
        lassign [cc_state 0 1] rc rt a
        if {$a > 256} { fail "alpha is still $a" }
        # the timer for the rate may have run out
        set s [model_cnp [list $rc $rt $a]]
        one_cnp 1
        lassign [cc_state 0 1] rc2 rt2 a2
        expect "rate after a CNP with alpha $a" "$rc2 $rt2" [lrange $s 0 1]
        if {$a2 < $a + 3 || $a2 > $a + 4} { fail "alpha went from $a to $a2" }
    }

    section "rate up, step by step: timer" {
        set line 24000
        cc_slow $line ai 1500 t 60000
        for {set i 0} {$i < 3} {incr i} { one_cnp 1 }
        set t0 [clock milliseconds]
        set s {3000 6000 1024 0 0}
        set seen {}
        # every state that comes until the target is back at the line rate
        while {[clock milliseconds] - $t0 < 1300} {
            set v [lrange [cc_state 0 1] 0 1]
            if {$v ne [lindex $seen end]} { lappend seen $v }
        }
        set want {}
        for {set i 0} {$i < 25} {incr i} { lappend want [lrange $s 0 1]; set s [model_up $s timer $line 1500 0 5] }
        # a read of two registers may fall on the change between two states
        set clean {}
        foreach v $seen { if {$v in $want} { lappend clean $v } }
        set k [llength $clean]
        if {$k < 18 || $clean ne [lrange $want 0 $k-1] || [llength $seen] > $k + 2} { fail "rates $seen, expected $want" }
    }

    section "rate up, step by step: byte counter, all three phases" {
        set line 24000
        # 20000 bytes for a step
        cc_slow $line ai 500 hai 3000 bytes 20000
        one_cnp 1; one_cnp 1
        set s {6000 12000 1024 0 0}
        write_ring 0 2 4 0x1000
        write_ring 0 1 4 0
        # the timer starts again
        one_cnp 1
        set s [model_cnp $s]
        for {set i 1} {$i <= 3} {incr i} {
            wq_db 0 0 1 [expr {16*$i}]
            expect_cq "WRITEs" 0 1
        }
        set e [byte_events 48 20000]
        for {set i 0} {$i < $e} {incr i} { set s [model_up $s bytes $line 500 3000 5] }
        check_cc "$e steps of the byte counter" 1 $s
        # with F = 1: the timer runs out once, then steps are the large ones
        cc_slow $line ai 500 hai 3000 bytes 20000 param 0x801
        foreach i {1 2 3} { one_cnp 1 }
        set s {3000 6000 1024 0 0}
        after 75
        set s [model_up $s timer $line 500 3000 1]
        # the timer of alpha has the same length
        lset s 2 1020
        check_cc "one step of the timer" 1 $s
        wq_db 0 0 1 64
        expect_cq "WRITEs" 0 1
        # the marked packets of 64 bytes came before the last CNP, except the last one
        set e [byte_events 16 20000]
        for {set i 0} {$i < $e} {incr i} { set s [model_up $s bytes $line 500 3000 1] }
        check_cc "$e large steps" 1 $s
        expect "QP 2" [cc_state 0 2] [list $line $line 1024 0]
    }

    set speeds {}
    foreach v {4 6} {
        section "IPv$v: speed on the link at a fixed rate" {
            foreach {rate log2} {100 6  1000 8  5000 10  10000 10} {
                start_up $v; late_off
                # a request may wait longer for its turn than for an ACK
                retry 15 4000 30000
                cc_slow [expr {2*$rate}]
                fill 0 $::SRC 16384 [expr {$rate + $v}]
                fill 1 $::WDST 16384 1
                write_ring 0 1 $log2 0
                one_cnp 1
                link_clear
                wq_db 0 0 1 [expr {1 << $log2}]
                expect_cq "WRITEs at $rate Mbit/s" 0 1
                expect "rate while sending" [lindex [cc_state 0 1] 0] $rate
                check "WRITEs at $rate Mbit/s" 1 $::WDST 16384 [expr {$rate + $v}]
                lassign [link_stat 0] pk beats dr da cycles
                expect "packets at $rate Mbit/s" $pk [expr {1 << $log2}]
                # the first packets use what the bucket holds
                set bits [expr {8.0*$pk*($v == 4 ? 4156 : 4176) - 65536}]
                set got [expr {$bits*$::mhz/$cycles}]
                lappend speeds [format %.0f $got]
                if {abs($got - $rate) > $rate*(0.01 + 1.5/$pk)} { fail "[format %.0f $got] Mbit/s, expected $rate" }
                if {![counter 0 15]} { fail "the transmitter never waited" }
            }
        }
    }
    puts "       Mbit/s, set 100 1000 5000 10000 (IPv4, then IPv6), measured $speeds"

    foreach {v p loss} {4 0.01 0  6 0.01 0  4 0.1 0.005  6 0.1 0.005} {
        section "IPv$v: all queues, [expr {100*$p}]% marked, [expr {100*$loss}]% lost and damaged; then full speed again" {
            start_up $v; late_off
            retry 15 1000 4000
            foreach n {0 1} { cc $n min 500 interval 50; cc $n ctrl 3 }
            start_rings
            loss $loss $loss
            mark $p $p
            run_rings "marked" 4 [expr {100*$v}] 2
            foreach n {0 1} {
                foreach {k what} {11 "marked packets" 12 "CNPs sent" 13 "CNPs received" 15 "waiting for the rate"} {
                    if {![counter $n $k]} { fail "host $n: no $what" }
                }
                if {!$loss} { expect "CNPs from host $n" [counter [expr {1 - $n}] 13] [counter $n 12] }
            }
            mark 0 0
            loss 0 0
            # default steps: 40 Mbit/s in 55 us
            after 100
            foreach n {0 1} { foreach qp [expr {$n ? {3 4} : {1 2}}] {
                # READ data comes from the other side
                set at [expr {$qp % 2 ? $n : 1 - $n}]
                lassign [cc_state $at $qp] rc rt
                # rounding: the rate may end 1 below the line rate
                if {$rt != 25000 || $rc < 24999} { fail "QP $qp of host $at: rate $rc, target $rt, expected 25000 again" }
            } }
        }
    }
}

# --- B2: packets out of order, twice, late ------------------------------------------------

# data checks are in the traffic; here: something has happened, nothing is dead
proc check_disorder {what hold copy} {
    foreach i {0 1} {
        lassign [link_late $i] h c
        incr ::soak_held $h
        incr ::soak_copied $c
        incr ::soak_full [rd [expr {$::TEST + 0x74 + 4*$i}]]
        if {($h > 0) != ($hold > 0) || ($c > 0) != ($copy > 0)} { fail "$what, link $i: $h packets held back, $c copied" }
        expect "$what: failed QPs of host $i" [rd [node $i 0x80]] 0
    }
}

proc test_B2 {} {
    foreach v {packets lost requests held copied full} { set ::soak_$v 0 }
    foreach v {4 6} {
        foreach {what hold copy delay} {
            "every packet delayed up to 0.3 ms" 1 0 15
            "every packet twice" 0 1 0
            "every packet twice, the copy up to 0.3 ms later" 0 1 15
            "half of the packets held back, others twice" 0.5 0.5 9
        } {
            section "IPv$v: $what" {
                start_up $v; late_off
                retry 15 1000 4000
                link_clear
                disorder $hold $copy $delay
                foreach qp {1 2 3 4} { works $what $qp }
                # immediate data, no data
                foreach n {0 1} {
                    set o [expr {1 - $n}]
                    foreach {op len imm} {WRITE_IMM 0 0x1234  SEND_IMM 5000 0xabcdef01  SEND 0 0  WRITE_IMM 5000 7} {
                        post_recv $o 2 $::WDST 5000
                        post $n $op 2 $::SRC [expr {$op eq "WRITE_IMM" ? $::WDST : 0}] $len $imm
                        expect_recv "$what: $op" $o 2 $len $imm
                        expect_cq "$what: $op" $n 2
                    }
                }
                expect_quiet $what
                check_disorder $what $hold $copy
            }
        }
    }
    foreach {v hold copy delay loss} {4 0.01 0.01 9 0  6 0.01 0.01 9 0  4 0.05 0.05 12 0.01  6 0.05 0.05 12 0.01} {
        set what "[expr {100*$hold}]% held back, [expr {100*$copy}]% twice, [expr {100*$loss}]% lost and damaged"
        section "IPv$v, all queues: $what" {
            start_up $v; late_off
            retry 15 100 400
            start_rings
            link_clear
            loss $loss $loss
            disorder $hold $copy $delay
            set n [run_rings $what 4 [expr {2000 + $v}] 2]
            incr ::soak_requests $n
            check_disorder $what $hold $copy
        }
        section "IPv$v, SENDs in both directions: $what" {
            start_up $v; late_off
            retry 15 100 400
            link_clear
            loss $loss $loss
            disorder $hold $copy $delay
            send_rings 10 [expr {40 + $v}]
            check_disorder $what $hold $copy
        }
    }
    section "random requests, lost, damaged, out of order, twice and marked" {
        for {set k 0} {$k < 10} {incr k} {
            set seed [expr {$::seed0 + 5000 + $k}]
            set e0 $::errors
            random_round $seed 1500 {
                late_off
                foreach n {0 1} { cc $n min 1000 ctrl 3 }
                set ::late_cfg(mark0) [lindex {0 0.01 0.1} [rand_to 2]]
                set ::late_cfg(mark1) $::late_cfg(mark0)
                disorder [lindex {0.001 0.01 0.05 0.2} [rand_to 3]] [lindex {0.001 0.01 0.05 0.2} [rand_to 3]] [rand_to 12]
            }
            foreach i {0 1} { lassign [link_late $i] h c; incr ::soak_held $h; incr ::soak_copied $c; incr ::soak_full [rd [expr {$::TEST + 0x74 + 4*$i}]] }
            if {$::errors > $e0} { puts "       (seed $seed)" }
        }
    }
    puts "       $::soak_requests requests, $::soak_held packets held back, $::soak_copied sent twice, $::soak_full lost on a full link"
}
