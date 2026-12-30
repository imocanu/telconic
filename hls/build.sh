#!/usr/bin/env bash
# SPDX-License-Identifier: CERN-OHL-S-2.0
#
# Generate the RoCEv2 core (Verilog) for an FPGA part with Vitis HLS; takes one
# to two minutes. Needs vitis-run on PATH.
#
#   hls/build.sh <part>
#
# The Verilog goes to hls/build/<part>/verilog. Nothing is done if it is newer
# than the sources.

set -eo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
part=${1:?usage: hls/build.sh <part>}
out=$here/build/$part

if [ -e "$out/verilog/telconic_rocev2_ip.v" ] && [ -z "$(find "$here/src" "$here/config" \
        "$here/build.tcl" -newer "$out/verilog/telconic_rocev2_ip.v" -print -quit)" ]; then
    echo "RoCE core for $part is up to date"
    exit 0
fi
command -v vitis-run >/dev/null || { echo "vitis-run not found: source the Vitis settings64.sh" >&2; exit 1; }

mkdir -p "$out"
cd "$out"
echo "Generating the RoCE core for $part (log: $out/hls.log)"

# Debian and Ubuntu keep some system headers and libraries in this directory
multi=/usr/lib/x86_64-linux-gnu
if [ -d "$multi" ]; then
    export LIBRARY_PATH=$multi${LIBRARY_PATH:+:$LIBRARY_PATH}
    export C_INCLUDE_PATH=/usr/include/x86_64-linux-gnu${C_INCLUDE_PATH:+:$C_INCLUDE_PATH}
    export CPLUS_INCLUDE_PATH=/usr/include/x86_64-linux-gnu${CPLUS_INCLUDE_PATH:+:$CPLUS_INCLUDE_PATH}
fi

# clock period in ns: the 7 series is too slow for 250 MHz
case $part in
    xc7*) period=8 ;;
    *)    period=4 ;;
esac
export TELCONIC_HLS_DIR=$here TELCONIC_HLS_PART=$part TELCONIC_HLS_PERIOD=$period
if ! vitis-run --mode hls --tcl "$here/build.tcl" >hls.log 2>&1; then
    grep '^ERROR' hls.log >&2 || tail -n 20 hls.log >&2
    exit 1
fi

# copied last, so a failed run is never taken for a finished one
rm -rf verilog.new verilog
cp -r prj/s1/syn/verilog verilog.new
mv verilog.new verilog
echo "Done: $out/verilog"
