# SPDX-License-Identifier: CERN-OHL-S-2.0
#
# Generate the RoCEv2 core telconic_rocev2_ip. Run by build.sh in the build
# directory, with TELCONIC_HLS_DIR, TELCONIC_HLS_PART and TELCONIC_HLS_PERIOD (ns) set.

set here $::env(TELCONIC_HLS_DIR)

open_project -reset prj
open_solution -reset s1
set_part $::env(TELCONIC_HLS_PART)
create_clock -period $::env(TELCONIC_HLS_PERIOD) -name default
set_clock_uncertainty 27% default

# the core's top function gets the module name that the RTL expects
set_top telconic_rocev2_ip
set flags "-I$here/config -Drocev2_top=telconic_rocev2_ip"
foreach f {
    axi_utils ipv4/ipv4_utils ipv4/ipv4 ipv6/ipv6 udp/udp crc/crc
    ib_transport_protocol/ib_utils ib_transport_protocol/ib_transport_protocol
    rocev2/rocev2
} {
    add_files $here/src/$f.cpp -cflags $flags
}

config_rtl -reset all -reset_level low
csynth_design
exit
