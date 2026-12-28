#!/usr/bin/env bash
# SPDX-License-Identifier: CERN-OHL-S-2.0
#
# Run the transmit pacer bench in xsim. Needs the Vivado tools on PATH.
# PACER=<file> tests another version of the module.

set -eo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
rtl=$here/../../rtl
pacer=$(realpath "${PACER:-$rtl/cc/telconic_tx_pacer.sv}")

mkdir -p "$here/build"
cd "$here/build"
xvlog --nolog -sv "$rtl/telconic_pkg.sv" "$rtl/lib/axis/telconic_axis_if.sv" \
    "$rtl/lib/axis/telconic_axis_register.sv" "$pacer" "$here/tb_telconic_tx_pacer.sv" >comp.txt \
    || { grep ERROR comp.txt; exit 1; }
xelab --nolog --timescale 1ns/1ps -s tb tb_telconic_tx_pacer >elab.txt || { grep ERROR elab.txt; exit 1; }
xsim tb --nolog --runall | grep -v '^\*\|^ *\*\*' | tee sim.txt
grep -q '^PASS$' sim.txt
