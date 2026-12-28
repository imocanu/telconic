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
| Drops the payload of refused requests | `rtl/engine/telconic_roce_sq_gate.sv` |
| Limits packets in flight, error state of the QPs | `rtl/engine/roce/telconic_roce_flow.sv` |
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

### Step 4: error completions and QP error state

Before this step the core gave up silently, and requests waiting for the dead connection
blocked all other QPs.

A QP now fails when the other side does not answer the last attempt, or refuses a request
with a NAK that is not about a lost packet. Then:

- Every signaled request that is not finished completes with an error, in order. The first
  one carries the reason.
- Later requests complete with an error at once. Other QPs continue.
- Received packets for this QP are dropped.
- Writing the QP context again ends the error state. A context with state 5 (error) stops a
  QP on purpose. Both also end the requests that are still in flight.

Changes in the RoCE core (marked `telconic:` in the sources):

- When it gives up, or when a QP context is written, it removes the requests of the QP from
  its retransmission list and reports each of them. The list was never emptied before, so a
  QP could not be used again after a failure.
- An ACK now counts only if its PSN belongs to a request in flight. Before, any late or
  repeated ACK finished the oldest request. In a test with one late ACK, the next READ was
  reported as finished without its data.
- One ACK can finish several WRITEs and SENDs, so a lost ACK no longer needs a timeout if
  another one follows. An ACK never finishes a READ.
- The number of attempts and the timeouts are inputs.

Also fixed: QPs from 128 up shared entries of the flow control with QPs 0 to 127.

Timing: the first AS02MC04 build missed timing by 0.019 ns in the PTP clock of a port, which
now corrects its time in two clock cycles instead of one. Result after place and route: 71% of
the LUTs, timing met with a margin of 0.011 ns. The next steps will need more timing work.
VCU118, synthesis only and before the PTP change: 10% of the LUTs, estimated margin 0.584 ns.

New registers:

| Register | Use |
|---|---|
| `0x0058` `RETRY_CFG` | attempts and timeouts, for all QPs |
| `0x0080`-`0x009C` `QP_ERR[0..7]` | one bit per QP: in the error state |
| `CQ_POP` bits 8:1 | reason of an error, see below |
| `STATUS` bit 10 | a QP is in the error state |
| Counter 23 | QPs that failed, without those stopped by software |

| Reason | Meaning |
|---|---|
| 1 | request not supported |
| 2 | no answer from the other side |
| 3 | the other side refused the request |
| 4 | the QP failed earlier, or software stopped it |
| 5 | received message longer than its buffer |

## Using it from software

1. Set the local address, the neighbor entry and, if wanted, the memory regions.
2. Write the QP context, then the connection. The QP context empties the receive queue.
3. Post receive buffers (DMA addresses) before the other side sends.
4. Post requests to the SQ.
5. Read `CQ_POP` until `CQ_COUNT` is 0. After an entry with the `received` bit, read `CQ_LEN`.

Buffers are used in the order they were posted, so software keeps its own list per QP.

To use a QP again after an error:

1. Wait until all its signaled requests have completed. If the last request was not signaled,
   post one more that is.
2. Write the QP context and the connection with new PSNs, on both sides.
3. Post the receive buffers again. The old ones are dropped without a completion.

A failure without a signaled request gives no completion and no interrupt. It only shows in
`QP_ERR`.

## Tests

`tb/rdma/run.sh` connects two RDMA blocks back to back in the Vivado simulator, with the real
core. It takes about two minutes. Every packet on the link is checked, including its ICRC.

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
| 16 | dead connection: errors in order, another QP continues, new QP setup, second failure |
| 17, 18 | lost ACK between others; answers later than the timeout |
| 19 | request refused by the other side |
| 20 | QP stopped, or set up again, with requests in flight |
| 21, 22 | READ that stops halfway; lost READ in front of an acknowledged WRITE |
| `s` after the number | the same with random stalls on the link |

`tb/cc/run.sh` tests the transmit pacer on its own: rates, order and content of the packets.

Nothing has run on a real card yet.

## Known limits

- IPv4 only, 4096-byte path MTU. The retransmission buffer covers 4 QPs.
- SEND: no immediate data and no messages without data. There is no RNR NAK, so a sender
  finds out about a missing buffer only through its timeout: about 0.6 ms for the first three
  attempts, about 40 ms for the later ones.
- With the default settings a QP fails after about 0.4 seconds without an answer. If more
  than 16 of its packets are waiting, requests for other QPs wait behind them until then.
- If the answer to a READ is lost and a later WRITE or SEND of the same QP is acknowledged, the
  READ cannot be repeated and the QP fails. Software can avoid this by waiting for the READ.
  Planned together with step 6.
- A READ that directly follows a WRITE to the same remote address may return the old data.
- The ICRC logic handles up to 32 Gbit/s in each direction, for both ports together.
- The remote key (`r_key`) of incoming requests is not checked. Any connected host can use
  every memory region, and any host address while the regions are off (`MR_CTRL` = 0).

## Next steps

RTL, in the suggested order:

| Step | Why |
|---|---|
| 5. Check `r_key` and give memory regions a protection domain | Needed before untrusted hosts can connect. |
| 6. Keep READ behind earlier WRITEs, and repeat a lost READ in front of later requests | RDMA software relies on this order. |
| 7. Immediate data and messages without data | Used by common RDMA software. |
| 8. Completion queues in host memory, more than one | Faster than reading registers, expected by the driver. |
| 9. Work queues in host memory with doorbells | Same reason, for the SQ and RQ. |
| 10. RNR NAK, IPv6, smaller path MTU, retransmission for more QPs | Works with more networks and other RDMA cards. |

After that:

| Step | Why |
|---|---|
| 11. Linux RDMA driver (`ib_device`) and user library | Lets standard RDMA programs use the card. |
| 12. Test on a card against another RDMA card | Simulation only shows telconic talking to itself. |
