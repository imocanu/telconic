# telconic roadmap

Candidate features for future telconic patches, collected in December 2026.
Each item notes where the idea comes from and how well it fits the current
design.

## Current feature set

- Corundum-micro based NIC core with a PCIe (UltraScale) wrapper
- RoCEv2 RDMA engine with go-back-N retransmission and ICRC check (`hls/`, `--rdma` builds)
- VLAN insert/strip and classification
- IPv4 and IPv6 (RDMA: IPv4 only)
- DCQCN congestion control (ECN marking, CNP generation, TX pacing)
- Memory region table with bounds check and address translation (`rtl/rdma/telconic_mr_xlate.sv`)
- Completion queue interrupt
- PFC pause generation from the RoCE RX FIFO level
- Several packets (NIC) and DMA chunks (RDMA) in flight per direction
- TX/RX checksum offload for TCP, UDP and other Internet checksums
- Drop and error counters per NIC port and for the RoCE RX FIFO
- Block RAM option for `telconic_sync_fifo`

## Features from other projects

| Feature | Where it exists | Fit for telconic |
|---|---|---|
| Multiple queues with RSS (Toeplitz hash spreading flows across CPU cores) | Corundum (full version), OpenNIC (AMD QDMA) | Good. telconic uses Corundum-micro, which has a single queue path. |
| Per-packet PTP hardware timestamps | Corundum | Good. `rtl/lib/ptp` is already vendored, and timestamps are needed by several items below. |
| TCP/IP offload stack | Coyote | Large. A second transport next to RoCE. |
| Virtual memory with a TLB (page-based MR translation) | Coyote | Medium. Replaces the flat base/length MR table. |
| Multi-tenancy, partial reconfiguration of user logic, multi-threading | [Coyote v2](https://arxiv.org/abs/2504.21538) | Large. Shell-level redesign. |
| Compute in the RDMA data path (lookaside or streaming kernels) | RecoNIC, StRoM | Medium. Needs a user-logic port on the RDMA engine. |
| Collective offload (allreduce, broadcast) over RDMA | ACCL / ACCL+ | Large. Depends on multiple QPs and DMA'd CQs. |
| Completion queues written to host memory by DMA | Coyote, ERNIC | Medium. Today CQ entries are read through registers. |
| Delay-based congestion control (Swift/Timely style) or INT-based (HPCC) | Research NICs | Medium. Delay-based needs PTP timestamps. DCQCN stays the default. |
| Selective retransmission instead of go-back-N | IRN research, UET | Medium. Changes the retransmission module. |
| RDMA receive queue (incoming SEND) | Coyote, ERNIC | Medium. The data of an incoming SEND is discarded today. |
| RoCE core for IPv6 | fpga-network-stack | Small to medium. The core has an IPv6 mode; the ICRC logic handles IPv4 only. |
| Linux RDMA driver (`ib_device`) | Coyote, ERNIC | Large. Today software uses the RDMA registers directly. |

## New in telecom and networking

| Feature | What it is | Fit for telconic |
|---|---|---|
| PTP telecom profile G.8275.1 plus SyncE | Layer-2 PTP timing used for 5G fronthaul. Timebeat puts the DU-to-RU accuracy budget at about ±130 ns ([Timebeat](https://www.timebeat.app/industries/o-ran)). | Good start, built on PTP timestamps. SyncE also needs a recovered clock on the board, so it is partly outside the RTL. |
| O-RAN 7.2x fronthaul over eCPRI | Carries radio IQ samples between DU and RU. NIC-side work: parse eCPRI, steer by eAxC ID, optionally block-floating-point IQ compression ([O-RAN SC docs](https://docs.o-ran-sc.org/projects/o-ran-sc-o-du-phy/en/latest/Transport-Layer-and-ORAN-Fronthaul-Protocol-Implementation_fh.html)). | Medium. The classifier already parses VLAN and EtherType, so an eCPRI parser fits there. |
| 5G UPF offload (GTP-U) | GTP-U encap/decap, flow lookup, usage counting and rate policing in the NIC while UPF software keeps control ([DYNANIC](https://dyna-nic.com/5g-upf-acceleration/), [Napatech](https://www.napatech.com/support/resources/data-sheets/5g-user-plane-function-upf-offload/)). | Medium. GTP-U decap plus a flow table is a good first step. |
| SRv6 | IPv6 source routing, presented as a successor to GTP-U and used for network slicing ([ONF/P4 workshop](https://opennetworking.org/wp-content/uploads/2023/04/2023-P4-Workshop-Indepth-Walukiewicz.pdf)). | Good. Builds on the existing IPv6 parsing. |
| TSN for fronthaul (IEEE 802.1CM profile: Qbv time-aware shaping, Qbu frame preemption, CB frame replication) | Deterministic latency on shared Ethernet. | Medium. Qbv needs PTP time; the TX pacer in `rtl/cc/` is a starting point. |
| MACsec (IEEE 802.1AE) | Line-rate Ethernet encryption, common on telecom transport. | Large. Needs an AES-GCM core. |
| In-band telemetry (INT / IOAM) | Per-hop latency and queue data carried inside packets. | Medium. Also feeds HPCC-style congestion control. |
| Ultra Ethernet Transport (UET) | Spec 1.0 released June 2025: packets spread over many paths, out-of-order arrival, selective retransmission, no lossless PFC fabric required ([IP Infusion](https://www.ipinfusion.com/technology/ultra-ethernet/), [Eyes on Flash](https://eyesonflash.com/networking-for-si/ultra-ethernet-and-roce/)). | Large, aimed at AI data centers rather than carrier telecom. Closest step: selective retransmission plus a per-packet UDP source port so switches spread the load. |

## Suggested order

1. **PTP timestamps.** Mostly wiring the existing `rtl/lib/ptp`. Enables
   G.8275.1, TSN and delay-based congestion control.
2. **Multi-queue with RSS.** Standard NIC feature.
3. **Selective retransmission.** Better RDMA behavior under loss, and a step
   toward UET.
4. **Telecom parsing (GTP-U decap, eCPRI, SRv6).** Choose by target use case:
   5G core or fronthaul.

## Patch conventions

- Commit subjects start with `[telconic]`, for example
  `[telconic] net: add PTP TX/RX timestamps`.
- Apply exported patches with `git am --keep-non-patch` so the prefix is kept.

Content from the linked sources was rephrased for compliance with licensing
restrictions.
