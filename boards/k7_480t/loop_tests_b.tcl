# SPDX-License-Identifier: CERN-OHL-S-2.0
#
# Tests B1, B2, B3 and B5 of the loop test on the K7-480T card, see loop_test.tcl. They use the
# helpers of loop_tests_a.tcl.

# --- link ------------------------------------------------------------------------

# Probabilities for both directions: hold a packet back, send a copy later; both leave after
# up to 2**delay_log2 cycles. Mark a packet (ECN).
# full 1: a full link loses packets, like Ethernet without flow control; 0: the sender waits.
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
        # the timer for the rate (65 ms) may have run out before the read, or after it
        set s [lrange [model_cnp [list $rc $rt $a]] 0 1]
        set late [lrange [model_cnp [lrange [model_up [list $rc $rt $a 0 0] timer 25000 40 100 5] 0 2]] 0 1]
        one_cnp 1
        lassign [cc_state 0 1] rc2 rt2 a2
        if {[list $rc2 $rt2] ni [list $s $late]} { fail "rate after a CNP with alpha $a: $rc2 $rt2, expected $s or $late" }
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

# --- B3: slow host memory, a link that stops ----------------------------------------------

# Memory of both hosts: every read waits less than 2**rd cycles, every write less than 2**wr
# (0: no wait); with the probability p a transfer waits 2**stall cycles instead.
proc slow_memory {rd wr {p 0} {stall 0}} {
    foreach n {0 1} { slow_memory_of $n $rd $wr $p $stall }
}
proc slow_memory_of {n rd wr {p 0} {stall 0}} {
    wr [expr {$::TEST + 0xd4 + 4*$n}] [expr {int(ceil(65535*$p)) << 16 | $stall << 8 | $wr << 4 | $rd}]
}
# both directions stop for 2**stall cycles, after a beat with the probability p
proc link_stops {p stall} {
    foreach n {0 1} { wr [expr {$::TEST + 0xdc + 4*$n}] [expr {$stall << 16 | int(ceil(65535*$p))}] }
}
# {stalls of memory 0 and 1, of the link to 0 and 1}
proc stalls {} { rd [expr {$::TEST + 0xe4}] 4 }
proc check_stalls {what memory link} {
    lassign [stalls] a b c d
    if {$memory && (!$a || !$b) || $link && (!$c || !$d)} { fail "$what: stalls $a $b, link $c $d" }
    incr ::soak_mem [expr {$a + $b}]
    incr ::soak_link [expr {$c + $d}]
    incr ::soak_taken [expr {[counter 0 26] + [counter 1 26]}]
}

proc test_B3 {} {
    foreach v {packets lost requests mem link taken} { set ::soak_$v 0 }
    # up to 2.5, 20 and 160 us
    foreach {v rd wr} {4 8 8  6 11 11  4 14 14  6 14 0  4 0 14} {
        section "IPv$v, all requests: reads wait < 2^$rd cycles, writes < 2^$wr" {
            start_up $v; late_off
            retry 15 4000 16000
            slow_memory $rd $wr
            foreach qp {1 2 3 4} { works "slow memory" $qp }
            foreach n {0 1} {
                set o [expr {1 - $n}]
                foreach {op len imm} {WRITE_IMM 0 0x1234  SEND_IMM 5000 0xabcdef01  SEND 0 0  WRITE_IMM 5000 7} {
                    post_recv $o 2 $::WDST 5000
                    post $n $op 2 $::SRC [expr {$op eq "WRITE_IMM" ? $::WDST : 0}] $len $imm
                    expect_recv "slow memory: $op" $o 2 $len $imm
                    expect_cq "slow memory: $op" $n 2
                }
            }
            expect_quiet "slow memory"
        }
    }

    # rd wr, stalls of the memory (probability, log2), of the link, loss
    foreach {v rd wr p stall lp lstall loss what} {
        4  8  8 0     0  0      0  0    "slow memory"
        6 11 11 0     0  0      0  0    "slower memory"
        4  8  8 0     0  0      0  0.01 "slow memory, 1% lost and damaged"
        6  6  6 0.001 17 0      0  0    "the memory stops for 1.3 ms"
        4  6  6 0.001 17 0      0  0.01 "the memory stops for 1.3 ms, 1% lost and damaged"
        6  0  0 0.0002 20 0     0  0    "the memory stops for 10 ms"
        4  0  0 0     0  0.001  10 0    "the link stops for 10 us"
        6  0  0 0     0  0.0001 17 0    "the link stops for 1.3 ms"
        4  8  8 0.001 15 0.0005 13 0.01 "all of it"
    } {
        section "IPv$v, all queues: $what" {
            start_up $v; late_off
            retry 15 400 4000
            start_rings
            link_clear
            loss $loss $loss
            slow_memory $rd $wr $p $stall
            link_stops $lp $lstall
            incr ::soak_requests [run_rings $what 4 [expr {3000 + $v}] 1]
            check_stalls $what [expr {$p > 0}] [expr {$lp > 0}]
            # nothing stays slow
            loss 0 0; slow_memory 0 0; link_stops 0 0
            foreach qp {1 2 3 4} { works "fast again" $qp }
        }
    }
    foreach v {4 6} {
        section "IPv$v, SENDs in both directions: slow memory that stops, link that stops, 1% lost" {
            start_up $v; late_off
            retry 15 400 4000
            loss 0.01 0.01
            slow_memory 8 8 0.001 15
            link_stops 0.0005 13
            send_rings 5 [expr {50 + $v}]
            check_stalls "SENDs" 1 1
        }
    }
    # flow control has to hold back what the slow side cannot take
    foreach {v pfc} {4 1  6 1  4 0} {
        section "IPv$v, Ethernet with flow control [expr {$pfc ? "on" : "off"}]: one memory slow and stops, 5% twice" {
            net_up $v obey $pfc pfc $pfc nic 40
            retry 15 400 4000
            start_rings
            slow_memory_of 0 9 9 0.001 16
            array set ::late_cfg {hold 0 copy 0.05 delay 9 full 0}
            late_write
            incr ::soak_requests [run_rings "Ethernet" 4 [expr {3100 + $v}] 1]
            check_net "Ethernet"
            lassign [stalls] a b
            if {!$a || $b} { fail "stalls $a $b" }
            incr ::soak_mem $a
            incr ::soak_taken [expr {[counter 0 26] + [counter 1 26]}]
        }
    }
    section "random requests, everything at random" {
        for {set k 0} {$k < 10} {incr k} {
            set seed [expr {$::seed0 + 6000 + $k}]
            set e0 $::errors
            random_round $seed 1500 {
                late_off
                retry 15 400 4000
                slow_memory [rand_to 10] [rand_to 10] [lindex {0 0.0005 0.002} [rand_to 2]] [expr {8 + [rand_to 8]}]
                link_stops [lindex {0 0.0002 0.001} [rand_to 2]] [expr {5 + [rand_to 9]}]
                disorder [lindex {0 0.01 0.05} [rand_to 2]] [lindex {0 0.01 0.05} [rand_to 2]] [rand_to 12]
            }
            check_stalls "random" 0 0
            if {$::errors > $e0} { puts "       (seed $seed)" }
        }
    }
    section "speed of WRITEs afterwards" {
        start_up 4
        ring 0 1 WRITE 0 4096 4
        fill 0 $::SRC 16384 78
        link_clear
        wr [node 0 0x102c] 1024
        completion "speed" 0 1
        check "speed" 1 $::WDST 16384 78
        set gbit [expr {1024*4096*8.0*$::mhz/[lindex [link_stat 0] 4]/1000}]
        if {$gbit < 12} { fail "only [format %.1f $gbit] Gbit/s" }
    }
    puts "       $::soak_requests requests, $::soak_mem stalls of the memory, $::soak_link of the link, $::soak_taken packets dropped because the core took none"
}

# --- B5: Ethernet and the network blocks ------------------------------------------------------

# Like start_up, with the network blocks in the path. Options: obey 1: the wire obeys pause
# requests, pfc 1: the receivers send them, vlan 1: tags, and only this VLAN is accepted,
# nic: gap between other frames in units of 16 cycles, -1 none
proc net_up {version args} {
    array set o {obey 0 pfc 0 vlan 0 nic -1}
    array set o $args
    # nothing moves yet: the change of the path is not in the middle of a packet
    start_up $version; late_off
    set ::net_ctrl [expr {1 | $o(obey) << 1}]
    wr [expr {$::TEST + 0xc0}] $::net_ctrl
    foreach n {0 1} {
        set peer [expr {1 - $n}]
        # MAC 02:00:c0:de:00:0n
        wr [node $n 0x18] [expr {0xc0de0000 + $n}] 0x0200
        neighbor $n 1
        wr [node $n 0x40] [expr {$o(vlan) ? 0x35123 : 0}]
        # DSCP 26, ECT(0)
        wr [node $n 0x44] [expr {0x1a019a}]
        wr [node $n 0x50] [expr {$o(pfc) ? 0xb : 0}]
    }
    after 1
    if {$o(nic) >= 0} { nic_frames $o(nic) }
}
proc neighbor {n valid} {
    set peer [expr {1 - $n}]
    wr [node $n [expr {0x400 + 32*5}]] {*}[ip_words $peer] [expr {0xc0de0000 + $peer}] [expr {$valid << 31 | ($::ipv == 6) << 30 | 0x0200}]
}
# other frames from both sides; -1 stops them
proc nic_frames {gap} {
    set ::net_ctrl [expr {$::net_ctrl & 3 | ($gap >= 0 ? 0xc | $gap << 8 : 0)}]
    wr [expr {$::TEST + 0xc0}] $::net_ctrl
}
proc slow {cycles} { foreach n {0 1} { wr [expr {$::TEST + 0xc4 + 4*$n}] $cycles } }
proc bad_fcs {p} { foreach i {0 1} { wr [expr {$::TEST + 0xcc + 4*$i}] [expr {int(round(65535*$p))}] } }

# {RoCE frames, bad ones, other frames, underruns, cycles with a pause request, cycles paused,
#  NIC frames sent, received, wrong, completed}
proc wire_stat {i} { rd [expr {$::TEST + 0x100 + 0x40*$i}] 10 }

# after all traffic: other frames complete and right, bad RoCE frames counted
proc check_net {what} {
    nic_frames -1
    after 5
    foreach i {0 1} {
        lassign [wire_stat $i] roce bad nic holes req paused sent received wrong completed
        expect "$what, wire $i: frames with a hole" $holes 0
        expect "$what, wire $i: other frames on the wire, received, wrong, completed" "$nic $received $wrong $completed" "$sent $sent 0 $sent"
        expect "$what, wire $i: bad RoCE frames counted" [counter [expr {1 - $i}] 19] $bad
        expect "$what: failed QPs of host $i" [rd [node $i 0x80]] 0
        incr ::net_roce $roce
        incr ::net_other $sent
    }
}
proc overflows {} { expr {[counter 0 18] + [counter 1 18]} }

proc test_B5 {} {
    set ::net_roce 0; set ::net_other 0; set stall 0
    foreach {v vlan} {4 0  6 0  4 1  6 1} {
        section "IPv$v[expr {$vlan ? ", VLAN" : ""}]: all requests on all QPs, other frames at the same time" {
            net_up $v vlan $vlan nic 0
            foreach qp {1 2 3 4} { works "network" $qp }
            foreach len {0 1 2 5 64 1000 4097 20000} {
                foreach n {0 1} {
                    set o [expr {1 - $n}]
                    post_recv $o 2 $::WDST 20000
                    post $n SEND_IMM 2 $::SRC 0 $len [expr {1000 + $len}]
                    expect_recv "SEND of $len bytes" $o 2 $len [expr {1000 + $len}]
                    expect_cq "SEND of $len bytes" $n 2
                }
            }
            check_net "requests"
            expect "frames lost" [overflows] 0
        }
    }

    section "no neighbor, wrong VLAN: nothing arrives, then it works again" {
        net_up 4 vlan 1
        retry 2 20 20
        neighbor 0 0
        set c [lindex [wire_stat 0] 0]
        post 0 WRITE 1 $::SRC $::WDST 64
        expect_cq "WRITE without a neighbor" 0 1 2
        expect "frames without a neighbor" [expr {[lindex [wire_stat 0] 0] - $c}] 0
        if {![counter 0 2]} { fail "missing neighbor not counted" }
        neighbor 0 1
        renew 1
        works "neighbor again" 1
        # the other side accepts another VLAN: the frames go to its NIC side
        wr [node 1 0x40] 0x35124
        set c [counter 1 0]
        post 0 WRITE 2 $::SRC $::WDST 64
        expect_cq "WRITE with the wrong VLAN" 0 2 2
        expect "RoCE packets with the wrong VLAN" [expr {[counter 1 0] - $c}] 0
        wr [node 1 0x40] 0x35123
        renew 2
        works "VLAN again" 2
    }

    foreach {v fcs nic} {4 0 -1  6 0 -1  4 0 40  6 0 40  4 0.01 40  6 0.01 40} {
        section "IPv$v: all queues, [expr {100*$fcs}]% of the frames with a wrong FCS[expr {$nic >= 0 ? ", other frames" : ""}]" {
            net_up $v nic $nic
            retry 15 400 1600
            bad_fcs $fcs
            start_rings
            run_rings "network" 4 [expr {3000 + $v}] 2
            check_net "all queues"
            if {!$fcs} { expect "frames lost" [overflows] 0 }
            if {$fcs && ![counter 0 19]} { fail "no bad frame" }
        }
    }

    section "speed of WRITEs in one direction" {
        set speeds {}
        foreach v {4 6} {
            net_up $v
            ring 0 1 WRITE 0 4096 4
            fill 0 $::SRC 16384 77
            link_clear
            wr [node 0 0x102c] 1024
            completion "speed" 0 1
            check "speed" 1 $::WDST 16384 77
            set gbit [expr {1024*4096*8.0*$::mhz/[lindex [link_stat 0] 4]/1000}]
            lappend speeds [format %.2f $gbit]
            # 10 Gbit/s: 4096 of about 4200 bytes are data
            if {$gbit < 9.6 || $gbit > 9.9} { fail "[format %.2f $gbit] Gbit/s of data" }
        }
    }
    puts "       $speeds Gbit/s of data (IPv4, IPv6) on 10 Gbit/s"

    # 50 cycles for each beat of 64 bytes: 1 Gbit/s
    foreach {v obey pfc what} {
        4 0 0 "without flow control"  6 0 0 "without flow control"
        4 0 1 "the sender ignores pause requests"
        4 1 1 "with flow control"     6 1 1 "with flow control"
    } {
        section "IPv$v: slow receivers, $what" {
            net_up $v obey $obey pfc $pfc nic 40
            retry 15 4000 8000
            start_rings
            slow 50
            run_rings "slow receivers" 3 [expr {4000 + $v}] 1
            set lost [overflows]
            set ask [lindex [wire_stat 0] 4]
            set paused [expr {[lindex [wire_stat 0] 5] + [lindex [wire_stat 1] 5]}]
            check_net "slow receivers"
            if {($lost == 0) != ($obey && $pfc)} { fail "$lost frames lost" }
            if {($ask > 0) != $pfc || ($paused > 0) != $obey} { fail "$ask cycles with a pause request, $paused cycles paused" }
            # full speed again
            slow 0
            foreach qp {1 2 3 4} { works "fast again" $qp }
        }
    }

    # Packets sent twice together with flow control once stopped both sides for good. The core now
    # drops received packets when it took none for a while.
    foreach {v pfc copy hold loss} {4 1 0 0 0  6 1 0 0 0.01  4 1 0 0 0.05  4 0 0.1 0 0  6 0 0.05 0.05 0.01
            4 1 0.1 0 0  6 1 0.05 0.05 0  4 1 0.05 0.05 0.01  6 1 0.2 0 0} {
        section "IPv$v, full load from both sides, flow control [expr {$pfc ? "on" : "off"}]: [expr {100*$copy}]% twice, [expr {100*$hold}]% held back, [expr {100*$loss}]% lost" {
            net_up $v obey $pfc pfc $pfc nic 40
            retry 15 100 400
            start_rings
            loss $loss $loss
            array set ::late_cfg [list hold $hold copy $copy delay 9 full 0]
            late_write
            run_rings "full load" 5 [expr {5000 + $v}] 2
            set lost [overflows]
            check_net "full load"
            if {$pfc} { expect "frames lost" $lost 0 }
            incr stall [expr {[counter 0 26] + [counter 1 26]}]
        }
    }
    puts "       $::net_roce RoCE frames, $::net_other other frames, $stall packets dropped because the core took none"
}
