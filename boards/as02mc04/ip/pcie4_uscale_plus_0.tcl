# SPDX-License-Identifier: MIT
# telconic: derived from taxi/src/cndm/board/AS02MC04/fpga/ip/pcie4_uscale_plus_0.tcl (Copyright (c) FPGA Ninja, LLC)
#
# PCIe Gen3 x8 hard IP: 256 bits at 250 MHz, one 16 MB BAR, 32 MSI vectors

create_ip -name pcie4_uscale_plus -vendor xilinx.com -library ip -module_name pcie4_uscale_plus_0

set_property -dict [list \
    CONFIG.PL_LINK_CAP_MAX_LINK_SPEED {8.0_GT/s} \
    CONFIG.PL_LINK_CAP_MAX_LINK_WIDTH {X8} \
    CONFIG.AXISTEN_IF_RC_STRADDLE {false} \
    CONFIG.axisten_if_enable_client_tag {true} \
    CONFIG.axisten_if_width {256_bit} \
    CONFIG.extended_tag_field {true} \
    CONFIG.pf0_dev_cap_max_payload {1024_bytes} \
    CONFIG.axisten_freq {250} \
    CONFIG.PF0_Use_Class_Code_Lookup_Assistant {false} \
    CONFIG.PF0_DEVICE_ID {C001} \
    CONFIG.PF0_SUBSYSTEM_ID {0009} \
    CONFIG.PF0_SUBSYSTEM_VENDOR_ID {1ded} \
    CONFIG.pf0_bar0_64bit {true} \
    CONFIG.pf0_bar0_prefetchable {true} \
    CONFIG.pf0_bar0_scale {Megabytes} \
    CONFIG.pf0_bar0_size {16} \
    CONFIG.pf0_msi_enabled {true} \
    CONFIG.PF0_MSI_CAP_MULTIMSGCAP {32_vectors} \
    CONFIG.en_msi_per_vec_masking {true} \
    CONFIG.vendor_id {1234} \
    CONFIG.mode_selection {Advanced} \
    CONFIG.en_gt_selection {true} \
    CONFIG.select_quad {GTY_Quad_225} \
] [get_ips pcie4_uscale_plus_0]

# class 020000, Ethernet controller: PF0_CLASS_CODE itself is read-only
set_property -dict [list \
    CONFIG.pf0_class_code_base {02} \
    CONFIG.pf0_class_code_sub {00} \
    CONFIG.pf0_class_code_interface {00} \
] [get_ips pcie4_uscale_plus_0]
