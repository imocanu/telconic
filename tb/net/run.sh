#!/usr/bin/env bash
# SPDX-License-Identifier: CERN-OHL-S-2.0
#
# Run the network shim bench in xsim. Needs the Vivado tools on PATH.

set -eo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
rtl=$here/../../rtl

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
mapfile -t src < <(for f in lib/lib.f common/common.f net/net.f; do files "$rtl/$f"; done | awk '!seen[$0]++')

mkdir -p "$here/build"
cd "$here/build"
xvlog --nolog -sv "$rtl/telconic_pkg.sv" "${src[@]}" "$here/tb_telconic_net_shim.sv" >comp.txt \
    || { grep ERROR comp.txt; exit 1; }
xelab --nolog --mt 4 --timescale 1ns/1ps -s tb tb_telconic_net_shim >elab.txt || { grep ERROR elab.txt; exit 1; }
xsim tb --nolog --runall | grep -v '^\*\|^ *\*\*' | tee sim.txt
grep -q '^PASS$' sim.txt
