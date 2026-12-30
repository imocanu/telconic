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
| Completion queues in host memory | `rtl/rdma/telconic_cq_host.sv` |
| Work queues in host memory | `rtl/rdma/telconic_wq_host.sv` |
| Retransmission buffer | `rtl/rdma/telconic_retrans_mem.sv` |
| Splits work requests into packets | `rtl/engine/telconic_roce_req_split.sv` |
| Drops the payload of refused requests | `rtl/engine/telconic_roce_sq_gate.sv` |
| Limits packets in flight, error state of the QPs | `rtl/engine/roce/telconic_roce_flow.sv` |
| ICRC check (receive) and insert (transmit) | `rtl/engine/telconic_roce_icrc_check.sv`, `telconic_roce_icrc_insert.sv` |
| IPv6 headers to IPv4 for the core, and back | `rtl/engine/telconic_roce_ip6_rx.sv`, `telconic_roce_ip6_tx.sv` |
| Receive queues, filter in front of the core | `rtl/engine/telconic_roce_rq.sv` |
| Removes immediate data, fills packets without data | `rtl/engine/telconic_roce_rx_adjust.sv` |
| Connects the core to telconic | `rtl/engine/telconic_roce_bridge.sv` |
| RoCE core (C++, Vitis HLS) | `hls/` |
| Congestion control (DCQCN), transmit pacer | `rtl/cc/` |
| Test benches | `tb/rdma/`, `tb/cc/`, `tb/net/` |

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

### Step 6: READs together with other requests

Step 5 (`r_key` check) comes later; the functional steps go first.

Before this step, READs on a busy connection were not reliable. Two of the problems showed up
without a single lost packet:

- **ACKs overtook READ data.** The core sent the ACK of a WRITE before the data of an earlier
  READ. The other side then dropped that data and the READ hung. ACKs now stay behind it.
- **Sending and answering READs at the same time could stop the card.** Data for outgoing
  WRITEs blocked the data of READ responses, which had to go first. The two now have their own
  buffers in `telconic_dma_client`.
- **Data could go to the wrong place.** Incoming WRITEs and READ responses of one QP shared an
  address entry, and the core chose the order of packets and of their data separately. Every
  READ packet now gets its address from the list of open requests, and there is one order for
  packets and data.

New behaviour:

- A lost READ is sent again as soon as an answer to something behind it arrives, without
  waiting for the timeout. WRITEs and SENDs that the other side already has are not repeated.
- Only progress restarts the timeout. A READ whose data never arrives therefore fails, also if
  other requests of the QP are acknowledged.
- A READ returns the data of all WRITEs and SENDs before it. The core counts its host writes
  and passes the count with each READ; host memory is read only when they are done. Before,
  this depended on timing. No test showed old data, before or after the change.

Result on the AS02MC04 after place and route: 72% of the LUTs, timing met with a margin of
0.025 ns.
VCU118, synthesis only: 10% of the LUTs, estimated margin 0.584 ns.

### Step 7: immediate data and messages without data

**Immediate data** is a 32-bit value that travels with a message and arrives in its
completion.

- Two new requests: WRITE with immediate (SQ opcode 3) and SEND with immediate (4). The value
  goes into `SQ[6]`.
- A WRITE with immediate also takes a receive buffer on the other side. The buffer stays empty
  (its address and length are not used); the completion has the number of bytes written.
  Without a buffer the last packet is dropped and the sender repeats it, like a SEND.
- The core sends the value. On the receiving side `telconic_roce_rq` stores it with the
  buffer, and `telconic_roce_rx_adjust` removes it before the core sees the packet.

**Messages without data**: WRITE, READ and SEND now accept length 0. Their addresses are not
used, and memory regions do not matter for them.

Problems found on the way, all fixed:

- A WRITE without data from any remote host stopped the core for good.
- A READ without data got no answer, and the two sides then counted packets differently.
- A SEND without data is shorter than the shortest Ethernet frame. The bytes that the
  Ethernet MAC adds would have made its ICRC look wrong; the ICRC check now removes them.
- Packets with a length that does not fit their opcode are dropped and counted as unsupported.

New registers:

| Register | Use |
|---|---|
| `0x030C` `CQ_IMM` | immediate data, of the entry read last with `CQ_POP` |

The value is valid if the opcode of a received message is 3 or 5 (SEND), or 9 or 11 (WRITE).

Result on the AS02MC04 after place and route: 75% of the LUTs, timing met with a margin of
0.008 ns. The first build missed it by 0.010 ns in the PTP clock of a port, which now limits
its correction in a separate clock cycle.
VCU118, synthesis only: 11% of the LUTs, estimated margin 0.584 ns.

### Less space on the AS02MC04

Steps 8 to 10 need room, so the RDMA block was made smaller. No feature changed.

- The core keeps the requests that may have to be sent again in a table with 2000 entries.
  The table read as 0 after a reset, which took a register for each entry and each field.
  It no longer does. An entry is always written before something points to it, and the
  pointers are still reset.
- Also fixed: a reset did not clear the number of packets in flight. A QP that had some at
  that moment could send fewer packets afterwards, and after a few resets none at all.

| | Before | After |
|---|---|---|
| AS02MC04, LUTs after place and route | 122,657 (75%) | 95,354 (59%) |
| AS02MC04, registers | 194,836 | 172,307 |
| AS02MC04, timing margin | 0.008 ns | 0.030 ns |
| VCU118, LUTs, synthesis only | 126,699 (11%) | 98,340 (8%) |

VCU118: estimated margin 0.584 ns, as before.

### Step 8: completion queues in host memory

Before this step all completions went through one queue of 64 entries that software had to
read through registers.

- There are 15 more queues, 1 to 15, each a ring in host memory with 2 to 32768 entries.
  Software finds new entries by reading its own memory.
- Each QP has one queue for its own requests and one for received messages (`CQ_MAP`). The
  default is queue 0, the one behind the registers, so existing software works as before.
- Every queue has its own interrupt number. Software arms a queue and gets one interrupt when
  there is an entry that it has not read. The interrupt comes after the entry is written.
- A full queue never overwrites an entry that was not read. It loses the completion, sets a
  flag and takes no more entries until software sets it up again. The other queues continue.

One entry has 16 bytes, little endian:

| Word | Content |
|---|---|
| 0 | the same as `CQ_POP` |
| 1 | bytes received |
| 2 | immediate data |
| 3 | bit 31: phase, 1 in the first pass through the ring, 0 in the second, and so on; bits 15:0: number of the entry |

New registers:

| Register | Use |
|---|---|
| `0x0310` `CQ_MAP` | the two queues of a QP |
| `0x0C00` + 32*n `CQ[n]` | address, size, interrupt number, entries read and arm (`DB`), `STATUS` |
| `CAPS2` bits 23:20 | log2 of the number of queues |
| Counter 24 | completions lost: queue full or not enabled |

Result on the AS02MC04 after place and route: 96,840 LUTs (60%), 8 more block RAMs (232, 64%),
timing met with a margin of 0.041 ns.
VCU118, synthesis only: 8% of the LUTs, estimated margin 0.584 ns.

### Step 9: work queues in host memory

Before this step software wrote every request and every receive buffer through registers: a
status read and 5 to 8 writes for each.

- QPs 0 to 15 can each have a ring for requests (SQ) and a ring for receive buffers (RQ) in
  host memory, with 2 to 32768 entries.
- Software writes entries to the ring, then one register (`DB`, the doorbell) with the number
  of entries written so far. One doorbell can cover many entries.
- The card reads up to 4 entries at once, with up to 4 reads in flight for all SQs and 4 for
  all RQs. Queues take turns.
- SQ and RQ entries are read independently. Requests that wait for the other side never hold
  up the receive buffers.
- The card holds 16 receive buffers per QP. It reads more from the ring when at least 4 of
  these places are free, so software can post more than 16.
- A failed read, or a doorbell more than a full ring ahead, stops only that queue and sets
  its error flag. The entries of the failed read are not used.
- The registers still work, also at the same time for other QPs.

SQ entry, 32 bytes, little endian:

| Word | Content |
|---|---|
| 0 | bits 4:0: opcode as in `SQ[0]`; bit 8: signal, ask for a completion |
| 1 | immediate data |
| 2, 3 | local DMA address |
| 4, 5 | remote address |
| 6 | bytes |
| 7 | 0 |

RQ entry, 16 bytes: words 0 and 1 are the DMA address, word 2 the size in bytes, word 3 is 0.

New registers:

| Register | Use |
|---|---|
| `0x1000` + 32*n `SQ_RING[n]` | requests of QP n: address, size, `DB`, `STATUS` |
| `0x1200` + 32*n `RQ_RING[n]` | receive buffers of QP n, the same |
| `CAPS2` bits 27:24 | log2 of the number of QPs with these queues |
| Counter 25 | queues stopped by an error |

Result on the AS02MC04 after place and route: 100,690 LUTs (62%), no more block RAMs, timing met
with a margin of 0.009 ns. Place and route with a target that is 0.1 ns stricter
(`vivado/tighten.tcl`) raised it to 0.070 ns. Builds differ: another one with
the same target reached 0.153 ns.
VCU118, synthesis only: 9% of the LUTs, estimated margin 0.584 ns.

### Step 10a: IPv6

The RoCE core is built for IPv4. A build for IPv6 would have lost IPv4, so the core stays as it
is and the headers are changed around it.

- Receive: after the ICRC check, the IPv6 header is replaced by an IPv4 header.
- Transmit: for a connection over IPv6 the core gets the address 240.6.0.QP, which no real host
  can have. Its packets get the IPv6 header with the address stored for the QP, then the ICRC.
- Every connection chooses for itself: an address above 32 bits means IPv6. IPv4 and IPv6
  connections work at the same time.
- The ICRC logic knows the IPv6 fields that routers may change (traffic class, flow label, hop
  limit).
- CNPs and DCQCN work over IPv6 too.

There are no new registers. `CTRL` bit 1 enables IPv6, `LOCAL_IP6` is the own address, and each
destination needs an entry in `NEIGH` with the IPv6 bit.

Result on the AS02MC04 after place and route: 102,581 LUTs (63%), no more block RAMs, timing met
with a margin of 0.102 ns.
VCU118, synthesis only: 9% of the LUTs, estimated margin 0.584 ns.

### First run on real hardware: K7-480T, and a deadlock

The K7-480T card (Kintex-7, `boards/k7_480t`) has no network port. It runs a loop test instead: two
RDMA blocks in the FPGA, connected through a link that can lose and damage packets, each with a
small host memory. The test is controlled over JTAG.

The first run found a bug that the benches had missed. With lost packets, one side could stop
sending for good, usually without an error. It needed WRITEs and READs from one side, requests
from the other side at the same time, and queues that never ran empty; then it took about
80,000 packets on average.

- Cause: after a loss, the retransmitter of the core waited until its packets were taken. The
  function that takes them was waiting itself, because the retransmitter did not accept the
  next new request.
- Fix: that function now has 32 credits for new requests, and the queues to the retransmitter
  have room for all of them. It never waits in the middle of a request any more.
- `tb/loop/run.sh` now has this traffic, with the loss patterns that stopped the core soonest.

Result on the card, at 100 MHz, after the fix: 27 million requests (about 104 GB) over IPv4 and
IPv6, with 0, 0.1 and 1% of the packets lost and the same share damaged; no wrong byte. Another
145 million packets with 1 to 12% lost ran without a hang or a failed QP. One direction carries
12.5 Gbit/s of data at this clock.

What this does not show: Ethernet, PCIe, the 250 MHz clock of the network cards, and other
vendors' RDMA cards.

The fix on the AS02MC04 after place and route: 102,703 LUTs (63%), no more block RAMs, timing met
with a margin of 0.177 ns.

### More tests on the K7-480T, and data at address 0

The card test now has seven more parts, A1 to A7, for the features that had only run in
simulation: queues in host memory, immediate data, memory regions, dead connections, resets,
and random requests (see [Tests](#tests)). A1 to A6 passed at once. A7 found a second bug in the
RoCE core.

After a lost packet, a part of a WRITE could go to address 0 of the host memory. The sender got
a normal completion. With memory regions on, the write was blocked and counted (counter 17), but
the data was missing at its real place too.

- Cause: every READ request that the core accepted also set the address of the next WRITE
  packet of its QP to 0. In order this does no harm, because a WRITE starts with a new address.
  But a READ that is repeated after a loss can arrive between the packets of a WRITE.
- Fix: a READ request leaves this address as it is.
- `tb/loop/run.sh` part 5 has WRITEs of three packets and READs on one QP, with lost packets. All
  six runs failed before the fix.

Result on the card after the fix: all parts pass. A7 ran for 30 minutes: 66 million random
requests, 178 million packets, 4.3 million of them lost or damaged, no error.

The AS02MC04 with this fix after place and route: 102,681 LUTs (63%), no more block RAMs, timing
met with a margin of 0.125 ns.

### Congestion control and packets out of order on the K7-480T

The link between the two RDMA blocks can now also mark packets like a congested switch, hold
packets back so that others overtake them, and send packets twice. Two new parts of the card
test use this:

- B1: every mark is counted and answered; each step of the DCQCN rate, down and up, has exactly
  the calculated value; the rate measured on the link is within 2% of the one that was set, from
  100 Mbit/s to 10 Gbit/s; after congestion the queues return to full speed.
- B2: all kinds of requests with up to 100% of the packets delayed or sent twice, and random
  requests with everything at once: 1.5 million requests, 226,000 packets held back, 247,000 sent
  twice, no error.

No bug in the RTL was fixed for this, but B2 showed a limit of the core. When it cannot send, it
soon stops receiving too. If this happens on both sides, and the network between them keeps all
packets and is full, both waited for each other for good. On the card this took between 4,000 and
1 million packets, with long packets from both sides and 1 to 20% of them sent twice.

- Without PFC this does not happen: the receive FIFO in `telconic_net_shim` drops packets when it
  is full, so the other side can send again. The link has the same behaviour as an option now, and
  B2 uses it.
- With PFC on both sides the network keeps all packets, and the same stop happened. It is
  fixed, see the next section.

### Ethernet between the two ends on the K7-480T

The loop test can now put the real network block, `telconic_net_shim`, at both ends, with a
10 Gbit/s Ethernet wire between them on its own clock (156.25 MHz). The wire can damage frames
and obey PFC pause requests. Frames that are not RoCE run at the same time, take the way of the
NIC core, and are checked byte by byte. The new part B5 of the card test uses this.

- All requests work over IPv4 and IPv6, with and without VLAN tags. Every other frame arrives
  unchanged and in order. A missing neighbor entry or a wrong VLAN stops only the QP that needs it.
- WRITEs in one direction carry 9.7 Gbit/s of data on 10 Gbit/s.
- Slow receivers without PFC: the receive FIFO drops packets, they are repeated, the data is
  right. With PFC and a sender that obeys it, no packet is lost.

The stop found by B2 also happened with PFC on both sides, but only when packets arrived twice.
Lost and damaged frames, very short timeouts and slow receivers did not cause it, in 8 to 10
seconds of full load each.

It is fixed: `telconic_roce_icrc_check`, which stores every packet in front of the core, now sees
when the core took nothing for 8192 cycles (33 us at 250 MHz). It then drops the packets that
arrive, until the stored ones are gone. The other side can send again, so it also receives again,
and the dropped packets are repeated like lost ones. Counter 26 counts them.

On the card the case that stopped after 15 rounds of requests now ran for 60 seconds (1,869
rounds, 20 million frames), and a harder one with loss and slow receivers for 40 seconds. Four such
cases are part of B5. AS02MC04 after place and route: 102,522 LUTs (63%), 232 block RAMs, timing met
with a margin of 0.105 ns.

The clock of the wire comes from the same oscillator as the other clock, so this is not a full
test of the clock crossings.

### Slow host memory and stalls on the K7-480T

The host memory of the loop test answered at once until now. It can now wait a random time before
every read and write (up to 160 us), and sometimes stop for up to 10 ms. The link can stop too, also
in the middle of a packet, here for up to 1.3 ms. The new part B3 of the card test uses this with
all requests, all queues, SENDs, lost packets, Ethernet with and without PFC, and random requests.

- No error was found in the RTL. One run had 5.3 million requests, 5,353 stalls of the memory and
  61,150 of the link. All data was right, no QP failed, and the full speed came back afterwards.
- Memory that only takes long, up to 20 us for every transfer, causes no dropped or repeated packets.
- When the memory or the link stops for 1.3 ms, the receive side drops packets (counter 26) and they
  are repeated: 2.5% of all packets with one stop of a memory per 450 requests, 4.2% with one stop
  of the link per 120 requests.

The memory does one read and one write at a time and in order, so this does not test answers out of
order. That needs the PCIe DMA engine.

## Using it from software

1. Set the local address (IPv4, IPv6 or both), the neighbor entries and, if wanted, the memory
   regions.
2. Write the QP context, then the connection. The QP context empties the receive queue.
3. Post receive buffers (DMA addresses) before the other side sends. A WRITE with immediate
   needs one too.
4. Post requests to the SQ.
5. Read `CQ_POP` until `CQ_COUNT` is 0. After an entry with the `received` bit, read `CQ_LEN`
   and, if its opcode has immediate data, `CQ_IMM`.

Buffers are used in the order they were posted, so software keeps its own list per QP.

To use a completion queue in host memory:

1. Clear the ring. Write its address to `BASE_LO` and `BASE_HI`, then `CTRL`.
2. Write `CQ_MAP` before the QP is used.
3. The next entry is new if its phase bit is right. Read word 3 first, then the others.
4. Write the number of entries read so far to `DB`, before the ring is full. To wait for an
   interrupt, set the arm bit in the same write. Entries that came in between raise it at
   once.
5. Before the memory is freed, write 0 to `CTRL` and wait until `STATUS` is not busy.

To use work queues in host memory:

1. Write the QP context and the connection first.
2. Write the address of the ring to `BASE_LO` and `BASE_HI`, then `CTRL`.
3. Write entries, make sure they are in memory, then write `DB`. The ring is full when the
   entries written are a full ring ahead of the count in `STATUS`. Completions tell the same
   without a register read: an entry can be used again when its request has completed.
4. Do not post receive buffers for the same QP through the registers as well.
5. Before the memory is freed, or the QP context is written again, write 0 to `CTRL` and wait
   until `STATUS` is not busy. Entries that were not handed on by then are dropped.

To use a QP again after an error:

1. Wait until all its signaled requests have completed. If the last request was not signaled,
   post one more that is.
2. Write the QP context and the connection with new PSNs, on both sides.
3. Post the receive buffers again. The old ones are dropped without a completion.

A failure without a signaled request gives no completion and no interrupt. It only shows in
`QP_ERR`.

## Tests

`tb/rdma/run.sh` connects two RDMA blocks back to back in the Vivado simulator, with the real
core. It takes about 20 minutes. Every packet on the link is checked, including its ICRC.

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
| 21 | READ that stops halfway |
| 22 | lost READs in front of acknowledged WRITEs |
| 23, 27 | READ of data just written, with slow host memory |
| 24 | READs and WRITEs mixed, nothing lost: nothing may be repeated |
| 25 | READ and WRITE in opposite directions on one QP |
| 26 | READ data never arrives, WRITEs are acknowledged |
| 28 | WRITE, READ and SEND without data |
| 29 | WRITE and SEND with immediate, 0 bytes to 100 KB |
| 30 | the same with lost packets, a late buffer, and packets with wrong lengths |
| 31 | random mix of all requests on two QPs, also with lost packets |
| 32 | reset with requests in flight, three times |
| 33 | the tests of the other parts with queues in host memory, small rings, slow host memory |
| 34 | interrupts of these queues |
| 35 | full queue, queue not enabled, errors, reset |
| 36 | random requests with queues in host memory and lost packets |
| 37 | the tests of the other parts with work queues in host memory, small rings |
| 38 | 40 receive buffers with one doorbell; one QP in host memory, one in registers |
| 39 | failed read, wrong doorbell, queue stopped at different times |
| 40 | random requests with all queues in host memory and lost packets |
| 41 | requests on both sides that wait for receive buffers, new QP setup, reset |
| 42 | packets of every length: WRITE, READ, SEND, immediate data |
| 43 | marked packets are answered with CNPs, on both QPs |
| `v` after the number | the same over IPv6; the link changes flow label and hop limit like a router |
| `m` after the number | the same with QP 1 over IPv6 and QP 2 over IPv4 |
| `s` after the number | the same with random stalls on the link |
| `n` after the number | the same with the narrower staging RAM of a card with 256-bit PCIe (AS02MC04) |

`tb/cc/run.sh` tests the transmit pacer on its own: rates, order and content of the packets.

`tb/net/run.sh` tests the network shim, IPv4 and IPv6: Ethernet header, neighbor table, VLAN, QoS,
and which frames go to the NIC core.

`tb/loop/run.sh` tests the design for the K7-480T card (`boards/k7_480t`) before it goes to the
card: its host memory, the link that loses packets, and work queues that are always full, with
requests from both sides, long WRITEs mixed with READs, and packets out of order, sent twice
and marked, the network blocks with other frames, slow receivers and PFC, and two full links that
lose nothing, slow memories and a link that stops. It takes about 15 minutes.

On the K7-480T card itself, over JTAG:

```bash
vivado/project.sh --board k7_480t --rdma --bitstream --no-gui
vivado -mode batch -source boards/k7_480t/loop_test.tcl -tclargs \
    -load vivado/projects/k7_480t-rdma/telconic_k7_480t-rdma.runs/impl_1/telconic_k7_480t.bit
```

This loads the FPGA only; the flash of the card stays as it is. The card needs a fan. Without
`-load` the test uses the design that is already in the FPGA. `-tests` selects parts, for example
`-tests A2,A5`:

| Part | What it tests |
|---|---|
| `basic` | WRITE, READ and SEND of 1 to 65535 bytes, any alignment, request rings with lost packets, speed (`-seconds`: length of each long run) |
| `A1` | completion queues in host memory: full, exactly full, arming, numbers that wrap |
| `A2` | receive buffers and SENDs from rings in both directions, up to 5% lost and 5% damaged; buffer too small or too late; queue errors |
| `A3` | WRITE and SEND with immediate, 0 to 65400 bytes, 10% lost; requests without data |
| `A4` | memory regions: other addresses, limits, direction, switched off, order |
| `A5` | one QP or the whole link does not answer; new setup afterwards; default timeouts |
| `A6` | 200 resets, and 200 new setups of one QP, in the middle of traffic |
| `A7` | random requests, sizes, addresses and losses on 4 QPs from both sides, for `-minutes`. Only runs when it is named. |
| `B1` | congestion control: marks, CNPs and the time between them, each step of the rate, speed on the link, all queues with marked and lost packets |
| `B2` | packets out of order, sent twice and up to 0.3 ms late; also with lost, damaged and marked packets; random requests |
| `B3` | slow host memory, memory that stops for up to 10 ms, link for up to 1.3 ms, also with lost packets, Ethernet and random requests; speed afterwards |
| `B5` | Ethernet and the network blocks: VLAN, neighbors, frames of the NIC, wrong FCS, slow receivers with and without PFC, full load with PFC and packets sent twice, speed |

A7 prints the seed of a round that fails; `-tests A7 -seed <n> -minutes 0` repeats it.

No network card with telconic has run yet.

## Known limits

- 4096-byte path MTU. The retransmission buffer covers 4 QPs.
- One IPv4 and one IPv6 address. IPv6 extension headers are not supported; such packets go to the
  NIC core. The flow label is always 0.
- There is no RNR NAK, so the sender of a SEND or a WRITE with immediate finds out about a
  missing buffer only through its timeout: about 0.6 ms for the first three attempts, about
  40 ms for the later ones.
- With the default settings a QP fails after about 0.4 seconds without an answer. If more
  than 16 of its packets are waiting, requests for other QPs wait behind them until then.
- If a memory region blocks a WRITE with immediate, the receiver still gets a completion
  without an error. Only counter 17 shows it.
- All completions pass through one place. If software does not read queue 0 and it is full,
  the queues in host memory wait too.
- The core stops receiving when it cannot send. If that lasts longer than 33 us (at 250 MHz),
  received packets are dropped and must be repeated, also with PFC. Counter 26 shows it.
- PFC on the AS02MC04 works in one direction only: the card asks others to pause (`pfc_en`, off
  after a reset), but its MAC ignores pause requests from others (`cfg_rx_pfc_en` is 0). So a
  slow receiver on the other side still loses packets.
- With the default settings a rate that was lowered by congestion control ends 1 Mbit/s below
  the line rate, because of rounding.
- ACKs wait behind READ data for all QPs, so long READs delay the completion of WRITEs.
- The ICRC logic handles up to 32 Gbit/s in each direction, for both ports together.
- The remote key (`r_key`) of incoming requests is not checked. Any connected host can use
  every memory region, and any host address while the regions are off (`MR_CTRL` = 0).

## Next steps

RTL, in the suggested order:

| Step | Why |
|---|---|
| 10b. RNR NAK | The sender learns at once that a receive buffer is missing, without a timeout. Other RDMA cards use it. |
| 10c. Smaller path MTU | Networks without jumbo frames. |
| 10d. Retransmission for more than 4 QPs | More connections. Needs a copy of all packets in flight, so block RAM sets the limit. |
| 5. Check `r_key` and give memory regions a protection domain | Needed before untrusted hosts can connect. |

After that:

| Step | Why |
|---|---|
| 11. Linux RDMA driver (`ib_device`) and user library | Lets standard RDMA programs use the card. |
| 12. Test on a card against another RDMA card | Simulation only shows telconic talking to itself. |
