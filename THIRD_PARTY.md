# Third-party sources in telconic

telconic contains copies of RTL, and a Linux driver, from three open-source projects. The copies were
renamed to telconic names (modules, interfaces, packages, files) and adapted to
build inside this project. The licenses of these projects require that the
original copyright and license notices stay with the code, so every copied
file keeps its original header, preceded by one line naming the source file.

| Project | Upstream | License | License text |
|---|---|---|---|
| taxi (FPGA Ninja, LLC), incl. Corundum-micro | https://github.com/fpganinja/taxi | CERN-OHL-S-2.0 (most files), MIT (`*_if.sv`, `*_tie*.sv`, `telconic_axis_null_src.sv`, the board files in `boards/as02mc04/`; each file states its license), GPL without a stated version (the Linux driver in `driver/telconic/`) | `licenses/CERN-OHL-S-2.0.txt`, `licenses/MIT-taxi.txt`, `licenses/GPL-2.0.txt` |
| Coyote (Systems Group, ETH Zurich) | https://github.com/fpgasystems/Coyote | MIT | `licenses/MIT-Coyote.md` |
| fpga-network-stack (Systems Group, ETH Zurich) | https://github.com/fpgasystems/fpga-network-stack | BSD 3-clause | in each file in `hls/src/` |

Copied from taxi at `cc70b27`, Coyote at `4f140fcf` and fpga-network-stack at
`f2be7870` (the version that Coyote uses).

**Consequence of CERN-OHL-S-2.0:** telconic as a whole is strongly reciprocal.
Anyone who receives the design (or a product made from it) is entitled to its
full source. telconic's own files are therefore also CERN-OHL-S-2.0, except
in `driver/telconic/`, which is GPL. The driver is a separate program that only
talks to the hardware through registers and memory.

## Renaming rules

| Upstream | telconic |
|---|---|
| `taxi_*` | `telconic_*` (in `rtl/lib/<area>/`) |
| `cndm_micro_*`, `cndm_*`, `CNDM_*` (Corundum-micro) | `telconic_nic_*`, `TELCONIC_NIC_*` (in `rtl/nic/`); `telconic_*`, `TELCONIC_*` in the driver |
| Coyote modules (`roce_stack`, `rdma_flow`, `rdma_mux_retrans`, `ack_gap_enforcer`, `sp_ram_nc`, `queue_meta`, `meta_queue`, `queue_stream`, `fifo`) | `telconic_roce_*` (in `rtl/engine/roce/`) |
| Coyote interfaces (`AXI4S`, `metaIntf`, ...) | `telconic_roce_axi4s`, `telconic_roce_metaintf`, ... |
| Coyote package `lynxTypes` (template) | `telconic_roce_pkg` (rendered with fixed values) |
| Xilinx `axis_data_fifo_*` IP | `telconic_roce_axis_fifo` (new, telconic) |
| HLS top function `rocev2_top` | `telconic_rocev2_ip` (renamed by `hls/build.tcl`; changes for ACK handling, READ order and repeat, immediate data, messages without data, failed QPs and the retry settings in `ib_transport_protocol/` are marked `telconic:`) |

## Not included

- Parts of the taxi Ethernet MAC that telconic does not use: 10G and 32-bit
  versions, separate MAC and PHY, USXGMII, statistics. The copied files still
  name these modules in branches that are never built.
- Board control (I2C) and flash access over PCIe (pyrite) of the AS02MC04.
- AMD IP (PCIe block, GTY transceivers). Vivado generates it from the scripts in
  `boards/as02mc04/ip/`.
- The board control (EEPROM, SFP modules), character device and support for kernels
  before 6.12 of the taxi Linux driver.

## Files

| telconic file | Source |
|---|---|
| rtl/nic/telconic_nic_core.sv | taxi/src/cndm/rtl/cndm_micro_core.sv |
| rtl/nic/telconic_nic_cmd_mbox.sv | taxi/src/cndm/rtl/cndm_micro_cmd_mbox.sv |
| rtl/nic/telconic_nic_dp_mgr.sv | taxi/src/cndm/rtl/cndm_micro_dp_mgr.sv |
| rtl/nic/telconic_nic_port.sv | taxi/src/cndm/rtl/cndm_micro_port.sv |
| rtl/nic/telconic_nic_rx.sv | taxi/src/cndm/rtl/cndm_micro_rx.sv |
| rtl/nic/telconic_nic_tx.sv | taxi/src/cndm/rtl/cndm_micro_tx.sv |
| rtl/nic/telconic_nic_queue_state.sv | taxi/src/cndm/rtl/cndm_micro_queue_state.sv |
| rtl/nic/telconic_nic_desc_rd.sv | taxi/src/cndm/rtl/cndm_micro_desc_rd.sv |
| rtl/nic/telconic_nic_cpl_wr.sv | taxi/src/cndm/rtl/cndm_micro_cpl_wr.sv |
| rtl/telconic_pcie_us.sv | taxi/src/cndm/rtl/cndm_micro_pcie_us.sv (modified) |
| rtl/lib/\<area\>/telconic_\<name\>.sv | taxi/src/\<area\>/rtl/taxi_\<name\>.sv (axis, axi, apb, dma, prim, sync, ptp, pcie, lfsr); `telconic_ptp_td_leaf.sv` is modified |
| rtl/lib/eth/telconic_\<name\>.sv | taxi/src/eth/rtl/taxi_\<name\>.sv, taxi/src/eth/rtl/us/taxi_\<name\>.sv |
| rtl/lib/hip/telconic_\<name\>.sv | taxi/src/hip/rtl/us/taxi_\<name\>.sv |
| constraints/telconic_\<name\>.tcl (except telconic_net_shim.tcl) | taxi/src/\<area\>/syn/vivado/taxi_\<name\>.tcl |
| boards/as02mc04/telconic_as02mc04.sv, telconic_as02mc04_core.sv | taxi/src/cndm/board/AS02MC04/fpga/rtl/fpga.sv, fpga_core.sv (modified) |
| boards/as02mc04/constraints/\<name\>.xdc | taxi/src/cndm/board/AS02MC04/fpga/syn/\<name\>.xdc |
| boards/as02mc04/ip/pcie4_uscale_plus_0.tcl | taxi/src/cndm/board/AS02MC04/fpga/ip/pcie4_uscale_plus_0.tcl (modified) |
| boards/as02mc04/ip/gty_25g.tcl | taxi/src/eth/rtl/us/taxi_eth_phy_25g_us_gty_25g_156.tcl (modified) |
| driver/telconic/telconic_\<name\>.c, .h (except telconic_stats.c) | taxi/src/cndm/modules/cndm/cndm_\<name\>.c, .h (modified) |
| hls/src/\<name\> | fpga-network-stack/hls/\<name\> |
| rtl/engine/roce/telconic_roce_axi_if.sv | Coyote/hw/hdl/pkg/axi_intf.sv |
| rtl/engine/roce/telconic_roce_meta_if.sv | Coyote/hw/hdl/pkg/lynx_intf.sv |
| rtl/engine/roce/telconic_roce_assert_macros.svh | Coyote/hw/hdl/pkg/assert_macros.svh |
| rtl/engine/roce/telconic_roce_pkg.sv | Coyote/hw/templates/common/lynx_pkg_tmplt.txt (rendered) |
| rtl/engine/roce/telconic_roce_stack.sv | Coyote/hw/hdl/network/rdma/roce_stack.sv (modified) |
| rtl/engine/roce/telconic_roce_flow.sv | Coyote/hw/hdl/network/rdma/rdma_flow.sv (modified) |
| rtl/engine/roce/telconic_roce_mux_retrans.sv | Coyote/hw/hdl/network/rdma/rdma_mux_retrans.sv |
| rtl/engine/roce/telconic_roce_ack_gap_enforcer.sv | Coyote/hw/hdl/network/rdma/ack_gap_enforcer.sv |
| rtl/engine/roce/telconic_roce_sp_ram_nc.sv | Coyote/hw/hdl/common/ram/sp_ram_nc.sv (modified) |
| rtl/engine/roce/telconic_roce_queue_meta.sv | Coyote/hw/hdl/common/queues/queue_meta.sv |
| rtl/engine/roce/telconic_roce_meta_queue.sv | Coyote/hw/hdl/common/queues/meta_queue.sv |
| rtl/engine/roce/telconic_roce_queue_stream.sv | Coyote/hw/hdl/common/queues/queue_stream.sv |
| rtl/engine/roce/telconic_roce_fifo.sv | Coyote/hw/hdl/common/queues/fifo.sv |

Rendered package values: VADDR_BITS 48, DEST_BITS 4, PMTU 4096 (host, card,
RDMA, TCP), N_OUTSTANDING 8, N_REGIONS 1, VITIS_HLS defined, EN_RDMA defined
(Coyote CMake defaults where they exist).

FIFO depths chosen for `telconic_roce_axis_fifo` (the Xilinx IP configuration
was not found for all of them): RX input 32 beats, retransmission data 512
beats, metadata queues 32 entries (as configured in Coyote).
