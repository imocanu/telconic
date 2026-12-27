#!/usr/bin/env bash
# SPDX-License-Identifier: CERN-OHL-S-2.0
#
# Run the completion credit bench of the PCIe DMA read engine in xsim, for both
# PCIe data widths and for the normal and the smallest credit limit.
# Needs xvlog, xelab and xsim on PATH. Usage: tb/dma/run.sh [build directory]
# RD_SV=<file> tests another version of telconic_dma_if_pcie_us_rd.sv.

set -eo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
lib="$here/../../rtl/lib"
build=${1:-$here/build}
rd_sv=$(realpath "${RD_SV:-$lib/dma/telconic_dma_if_pcie_us_rd.sv}")
top=tb_telconic_dma_if_pcie_us_rd

mkdir -p "$build"
cd "$build"
xvlog -sv --nolog "$lib/axis/telconic_axis_if.sv" "$lib/dma/telconic_dma_desc_if.sv" \
    "$lib/dma/telconic_dma_ram_if.sv" "$rd_sv" "$here/$top.sv"

# each configuration in its own directory, all at the same time
run() {
    mkdir -p "run_$1_$2"
    cd "run_$1_$2"
    rm -f sim.txt
    xelab --nolog --mt off --timescale 1ns/1ps --generic_top "DATA_W=$1" \
        --generic_top "CPLH_FC_LIMIT=$2" --lib work=../xsim.dir/work "work.$top" -s tb >elab.txt 2>&1 \
        || { cat elab.txt; return 1; }
    timeout 300 xsim tb --nolog --runall >sim.txt 2>&1
}

configs=("256 512" "256 128" "512 512" "512 128")
for c in "${configs[@]}"; do
    # shellcheck disable=SC2086
    run $c &
done
wait

status=0
for c in "${configs[@]}"; do
    read -r width limit <<<"$c"
    out="run_${width}_$limit/sim.txt"
    echo "=== $width-bit interface, $limit header and $((limit*4)) data credits"
    grep -E '^(max read|  +[^* ]|ERROR|FAIL|Fatal|PASS)' "$out" || true
    grep -q '^PASS$' "$out" || status=1
done
if [ "$status" = 0 ]; then echo "all runs passed"; else echo "some runs FAILED"; fi
exit $status
