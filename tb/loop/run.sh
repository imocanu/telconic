#!/usr/bin/env bash
# SPDX-License-Identifier: CERN-OHL-S-2.0
#
# Bench of the RDMA loop test for the K7-480T card (boards/k7_480t), in xsim. Generates
# the RoCE core for that FPGA first if needed. Needs the Vivado and Vitis tools on PATH.

set -eo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
root=$here/../..
part=xc7k480tffg1156-2

"$root/hls/build.sh" "$part"

files() {
    local d f
    d=$(dirname "$1")
    while read -r f; do
        case $f in
            "") ;;
            *.f) files "$d/$f" ;;
            *) realpath "$d/$f" ;;
        esac
    done <"$1"
}
mapfile -t src < <(for f in lib/lib.f common/common.f rdma/rdma.f net/net.f cc/cc.f engine/engine_hls.f engine/engine.f; do
    files "$root/rtl/$f"; done | awk '!seen[$0]++')

mkdir -p "$here/build"
cd "$here/build"
if [ ! xsim.dir/core -nt "$root/hls/build/$part/verilog" ]; then
    xvlog --nolog --work core "$root/hls/build/$part/verilog"/*.v >core.txt || { grep ERROR core.txt; exit 1; }
fi
compile() { # <snapshot> [options]
    local s=$1
    shift
    xvlog --nolog -sv -d TELCONIC_ROCE_HLS "$@" -i "$root/rtl/engine/roce" "$root/rtl/telconic_pkg.sv" "${src[@]}" \
        "$root"/boards/k7_480t/telconic_loop_*.sv "$here/tb_telconic_loop.sv" >rtl.txt || { grep ERROR rtl.txt; exit 1; }
    xelab --nolog -L core --mt 8 --timescale 1ns/1ps -s "$s" tb_telconic_loop >elab.txt || { grep ERROR elab.txt; exit 1; }
}
compile tb
compile tb_short -d SHORT_LINK
# IPv4 and IPv6, every part in its own directory, all at the same time
# part 4 with the loss patterns that once stopped the core soonest
runs=$(echo {4,6}-{0,1,2,3} {4,6}-4-{5,9,11,14} {4,6}-5-{1,2,3} {4,6}-6-{1,2,3,4,5} {4,6}-7-{1,2,3} {4,6}-short-{3,4})
for r in $runs; do
    rm -rf "run$r"
    mkdir "run$r"
    cp -r xsim.dir "run$r/"
    ip=0
    if [ "${r%%-*}" = 6 ]; then ip=1; fi
    IFS=- read -r _ part seed <<<"$r"
    sim=tb
    args=(packets=4000)
    if [ "$part" = short ]; then
        # both links full, nothing lost on them, packets sent twice
        sim=tb_short
        part=4
        args=(packets=3000 both len=4096 loss=0 copy=20000)
    fi
    (cd "run$r" && timeout 1800 xsim "$sim" --nolog --runall --testplusarg "ip=$ip" --testplusarg "part=$part" \
        --testplusarg "seed=${seed:-1}" $(printf -- '--testplusarg %s ' "${args[@]}") >sim.txt 2>&1) &
done
wait
status=0
for r in $runs; do
    echo "=== IPv${r%%-*} part ${r#*-}"
    grep -E '^( *ok |FAIL|ERROR|Fatal|Error|PASS)' "run$r/sim.txt" || true
    grep -q '^PASS$' "run$r/sim.txt" || status=1
done
if [ $status = 0 ]; then echo "all parts passed"; else echo "some parts FAILED"; fi
exit $status
