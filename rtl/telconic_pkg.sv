// SPDX-License-Identifier: CERN-OHL-S-2.0
/*
 * telconic: shared constants and types
 *
 * The RoCE engine boundary (telconic_roce_engine) uses only these types, so the
 * engine can be telconic_roce_stack (TELCONIC_ROCE_HLS) or the built-in
 * null engine without changing the rest of the design.
 */

`timescale 1ns / 1ps

package telconic_pkg;

    // RoCEv2 UDP destination port (IANA)
    localparam logic [15:0] ROCE_UDP_PORT = 16'd4791;

    // Path MTU used by the RoCE engine (RoCE stack PMTU_BYTES)
    localparam int PMTU_BYTES = 4096;

    // Largest single host DMA transfer issued by telconic_dma_client.
    // One slot of the client's staging RAM holds one chunk.
    localparam int CHUNK_BYTES = 4096;

    // RoCE engine datapath width (RoCE stack AXI_NET_BITS)
    localparam int NET_W = 512;

    // Ethernet header length (no VLAN)
    localparam int ETH_HDR_BYTES = 14;

    // SQ opcodes
    localparam logic [4:0] SQ_OP_READ  = 5'd0;
    localparam logic [4:0] SQ_OP_WRITE = 5'd1;
    localparam logic [4:0] SQ_OP_SEND  = 5'd2;
    localparam logic [4:0] SQ_OP_WRITE_IMM = 5'd3;      // with immediate data
    localparam logic [4:0] SQ_OP_SEND_IMM  = 5'd4;

    // QP context, bit-identical to telconic_roce_pkg::rdma_qp_ctx_t (184 bits)
    typedef struct packed {
        logic [47:0] vaddr;
        logic [31:0] r_key;
        logic [23:0] local_psn;
        logic [23:0] remote_psn;
        logic [23:0] qp_num;
        logic [31:0] new_state;
    } qp_ctx_t;

    // QP connection, bit-identical to telconic_roce_pkg::rdma_qp_conn_t (184 bits)
    typedef struct packed {
        logic [15:0]  remote_udp_port;
        logic [127:0] remote_ip_address;
        logic [23:0]  remote_qpn;
        logic [15:0]  local_qpn;
    } qp_conn_t;

    // Send queue work request (posted by software through registers)
    typedef struct packed {
        logic [4:0]  opcode;       // SQ_OP_*
        logic [15:0] qpn;          // local QP number
        logic        signal;       // request a completion
        logic [63:0] local_addr;   // local buffer, DMA address (MVP: pinned, vaddr == DMA addr)
        logic [63:0] remote_addr;  // remote virtual address
        logic [31:0] len;          // bytes
        logic [31:0] imm;          // immediate data, for SQ_OP_*_IMM
    } sq_wqe_t;

    // Receive queues: 2**RQ_QP_W QPs with 2**RQ_DEPTH_W buffers each
    localparam int RQ_QP_W = 4;
    localparam int RQ_DEPTH_W = 4;

    // Receive buffer for one incoming SEND or WRITE with immediate (posted by
    // software through registers)
    typedef struct packed {
        logic [15:0] qpn;          // local QP number
        logic [63:0] addr;         // DMA address
        logic [31:0] len;          // bytes
    } rq_wqe_t;

    // Work queues in host memory (telconic_wq_host): one SQ and one RQ for each of the
    // QPs 0 to 2**WQ_QP_W-1, entries per read, reads in flight 2**WQ_SLOT_W
    localparam int WQ_QP_W = RQ_QP_W;
    localparam int WQ_BURST = 4;
    localparam int WQ_SLOT_W = 2;
    localparam int WQ_SLOT_BYTES = 128;

    typedef struct packed {
        logic        error;        // stopped: read failed or wrong doorbell
        logic        busy;         // entries may still be read or handed on
        logic        enabled;
        logic [15:0] done;         // entries handed to the engine
    } wq_stat_t;

    // Counts the host writes of the engine
    localparam int WR_CNT_W = 22;

    // Memory request from the engine (host read or host write)
    typedef struct packed {
        logic [63:0] addr;
        logic [31:0] len;
        logic [15:0] qpn;
        logic        last;
        logic        no_buf;       // no host buffer (incoming SEND): discard the data
        logic        dma;          // DMA address posted by software: no region check
        logic        rd_done;      // last packet of a signaled READ
        logic [WR_CNT_W-1:0] fence; // READ response: host writes that must be done before
    } mem_req_t;

    // Completion queue entry, read by software from the CQ FIFO: bits [31:0] with
    // CQ_POP, the length with CQ_LEN, the immediate data with CQ_IMM
    typedef struct packed {
        logic [31:0] imm;          // recv: immediate data, if the opcode has some
        logic [31:0] len;          // recv: bytes received
        logic [4:0]  opcode;       // RoCE opcode reported by the engine
        logic [15:0] qpn;
        logic        error;        // request or message failed, see status
        logic        recv;         // incoming SEND or WRITE with immediate, not a request of the SQ
        logic [7:0]  status;       // with error: CQE_ST_*
        logic        last;
    } cqe_t;

    // Completion queues: 2**CQN_W, number 0 is the CQ FIFO, the others are in host
    // memory (telconic_cq_host)
    localparam int CQN_W = 4;

    typedef struct packed {
        logic        overflow;     // an entry was lost
        logic        armed;
        logic        busy;         // an entry may still be on its way to host memory
        logic        enabled;
        logic [15:0] done;         // entries written to host memory
    } cq_stat_t;

    // Why a request or a received message failed. The RoCE core uses the values
    // 2 to 4 (hls/src/.../retransmitter.hpp).
    localparam logic [7:0] CQE_ST_OK      = 8'd0;
    localparam logic [7:0] CQE_ST_INVALID = 8'd1;   // request not supported
    localparam logic [7:0] CQE_ST_RETRY   = 8'd2;   // the other side does not answer
    localparam logic [7:0] CQE_ST_REMOTE  = 8'd3;   // the other side refused the request
    localparam logic [7:0] CQE_ST_FLUSH   = 8'd4;   // the QP failed earlier, or was stopped
    localparam logic [7:0] CQE_ST_LEN     = 8'd5;   // message longer than its buffer

    // QPs of the RoCE core: 2**CORE_QP_W
    localparam int CORE_QP_W = 8;

    // Retransmission, in units of 256 clk cycles (about 1 us): register RETRY_CFG
    typedef struct packed {
        logic [15:0] time_later;   // timeout of the later attempts
        logic [11:0] time_first;   // timeout of the first three attempts
        logic [3:0]  attempts;     // then the QP fails
    } retry_cfg_t;

    // Retransmission buffer command (RoCE stack 96-bit mem cmd)
    typedef struct packed {
        logic [31:0] len;
        logic [63:0] addr;
    } rt_cmd_t;

    // -----------------------------------------------------------------------
    // Ethernet, IP and BTH
    // -----------------------------------------------------------------------

    localparam logic [15:0] ETH_TYPE_IPV4 = 16'h0800;
    localparam logic [15:0] ETH_TYPE_IPV6 = 16'h86DD;
    localparam logic [15:0] ETH_TYPE_VLAN = 16'h8100;   // 802.1Q TPID

    // Ethernet header with one 802.1Q tag
    localparam int ETH_VLAN_HDR_BYTES = 18;

    // IP header length (IPv4 without options, IPv6 without extension headers)
    localparam int IPV4_HDR_BYTES = 20;
    localparam int IPV6_HDR_BYTES = 40;
    localparam int UDP_HDR_BYTES = 8;

    // BTH opcodes used by telconic
    localparam logic [7:0] BTH_OP_CNP = 8'h81;          // RoCEv2 congestion notification

    // IP addresses
    //   IPv4: a.b.c.d stored as 32'haabbccdd
    //   IPv6: first address byte on the wire in bits [127:120]
    //   IPv4 in a 128-bit field: bits [31:0], upper bits zero

    // Neighbor table entry: next-hop IP address to destination MAC
    typedef struct packed {
        logic         valid;
        logic         v6;           // ip is an IPv6 address
        logic [127:0] ip;
        logic [47:0]  mac;          // 00:11:22:33:44:55 stored as 48'h001122334455
    } neigh_t;

    // Network configuration shared by the shim (quasi-static)
    typedef struct packed {
        logic         ipv4_en;      // accept/send RoCEv2 over IPv4
        logic         ipv6_en;      // accept/send RoCEv2 over IPv6
        logic [31:0]  local_ip;
        logic [127:0] local_ip6;
        logic [47:0]  local_mac;
        logic [11:0]  vlan_vid;
        logic [2:0]   vlan_pcp;
        logic         vlan_tx_en;   // tag transmitted RoCE frames
        logic         vlan_rx_filter; // tagged RX frames must carry vlan_vid
        logic         qos_en;       // rewrite DSCP/ECN of transmitted data packets
        logic [5:0]   dscp;
        logic [1:0]   ecn;          // 2'b10 = ECT(0)
        logic         pfc_en;       // send PFC pause for pfc_prio when the RoCE RX FIFO fills
        logic [2:0]   pfc_prio;
        logic [15:0]  pfc_xoff;     // pause at this RoCE RX FIFO fill level (bytes)
        logic [15:0]  pfc_xon;      // resume at or below this level (bytes)
    } net_cfg_t;

    // -----------------------------------------------------------------------
    // Congestion control (DCQCN)
    // -----------------------------------------------------------------------

    // rates in Mbit/s (= bits per microsecond)
    localparam int RATE_W = 20;
    // alpha in Q10 fixed point, 1024 = 1.0
    localparam int ALPHA_W = 11;
    localparam logic [ALPHA_W-1:0] ALPHA_ONE = 11'd1024;

    typedef struct packed {
        logic              np_en;        // notification point: send CNPs for CE-marked packets
        logic              rp_en;        // reaction point: DCQCN rate limiting
        logic [RATE_W-1:0] line_rate;
        logic [RATE_W-1:0] min_rate;
        logic [RATE_W-1:0] rate_ai;      // additive increase
        logic [RATE_W-1:0] rate_hai;     // hyper increase
        logic [15:0]       timer_t;      // rate increase timer, us
        logic [15:0]       timer_k;      // alpha update timer, us
        logic [31:0]       byte_b;       // rate increase byte counter, bytes
        logic [7:0]        stage_f;      // fast recovery stages
        logic [3:0]        g_shift;      // g = 2**-g_shift
        logic [15:0]       cnp_interval; // minimum CNP interval per QP, us
        logic [31:0]       burst;        // pacer bucket size, bits
        logic [5:0]        cnp_dscp;
    } cc_cfg_t;

    // -----------------------------------------------------------------------
    // Memory regions
    // -----------------------------------------------------------------------

    // One registered memory region: virtual range [va, va+len) maps to the
    // physically contiguous DMA range starting at dma.
    typedef struct packed {
        logic        valid;
        logic        wr;          // engine may write (incoming WRITE/SEND, READ response data)
        logic        rd;          // engine may read (remote READ)
        logic [63:0] va;
        logic [63:0] len;
        logic [63:0] dma;
    } mr_t;

    // Connection entry kept by telconic (snooped from QP connection writes)
    typedef struct packed {
        logic         valid;
        logic         v6;
        logic [15:0]  local_qpn;
        logic [23:0]  remote_qpn;
        logic [127:0] remote_ip;
    } cc_qp_t;

endpackage
