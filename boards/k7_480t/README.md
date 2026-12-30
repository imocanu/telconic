# K7-480T card: RDMA loop test

A surplus card with a Kintex-7 XC7K480T, sold as "K7-480 development board" or "YZCA". Printed
board names: YPCB-00338-1P1 (Inspur) and YZCA-00338-104 (Celestica). It has no network port, so
it cannot be a network card. Here it tests the RDMA block in real hardware: two of them talk to
each other inside the FPGA, controlled over JTAG.

| File | |
|---|---|
| `telconic_k7_480t.sv` | top level: clocks (100 MHz, 156.25 MHz), reset, JTAG, LEDs |
| `telconic_loop_core.sv` | the two RDMA blocks and the registers of the test |
| `telconic_loop_host.sv` | takes the place of PCIe and host memory, 256 KB for each block |
| `telconic_loop_link.sv` | link that loses, damages, delays, copies and marks packets |
| `telconic_loop_net.sv` | the network blocks of both ends and what is between them |
| `telconic_loop_wire.sv` | Ethernet wire: 10 Gbit/s, wrong FCS, pause |
| `telconic_loop_nic.sv` | sends and checks frames that are not RoCE |
| `loop_net.tcl` | clock crossings of the test network |
| `loop_test.tcl` | the test, for Vivado |
| `loop_tests_a.tcl` | its parts A1 to A7 |
| `loop_tests_b.tcl` | its parts B1, B2, B3 and B5 |

[docs/RDMA.md](../../docs/RDMA.md#tests) shows how to build and run it. LEDs: red error, green
clock, yellow traffic.

Before you load anything:

- Check the board name. The pins in `board.xdc` are only right for the boards above.
- Pin AC24 resets the whole card when it is low. Every design must drive it high, and unused pins
  must be pulled up, as in `board.xdc`.
- The card has only a passive heatsink and needs a fan. The test stops above 90 C.
- Loading over JTAG does not change the flash.

On the card tested, the core voltage is 0.95 V. The timing is the same for the parts
`xc7k480tffg1156-2` and `xc7k480tiffg1156-2L`; a `-1` part would be too slow.
