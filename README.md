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

    🔌 MAC ─► classifier ─┬─► NIC core ──────────────► PCIe DMA ─► 🖥️ Host
                          └─► RoCE path ─► DCQCN ─► RoCE engine ─┘

## ⚙️ Status

> ⚠️ First RTL version: not yet linted, simulated or tested on hardware.

## 📄 License

CERN-OHL-S-2.0. Includes renamed code from [taxi / Corundum](https://github.com/fpganinja/taxi)
and [Coyote](https://github.com/fpgasystems/Coyote). See `THIRD_PARTY.md`.
