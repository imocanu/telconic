# RDMA and RoCEv2: what is done and what comes next

This file records the RDMA work in telconic step by step: what was added, why, how it was
tested, and what is still missing. The RTL comes first. The Linux RDMA driver follows once
the RTL steps below are finished.

## How it fits together

```
registers ── QP context, connection, SQ, RQ ──┐          ┌── CQ ── registers, interrupt
                                              v          │
network ─ DCQCN ─ ICRC check ─ receive queue check ─ RoCE core ─ ICRC insert ─ DCQCN ─ network
                                              │          ^
                       receive buffer address │          │ payload
                                              v          │
                     memory regions ─────── DMA client ──┴── host memory
```

| Part | File |
|---|---|
| Registers (map in the file header) | `rtl/rdma/telconic_rdma_regs.sv` |
| Top of the RDMA block | `rtl/rdma/telconic_rdma.sv` |
| Host memory reads and writes | `rtl/rdma/telconic_dma_client.sv` |
| Memory region check and translation | `rtl/rdma/telconic_mr_xlate.sv` |
| Completions wait for their data | `rtl/rdma/telconic_cq_fence.sv` |
| Retransmission buffer | `rtl/rdma/telconic_retrans_mem.sv` |
| Splits work requests into packets | `rtl/engine/telconic_roce_req_split.sv` |
| ICRC check (receive) and insert (transmit) | `rtl/engine/telconic_roce_icrc_check.sv`, `telconic_roce_icrc_insert.sv` |
| Receive queues, filter in front of the core | `rtl/engine/telconic_roce_rq.sv` |
| Connects the core to telconic | `rtl/engine/telconic_roce_bridge.sv` |
| RoCE core (C++, Vitis HLS) | `hls/` |
| Congestion control (DCQCN), transmit pacer | `rtl/cc/` |
| Test benches | `tb/rdma/`, `tb/cc/` |

## Done

### Step 1: several packets in flight

The DMA client reads and writes several 4 KB chunks at the same time. Because of that a
completion could overtake its data, so `telconic_cq_fence` holds every completion until the
data before it is in host memory.

### Step 2: RoCE core, WRITE and READ

- Added the RoCE core that was missing (ETH Zurich `fpga-network-stack`, BSD license) and the
  `--rdma` option of `vivado/project.sh` that builds it.
- The core needs one request per packet. `telconic_roce_req_split` does that, and refuses
  unsupported requests with an error completion.
- Fixed the connection to the core: swapped local and remote address, position of the remote
  IP address, completions read one bit off, READ completions before the last data.
- Replaced the ICRC insert module. The old one sent a wrong ICRC when its output was stalled.
- Added the ICRC check for received packets. A damaged packet reached host memory before.

### Step 3: receive queues for SEND

- `telconic_roce_rq` adds a receive queue with 16 buffers to each of the QPs 0 to 15.
- A received message gets the next buffer. Its completion has the `received` bit set and
  comes with the number of bytes (`CQ_LEN`).
- The core acknowledges a SEND even if there is no buffer for it. The check in front of the
  core therefore drops a SEND without a buffer, and the sender repeats it.
- A message longer than its buffer completes with an error. Nothing is written behind the
  buffer.
- Requests with an opcode the core does not know are dropped. They would have stopped the
  core for good, so any remote host could have done that.
- Changed the core in one place: a repeated SEND is acknowledged again, like a repeated WRITE.
  Before, one lost ACK left the sender without a completion.

- Timing: this step no longer fit the AS02MC04 at 250 MHz. The transmit pacer now uses one
  shared adder for all its token buckets instead of one per QP, and there are more register
  stages in the pacer, the flow control and the register writes. The rates are the same as
  before (`tb/cc/run.sh`). Result after place and route: 70% of the LUTs, timing met with a
  margin of 0.056 ns.

New registers:

| Register | Use |
|---|---|
| `0x0240`-`0x024C`, `0x0250` | `RQ[0..3]`, `RQ_COMMIT`: post a receive buffer |
| `0x0308` `CQ_LEN` | bytes received, of the entry read last with `CQ_POP` |
| `STATUS` bits 3 and 9 | space for a buffer; buffer refused (queue full, or QP without a queue) |
| `CAPS2` bits 10, 15:12, 19:16 | receive queues present, log2 of the QPs and of the buffers per QP |
| Counters 20, 21, 22 | SENDs dropped without a buffer, unsupported packets dropped, messages longer than the buffer |

## Using it from software

1. Set the local address, the neighbor entry and, if wanted, the memory regions.
2. Write the QP context, then the connection. The QP context empties the receive queue.
3. Post receive buffers (DMA addresses) before the other side sends.
4. Post requests to the SQ.
5. Read `CQ_POP` until `CQ_COUNT` is 0. After an entry with the `received` bit, read `CQ_LEN`.

Buffers are used in the order they were posted, so software keeps its own list per QP.

## Tests

`tb/rdma/run.sh` connects two RDMA blocks back to back in the Vivado simulator, with the real
core. It takes about 80 seconds. Every packet on the link is checked, including its ICRC.

| Parts | What they test |
|---|---|
| 0, 1 | WRITE and READ, 4 bytes to 100 KB, unaligned, PSN wrap |
| 2 | several requests on two QPs, refused requests |
| 3 to 8 | WRITE and READ with lost and damaged packets |
| 9 | memory regions |
| 10 | SEND, 1 byte to 100 KB, mixed with WRITE and READ |
| 11 | order of messages on two QPs, message too long, full queue, new QP setup |
| 12 | SEND before its buffer was posted |
| 13, 14 | SEND with lost packets and a lost ACK |
| 15 | unknown opcode |
| `s` after the number | the same with random stalls on the link |

`tb/cc/run.sh` tests the transmit pacer on its own: rates, order and content of the packets.

Nothing has run on a real card yet.

## Known limits

- IPv4 only, 4096-byte path MTU. The retransmission buffer covers 4 QPs.
- SEND: no immediate data and no messages without data. There is no RNR NAK, so a sender
  finds out about a missing buffer only through its timeout: about 0.6 ms for the first three
  attempts, about 40 ms for the later ones.
- After 12 attempts the core gives up without a completion. Software needs its own timeout.
- A READ that directly follows a WRITE to the same remote address may return the old data.
- The ICRC logic handles up to 32 Gbit/s in each direction, for both ports together.
- The remote key (`r_key`) of incoming requests is not checked. Any connected host can use
  every memory region, and any host address while the regions are off (`MR_CTRL` = 0).

## Next steps

RTL, in the suggested order:

| Step | Why |
|---|---|
| 4. Error completions when the core gives up, and a QP error state | A driver must learn that a connection is dead. |
| 5. Check `r_key` and give memory regions a protection domain | Needed before untrusted hosts can connect. |
| 6. Keep READ behind earlier WRITEs | RDMA software relies on this order. |
| 7. Immediate data and messages without data | Used by common RDMA software. |
| 8. Completion queues in host memory, more than one | Faster than reading registers, expected by the driver. |
| 9. Work queues in host memory with doorbells | Same reason, for the SQ and RQ. |
| 10. RNR NAK, IPv6, smaller path MTU, retransmission for more QPs | Works with more networks and other RDMA cards. |

After that:

| Step | Why |
|---|---|
| 11. Linux RDMA driver (`ib_device`) and user library | Lets standard RDMA programs use the card. |
| 12. Test on a card against another RDMA card | Simulation only shows telconic talking to itself. |
