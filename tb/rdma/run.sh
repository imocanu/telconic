#!/usr/bin/env bash
# SPDX-License-Identifier: CERN-OHL-S-2.0
#
# Run the RDMA bench (two telconic_rdma blocks back to back) in xsim. Generates
# the RoCE core first if needed. Needs the Vivado and Vitis tools on PATH.
# Usage: tb/rdma/run.sh [xsim options, e.g. --testplusarg show]
# PARTS="0 3s" runs only these parts (see tb_telconic_rdma.sv).

set -eo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
root=$here/../..
part=${PART:-xcku3p-ffvb676-1-e}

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
mapfile -t src < <(for f in lib/lib.f common/common.f rdma/rdma.f cc/cc.f engine/engine_hls.f engine/engine.f; do
    files "$root/rtl/$f"; done | awk '!seen[$0]++')

mkdir -p "$here/build"
cd "$here/build"
# the core rarely changes, so it is compiled into its own library once
if [ ! xsim.dir/core -nt "$root/hls/build/$part/verilog" ]; then
    xvlog --nolog --work core "$root/hls/build/$part/verilog"/*.v >core.txt || { grep ERROR core.txt; exit 1; }
fi
xvlog --nolog -sv -d TELCONIC_ROCE_HLS -i "$root/rtl/engine/roce" "$root/rtl/telconic_pkg.sv" \
    "${src[@]}" "$here/tb_node.sv" "$here/tb_telconic_rdma.sv" >rtl.txt || { grep ERROR rtl.txt; exit 1; }
xelab --nolog -L core --mt 8 --timescale 1ns/1ps -s tb tb_telconic_rdma >elab.txt || { grep ERROR elab.txt; exit 1; }
# every part in its own directory, all at the same time; s: with link stalls, n: with
# the narrow staging RAM of a card with 256-bit PCIe, v: over IPv6, m: QP 1 over IPv6 and
# QP 2 over IPv4
parts=${PARTS:-0 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21 22 23 24 25 26 27 28 29 30 31 32 33 34 35 36 37 38 39 40 41 42 43 0s 1s 2s 9s 10s 11s 16s 18s 21s 22s 23s 24s 25s 28s 29s 30s 31s 32s 33s 35s 36s 37s 38s 39s 40s 41s 0n 1n 10n 23n 29n 31n 33n 35n 37n 38n 39n 40n 41n 0v 1v 2v 3v 6v 8v 10v 14v 15v 16v 21v 22v 25v 28v 29v 30v 31v 36v 40v 41v 42v 43v 10sv 29sv 31sv 40sv 42sv 31nv 40nv 2m 16m 31m 36m 40m 43m 31sm 42s 43s}
if [[ $parts == *n* ]]; then
    xelab --nolog -L core --mt 8 --timescale 1ns/1ps --generic_top SEG_B=32 -s tbn tb_telconic_rdma >elabn.txt || { grep ERROR elabn.txt; exit 1; }
fi
for p in $parts; do
    args=(--testplusarg "part=${p%%[a-z]*}")
    snap=tb
    if [[ $p == *s* ]]; then args+=(--testplusarg stall); fi
    if [[ $p == *n* ]]; then snap=tbn; fi
    if [[ $p == *v* ]]; then args+=(--testplusarg ip=1); fi
    if [[ $p == *m* ]]; then args+=(--testplusarg ip=2); fi
    rm -rf "part$p"
    mkdir "part$p"
    cp -r xsim.dir "part$p/"
    (cd "part$p" && timeout 600 xsim $snap --nolog --runall "${args[@]}" "$@" >sim.txt 2>&1) &
done
wait

status=0
for p in $parts; do
    echo "=== part $p"
    grep -E '^( *ok |FAIL|ERROR|Fatal|Error|PASS|  [a-z0-9]|[0-9]+ and)' "part$p/sim.txt" || true
    grep -q '^PASS$' "part$p/sim.txt" || status=1
done
if [ $status = 0 ]; then echo "all parts passed"; else echo "some parts FAILED"; fi
exit $status
