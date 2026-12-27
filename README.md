<h1 align="center">🌐 telconic</h1>

<p align="center">
  <b>Open-source FPGA SmartNIC with hardware RoCEv2 RDMA for telco and data-center networks</b>
</p>

<p align="center">
  <img src="https://img.shields.io/badge/HDL-SystemVerilog-blue" alt="SystemVerilog">
  <img src="https://img.shields.io/badge/NIC-RoCEv2%20RDMA-purple" alt="RoCEv2">
  <img src="https://img.shields.io/badge/Ethernet-25G-orange" alt="25G Ethernet">
  <img src="https://img.shields.io/badge/FPGA-AMD%20UltraScale%2B-red" alt="FPGA">
  <img src="https://img.shields.io/badge/license-CERN--OHL--S--2.0-green" alt="License">
  <img src="https://img.shields.io/badge/status-early%20RTL-yellow" alt="Status">
</p>

---

## 🖥️ Highlights

- 🖥️ **Ethernet NIC core**: PCIe DMA, PTP timestamping, Linux netdev interface
- 🔗 **RoCEv2 RDMA in hardware**: WRITE, READ and SEND move data host-to-host without the CPU
- 🔀 **802.1Q VLAN**: tagged and untagged RoCE traffic, VLAN priority for PFC
- 🌍 **IPv4 and IPv6**: RoCEv2 over both IP versions
- 📶 **DCQCN congestion control**: CNPs (with ICRC) generated in hardware and per-QP rate pacing
- 🎚️ **QoS marking**: configurable DSCP and ECN (ECT) on transmitted packets
- 🔌 **25G Ethernet**: per-port MAC interface, with RoCE and NIC traffic sharing the link
- ⚙️ **Modular SystemVerilog RTL**: separate `nic/`, `net/`, `rdma/`, `cc/` and `engine/` blocks, all in one tree (one HLS RoCE core aside)

## 🔄 Architecture

<p align="center">
  <img src="docs/block_diagram.svg" alt="Block diagram of the main telconic modules">
</p>

## 🎛️ Supported boards

| Board | `--board` | FPGA | PCIe | Ethernet | Bitstream |
|---|---|---|---|---|---|
| AMD VCU118 (default) | `vcu118` | `xcvu9p-flga2104-2L-e` | Gen3 x16 | 2 × 25G | no, synthesis only |
| Alibaba AS02MC04 | `as02mc04` | `xcku3p-ffvb676-1-e` | Gen3 x8 | 2 × 25G (SFP28) | yes, not yet tested on the card |

The VCU118 has no pinout, PCIe IP or MAC yet.

```bash
vivado/project.sh --board as02mc04
```

This creates or updates the Vivado project in `vivado/projects/as02mc04` and opens it.
Add `--synth` to synthesize first, `--bitstream` to also place, route and write the
bitstream, `--no-gui` to skip the GUI. The bitstream ends up in
`vivado/projects/<board>/telconic_<board>.runs/impl_1` (`.bit` for JTAG, `.bin` for the
configuration flash), the reports in `vivado/reports/<board>`.

On the AS02MC04, the I2C buses (SFP modules, EEPROM) and flash access from the host are
not connected yet, the links run at 25G without FEC, and the MACs send PFC pause frames
but do not react to received ones.

The RTL in `rtl/` is shared. To add a board, copy a directory in `boards/` and edit its
`board.tcl`; the settings are described in `vivado/board.tcl`.

## 🐧 Linux driver

`driver/telconic` is a network driver for the Ethernet NIC. It needs Linux 6.12 or newer
and the kernel headers.

```bash
make -C driver/telconic
sudo modprobe ptp
sudo insmod driver/telconic/telconic.ko
```

Each port becomes a network interface with checksum offload, PTP hardware timestamps and
a PTP clock, and drop counters (`ethtool -S`). Limits:

- The largest MTU is 4078 bytes, and each port has one queue in each direction.
- The link always shows as up, because the hardware does not report the link state.
- MAC addresses are random unless you set them.
- RDMA is not supported yet.

## ⚙️ Status

> ⚠️ Early RTL: checked in simulation, not yet tested on hardware. The driver was tested in a virtual machine against the simulated RTL.

## 📄 License

CERN-OHL-S-2.0. Includes renamed code from [taxi / Corundum](https://github.com/fpganinja/taxi)
and [Coyote](https://github.com/fpgasystems/Coyote). The Linux driver is under the
GPL. See `THIRD_PARTY.md`.
