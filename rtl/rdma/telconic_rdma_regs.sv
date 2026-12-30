// SPDX-License-Identifier: CERN-OHL-S-2.0
/*
 * telconic: RDMA register block (AXI-Lite, 64 KB window)
 *
 * Register map (byte offsets, 32-bit registers). See README.md for details.
 *
 *   0x0000  ID            RO  0x54434E01
 *   0x0004  VERSION       RO  0x00020000
 *   0x0008  CAPS          RO  [7:0] neighbor entries, [8] RoCE engine present,
 *                             [9] IPv6, [10] VLAN, [11] DCQCN,
 *                             [15:12] log2(CC QPs), [31:16] QPs covered by the
 *                             retransmission buffer
 *   0x000C  CAPS2         RO  [7:0] memory region entries, [8] CQ interrupt, [9] PFC,
 *                             [10] receive queues, [15:12] log2(QPs with a receive
 *                             queue), [19:16] log2(buffers per queue),
 *                             [23:20] log2(completion queues), [27:24] log2(QPs with
 *                             work queues in host memory)
 *   0x0010  CTRL          RW  [0] RoCEv2 over IPv4 enable, [1] RoCEv2 over IPv6 enable
 *   0x0014  LOCAL_IP      RW  a.b.c.d as 0xaabbccdd
 *   0x0018  LOCAL_MAC_LO  RW  MAC bits [31:0]
 *   0x001C  LOCAL_MAC_HI  RW  MAC bits [47:32]
 *   0x0020  STATUS        RO  [0] QP ctx FIFO space, [1] QP conn FIFO space,
 *                             [2] SQ FIFO space, [3] RQ FIFO space,
 *                             [8] commit overflow (sticky), [9] receive buffer
 *                             refused: queue full or QP without one (sticky),
 *                             [10] a QP is in the error state (see QP_ERR),
 *                             [31:16] CQ entries pending
 *   0x0024  STATUS_CLR    WO  bits 8 and 9 clear these flags
 *   0x0030-0x003C LOCAL_IP6[0..3] RW  IPv6 address, word k = bits [32k+31:32k]
 *                             (word 3 holds the first four address bytes)
 *   0x0040  VLAN          RW  [11:0] VID, [14:12] PCP, [16] tag TX RoCE frames,
 *                             [17] RX: tagged RoCE frames must match VID
 *   0x0044  QOS           RW  [5:0] data DSCP, [7:6] data ECN (2 = ECT(0)),
 *                             [8] rewrite DSCP/ECN of transmitted packets,
 *                             [21:16] CNP DSCP
 *   0x0048  MR_CTRL       RW  [0] enforce memory regions (0: engine addresses are
 *                             DMA addresses, as before)
 *   0x004C  CQ_IRQ        RW  [0] enable; write 1 to [1] to arm. An armed, enabled
 *                             CQ raises one interrupt as soon as it holds an entry,
 *                             then disarms. Read: [0] enable, [1] armed.
 *                             Typical driver loop: arm, drain CQ_POP until
 *                             CQ_COUNT is 0, re-arm (entries that arrived in
 *                             between fire immediately).
 *   0x0050  PFC           RW  [0] enable, [3:1] priority (usually the VLAN PCP)
 *   0x0054  PFC_THRESH    RW  [15:0] XOFF level, [31:16] XON level, in bytes of
 *                             the 16 KB RoCE RX FIFO (default 8192 / 4096)
 *   0x0058  RETRY_CFG     RW  retransmission. [3:0] attempts, then the QP fails;
 *                             timeout in units of 256 clk cycles: [15:4] first three
 *                             attempts, [31:16] later ones (default 12, 0.6 ms, 40 ms)
 *   0x0080-0x009C QP_ERR[0..7] RO  one bit per QP: in the error state. Requests
 *                             complete with an error and received packets are dropped
 *                             until the QP context is written again.
 *
 *   0x0100-0x0114, 0x0118  QP_CTX[0..5], QP_CTX_COMMIT. Requests of this QP that are
 *                             not finished complete with an error. State 5 puts the
 *                             QP into the error state.
 *   0x0140-0x0154, 0x0158  QP_CONN[0..5], QP_CONN_COMMIT. With an IP address above 32
 *                             bits the connection uses IPv6, otherwise IPv4.
 *   0x0200-0x0218, 0x021C  SQ[0..6], SQ_COMMIT
 *   0x0240-0x024C, 0x0250  RQ[0..3], RQ_COMMIT: one buffer for an incoming SEND, or
 *                             for the completion of an incoming WRITE with immediate.
 *                             Write the QP context first; it empties the queue.
 *   0x0300  CQ_COUNT      RO
 *   0x0304  CQ_POP        RO  read pops one cqe_t (0 when empty):
 *                             [31:27] opcode, [26:11] QP, [10] error,
 *                             [9] received message, [0] always 1
 *                             [8:1] with error, the reason: 1 request not supported,
 *                             2 no answer, 3 refused by the other side, 4 QP failed
 *                             earlier or stopped, 5 message longer than its buffer
 *                             Opcodes 3, 5 (SEND), 9 and 11 (WRITE): with immediate data
 *   0x0308  CQ_LEN        RO  bytes received, of the entry popped last
 *   0x030C  CQ_IMM        RO  immediate data, of the entry popped last
 *
 *   0x0310  CQ_MAP        WO  completion queues of a QP: [7:0] QP, [11:8] queue for its own
 *                             requests, [15:12] for received messages. 0 (default) is
 *                             the queue read with CQ_POP, 1 to 15 are in host memory.
 *
 *   0x0400 + 32*n  NEIGH[n]: +0x00..+0x0C IP words 0..3 (IPv4 in word 0),
 *                  +0x10 MAC_LO, +0x14 [15:0] MAC_HI, [30] IPv6, [31] valid
 *
 *   0x0A00 + 32*n  MR[n]: +0x00 VA_LO, +0x04 VA_HI, +0x08 LEN_LO, +0x0C LEN_HI,
 *                  +0x10 DMA_LO, +0x14 DMA_HI, +0x18 [0] valid, [1] write, [2] read
 *
 *   0x0C00 + 32*n  CQ[n], n = 1 to 15, queue in host memory; entries in telconic_cq_host.sv
 *           +0x00 BASE_LO, +0x04 BASE_HI  WO  DMA address, a multiple of 16
 *           +0x08 CTRL   WO  [3:0] log2(entries), 1 to 15, [12:8] interrupt number,
 *                            [31] enable. A write empties the queue and clears its flags.
 *                            Write 0 and wait for busy = 0 before the memory is freed
 *                            or the queue is set up again.
 *           +0x0C DB     WO  [15:0] entries read so far, [31] arm: one interrupt as soon
 *                            as there are more
 *           +0x10 STATUS RO  [15:0] entries written so far, [28] enabled, [29] busy,
 *                            [30] armed, [31] overflow: an entry was lost, no more
 *                            follow until CTRL is written
 *
 *   0x1000 + 32*n  SQ_RING[n], 0x1200 + 32*n  RQ_RING[n], n = 0 to 15: requests and
 *                  receive buffers of QP n in host memory; entries in telconic_wq_host.sv
 *           +0x00 BASE_LO, +0x04 BASE_HI  WO  DMA address, a multiple of 64
 *           +0x08 CTRL   WO  [3:0] log2(entries), 1 to 15, [31] enable. A write empties
 *                            the queue and clears its error. Write 0 and wait for
 *                            busy = 0 before the memory is freed, the queue is set up
 *                            again or the QP context is written.
 *           +0x0C DB     WO  [15:0] entries written so far
 *           +0x10 STATUS RO  [15:0] entries handed to the engine so far: these can be
 *                            overwritten, [29] enabled, [30] busy, [31] error: a read
 *                            failed or DB was more than a full ring ahead
 *
 *   0x0600  CC_CTRL       RW  [0] notification point (send CNPs), [1] reaction point (DCQCN)
 *   0x0604  CC_LINE_RATE  RW  Mbit/s
 *   0x0608  CC_MIN_RATE   RW  Mbit/s
 *   0x060C  CC_RATE_AI    RW  Mbit/s
 *   0x0610  CC_RATE_HAI   RW  Mbit/s
 *   0x0614  CC_TIMER_T    RW  us
 *   0x0618  CC_TIMER_K    RW  us
 *   0x061C  CC_BYTE_B     RW  bytes
 *   0x0620  CC_PARAM      RW  [7:0] F, [11:8] g shift (g = 2**-n)
 *   0x0624  CC_CNP_INTVL  RW  us
 *   0x0628  CC_BURST      RW  bits
 *   0x0630  CC_QP_SEL     RW  cc index for the status registers below
 *   0x0634  CC_QP_RC      RO  current rate, Mbit/s
 *   0x0638  CC_QP_RT      RO  target rate, Mbit/s
 *   0x063C  CC_QP_ALPHA   RO  [10:0] alpha (Q10), [31] rate limited
 *
 *   0x0800 + 4*k   COUNTER[k] RO
 *      0 rx RoCE pkts    1 tx RoCE pkts     2 tx neighbor misses
 *      3 engine ibv rx   4 engine ibv tx    5 engine CRC drops
 *      6 engine PSN drops 7 engine retransmits
 *      8 DMA rd errors   9 DMA wr errors   10 DMA wr truncations
 *     11 CE-marked rx   12 CNPs sent       13 CNPs received
 *     14 CNPs suppressed 15 pacer stall cycles
 *     16 MR read violations 17 MR write violations
 *     18 rx RoCE FIFO overflows (frame dropped)
 *     19 rx RoCE bad frames, e.g. FCS errors (frame dropped)
 *     20 SENDs dropped, no receive buffer (the sender repeats them)
 *     21 packets dropped, request not supported by the engine
 *     22 received messages longer than their buffer
 *     23 QPs that failed (not those stopped by software)
 *     24 completions lost, queue in host memory full or not enabled
 *     25 work queues in host memory stopped by an error
 */

`resetall
`timescale 1ns / 1ps
`default_nettype none

module telconic_rdma_regs #(
    parameter int NEIGH_N = 8,
    parameter int RT_QPS = 4,
    parameter int CC_W = 4,
    parameter int N_MR = 16
)
(
    input  wire logic                 clk,
    input  wire logic                 rst,

    telconic_axil_if.wr_slv               s_axil_wr,
    telconic_axil_if.rd_slv               s_axil_rd,

    /*
     * Configuration
     */
    output telconic_pkg::net_cfg_t    net_cfg,
    output telconic_pkg::cc_cfg_t     cc_cfg,
    output telconic_pkg::neigh_t      neigh[NEIGH_N],
    output telconic_pkg::mr_t         mr[N_MR],
    output wire logic                 mr_enforce,
    output telconic_pkg::retry_cfg_t  retry_cfg,

    /*
     * Interrupt: one-cycle pulse per CQ notification
     */
    output wire logic                 cq_irq,

    /*
     * Engine control
     */
    output telconic_pkg::qp_ctx_t     m_qp_ctx,
    output wire logic                 m_qp_ctx_valid,
    input  wire logic                 m_qp_ctx_ready,

    output telconic_pkg::qp_conn_t    m_qp_conn,
    output wire logic                 m_qp_conn_valid,
    input  wire logic                 m_qp_conn_ready,

    output telconic_pkg::sq_wqe_t     m_sq,
    output wire logic                 m_sq_valid,
    input  wire logic                 m_sq_ready,

    output telconic_pkg::rq_wqe_t     m_rq,
    output wire logic                 m_rq_valid,
    input  wire logic                 m_rq_ready,

    input  telconic_pkg::cqe_t        s_cq,
    input  wire logic                 s_cq_valid,
    output wire logic                 s_cq_ready,

    /*
     * Completion queues in host memory (telconic_cq_host)
     */
    output wire logic                                 cq_cfg_we,
    output wire logic [telconic_pkg::CQN_W+2:0]       cq_cfg_addr,
    output wire logic                                 cq_map_we,
    output wire logic [31:0]                          cq_cfg_data,
    input  telconic_pkg::cq_stat_t                    cq_stat[2**telconic_pkg::CQN_W],

    /*
     * Work queues in host memory (telconic_wq_host), [0] SQ, [1] RQ
     */
    output wire logic [1:0]                           wq_cfg_we,
    output wire logic [telconic_pkg::WQ_QP_W+2:0]     wq_cfg_addr,
    output wire logic [31:0]                          wq_cfg_data,
    input  telconic_pkg::wq_stat_t                    sq_stat[2**telconic_pkg::WQ_QP_W],
    input  telconic_pkg::wq_stat_t                    rq_stat[2**telconic_pkg::WQ_QP_W],

    /*
     * Congestion control status
     */
    output wire logic [CC_W-1:0]                  cc_stat_sel,
    input  wire logic [telconic_pkg::RATE_W-1:0]  cc_stat_rc,
    input  wire logic [telconic_pkg::RATE_W-1:0]  cc_stat_rt,
    input  wire logic [telconic_pkg::ALPHA_W-1:0] cc_stat_alpha,
    input  wire logic                             cc_stat_active,

    /*
     * Status
     */
    input  wire logic                 engine_present,
    input  wire logic [2**telconic_pkg::CORE_QP_W-1:0] qp_err,
    input  wire logic                 stat_rx_roce_pkt,
    input  wire logic                 stat_rx_roce_overflow,
    input  wire logic                 stat_rx_roce_bad_frame,
    input  wire logic                 stat_tx_roce_pkt,
    input  wire logic                 stat_tx_neigh_miss,
    input  wire logic [31:0]          stat_ibv_rx,
    input  wire logic [31:0]          stat_ibv_tx,
    input  wire logic [31:0]          stat_crc_drop,
    input  wire logic [31:0]          stat_psn_drop,
    input  wire logic [31:0]          stat_retrans,
    input  wire logic                 stat_dma_rd_err,
    input  wire logic                 stat_dma_wr_err,
    input  wire logic                 stat_dma_wr_trunc,
    input  wire logic                 stat_ce_rx,
    input  wire logic                 stat_cnp_tx,
    input  wire logic                 stat_cnp_rx,
    input  wire logic                 stat_cnp_suppressed,
    input  wire logic                 stat_pacer_stall,
    input  wire logic                 stat_mr_rd_violation,
    input  wire logic                 stat_mr_wr_violation,
    input  wire logic                 stat_rq_post_refused,
    input  wire logic                 stat_rq_no_buf,
    input  wire logic                 stat_rx_unsupported,
    input  wire logic                 stat_rq_len_err,
    input  wire logic                 stat_qp_failed,
    input  wire logic                 stat_rx_stall_drop,
    input  wire logic                 stat_cq_lost,
    input  wire logic [1:0]           stat_wq_err
);

import telconic_pkg::*;

localparam int QP_CTX_W  = $bits(qp_ctx_t);
localparam int QP_CONN_W = $bits(qp_conn_t);
localparam int SQ_W      = $bits(sq_wqe_t);
localparam int RQ_W      = $bits(rq_wqe_t);
localparam int CQE_W     = $bits(cqe_t);

localparam int QP_CTX_WORDS  = (QP_CTX_W + 31) / 32;
localparam int QP_CONN_WORDS = (QP_CONN_W + 31) / 32;
localparam int SQ_WORDS      = (SQ_W + 31) / 32;
localparam int RQ_WORDS      = (RQ_W + 31) / 32;

if (QP_CTX_WORDS > 6 || QP_CONN_WORDS > 6 || SQ_WORDS > 7 || RQ_WORDS > 4)
    $fatal(0, "Error: staging register map too small (instance %m)");

if (NEIGH_N > 16)
    $fatal(0, "Error: at most 16 neighbor entries fit the register map (instance %m)");

if (N_MR > 16)
    $fatal(0, "Error: at most 16 memory regions fit the register map (instance %m)");

// ---------------------------------------------------------------------------
// State
// ---------------------------------------------------------------------------

net_cfg_t net_cfg_reg;
cc_cfg_t  cc_cfg_reg;
logic [CC_W-1:0] cc_sel_reg = '0;
logic     overflow_reg = 1'b0;
logic     rq_refused_reg = 1'b0;
retry_cfg_t retry_cfg_reg;
logic     any_err_reg = 1'b0;

logic [31:0] qp_ctx_stage_reg[QP_CTX_WORDS];
logic [31:0] qp_conn_stage_reg[QP_CONN_WORDS];
logic [31:0] sq_stage_reg[SQ_WORDS];
logic [31:0] rq_stage_reg[RQ_WORDS];
logic [31:0] cq_len_reg = '0;
logic [31:0] cq_imm_reg = '0;

neigh_t neigh_reg[NEIGH_N];
mr_t    mr_reg[N_MR];
logic   mr_enforce_reg = 1'b0;
logic   cq_irq_en_reg = 1'b0;
logic   cq_irq_armed_reg = 1'b0;
logic   cq_irq_reg = 1'b0;

logic qp_ctx_push_reg = 1'b0;
logic qp_conn_push_reg = 1'b0;
logic sq_push_reg = 1'b0;
logic rq_push_reg = 1'b0;
logic cq_pop_reg = 1'b0;

assign net_cfg = net_cfg_reg;
assign cc_cfg = cc_cfg_reg;
assign cc_stat_sel = cc_sel_reg;

for (genvar n = 0; n < NEIGH_N; n++) begin : neigh_out
    assign neigh[n] = neigh_reg[n];
end

for (genvar n = 0; n < N_MR; n++) begin : mr_out
    assign mr[n] = mr_reg[n];
end

assign mr_enforce = mr_enforce_reg;
assign retry_cfg = retry_cfg_reg;
assign cq_irq = cq_irq_reg;

logic [QP_CTX_WORDS*32-1:0]  qp_ctx_flat;
logic [QP_CONN_WORDS*32-1:0] qp_conn_flat;
logic [SQ_WORDS*32-1:0]      sq_flat;
logic [RQ_WORDS*32-1:0]      rq_flat;

always_comb begin
    for (int i = 0; i < QP_CTX_WORDS; i++)  qp_ctx_flat[i*32 +: 32]  = qp_ctx_stage_reg[i];
    for (int i = 0; i < QP_CONN_WORDS; i++) qp_conn_flat[i*32 +: 32] = qp_conn_stage_reg[i];
    for (int i = 0; i < SQ_WORDS; i++)      sq_flat[i*32 +: 32]      = sq_stage_reg[i];
    for (int i = 0; i < RQ_WORDS; i++)      rq_flat[i*32 +: 32]      = rq_stage_reg[i];
end

// ---------------------------------------------------------------------------
// Command FIFOs
// ---------------------------------------------------------------------------

wire qp_ctx_fifo_s_ready, qp_conn_fifo_s_ready, sq_fifo_s_ready, rq_fifo_s_ready;
wire [QP_CTX_W-1:0]  qp_ctx_fifo_m_data;
wire [QP_CONN_W-1:0] qp_conn_fifo_m_data;
wire [SQ_W-1:0]      sq_fifo_m_data;
wire [RQ_W-1:0]      rq_fifo_m_data;

telconic_sync_fifo #(.WIDTH(QP_CTX_W), .DEPTH(4))
qp_ctx_fifo_inst (
    .clk(clk), .rst(rst),
    .s_data(qp_ctx_flat[QP_CTX_W-1:0]), .s_valid(qp_ctx_push_reg), .s_ready(qp_ctx_fifo_s_ready),
    .m_data(qp_ctx_fifo_m_data), .m_valid(m_qp_ctx_valid), .m_ready(m_qp_ctx_ready),
    .count()
);

telconic_sync_fifo #(.WIDTH(QP_CONN_W), .DEPTH(4))
qp_conn_fifo_inst (
    .clk(clk), .rst(rst),
    .s_data(qp_conn_flat[QP_CONN_W-1:0]), .s_valid(qp_conn_push_reg), .s_ready(qp_conn_fifo_s_ready),
    .m_data(qp_conn_fifo_m_data), .m_valid(m_qp_conn_valid), .m_ready(m_qp_conn_ready),
    .count()
);

telconic_sync_fifo #(.WIDTH(SQ_W), .DEPTH(16))
sq_fifo_inst (
    .clk(clk), .rst(rst),
    .s_data(sq_flat[SQ_W-1:0]), .s_valid(sq_push_reg), .s_ready(sq_fifo_s_ready),
    .m_data(sq_fifo_m_data), .m_valid(m_sq_valid), .m_ready(m_sq_ready),
    .count()
);

telconic_sync_fifo #(.WIDTH(RQ_W), .DEPTH(4))
rq_fifo_inst (
    .clk(clk), .rst(rst),
    .s_data(rq_flat[RQ_W-1:0]), .s_valid(rq_push_reg), .s_ready(rq_fifo_s_ready),
    .m_data(rq_fifo_m_data), .m_valid(m_rq_valid), .m_ready(m_rq_ready),
    .count()
);

assign m_qp_ctx  = qp_ctx_t'(qp_ctx_fifo_m_data);
assign m_qp_conn = qp_conn_t'(qp_conn_fifo_m_data);
assign m_sq      = sq_wqe_t'(sq_fifo_m_data);
assign m_rq      = rq_wqe_t'(rq_fifo_m_data);

wire [CQE_W-1:0] cq_fifo_m_data;
wire             cq_fifo_m_valid;
wire [6:0]       cq_count;

telconic_sync_fifo #(.WIDTH(CQE_W), .DEPTH(64))
cq_fifo_inst (
    .clk(clk), .rst(rst),
    .s_data(s_cq), .s_valid(s_cq_valid), .s_ready(s_cq_ready),
    .m_data(cq_fifo_m_data), .m_valid(cq_fifo_m_valid), .m_ready(cq_pop_reg),
    .count(cq_count)
);

// ---------------------------------------------------------------------------
// Counters
// ---------------------------------------------------------------------------

localparam int CNT_N = 27;

// event counters (index into the counter map)
logic [31:0] ev_cnt_reg[CNT_N];
logic [CNT_N-1:0] ev_inc;

always_comb begin
    ev_inc = '0;
    ev_inc[0]  = stat_rx_roce_pkt;
    ev_inc[1]  = stat_tx_roce_pkt;
    ev_inc[2]  = stat_tx_neigh_miss;
    ev_inc[8]  = stat_dma_rd_err;
    ev_inc[9]  = stat_dma_wr_err;
    ev_inc[10] = stat_dma_wr_trunc;
    ev_inc[11] = stat_ce_rx;
    ev_inc[12] = stat_cnp_tx;
    ev_inc[13] = stat_cnp_rx;
    ev_inc[14] = stat_cnp_suppressed;
    ev_inc[15] = stat_pacer_stall;
    ev_inc[16] = stat_mr_rd_violation;
    ev_inc[17] = stat_mr_wr_violation;
    ev_inc[18] = stat_rx_roce_overflow;
    ev_inc[19] = stat_rx_roce_bad_frame;
    ev_inc[20] = stat_rq_no_buf;
    ev_inc[21] = stat_rx_unsupported;
    ev_inc[22] = stat_rq_len_err;
    ev_inc[23] = stat_qp_failed;
    ev_inc[24] = stat_cq_lost;
    ev_inc[25] = |stat_wq_err;
    ev_inc[26] = stat_rx_stall_drop;
end

always_ff @(posedge clk) begin
    for (int k = 0; k < CNT_N; k++) begin
        if (ev_inc[k]) ev_cnt_reg[k] <= ev_cnt_reg[k] + 1;
    end
    if (rst) begin
        ev_cnt_reg <= '{default: '0};
    end
end

function automatic logic [31:0] counter(input int k);
    case (k)
        3: return stat_ibv_rx;
        4: return stat_ibv_tx;
        5: return stat_crc_drop;
        6: return stat_psn_drop;
        7: return stat_retrans;
        default: return ev_cnt_reg[k];
    endcase
endfunction

// ---------------------------------------------------------------------------
// AXI-Lite
// ---------------------------------------------------------------------------

logic s_axil_awready_reg = 1'b0;
logic s_axil_wready_reg = 1'b0;
logic s_axil_bvalid_reg = 1'b0;
logic s_axil_arready_reg = 1'b0;
logic [31:0] s_axil_rdata_reg = '0;
logic s_axil_rvalid_reg = 1'b0;

assign s_axil_wr.awready = s_axil_awready_reg;
assign s_axil_wr.wready = s_axil_wready_reg;
assign s_axil_wr.bresp = '0;
assign s_axil_wr.buser = '0;
assign s_axil_wr.bvalid = s_axil_bvalid_reg;

assign s_axil_rd.arready = s_axil_arready_reg;
assign s_axil_rd.rdata = s_axil_rdata_reg;
assign s_axil_rd.rresp = '0;
assign s_axil_rd.ruser = '0;
assign s_axil_rd.rvalid = s_axil_rvalid_reg;

wire [15:0] raddr = {s_axil_rd.araddr[15:2], 2'b00};

// writes take effect one cycle after they are accepted; the response is sent in
// that cycle, so a read behind it sees the new value
logic        wr_en_reg = 1'b0;
logic [15:0] waddr = '0;
logic [31:0] wdata = '0;

localparam logic [15:0] CQ_BASE = 16'h0C00;

logic cq_cfg_we_reg = 1'b0;
logic cq_map_we_reg = 1'b0;
logic [CQN_W+2:0] cq_cfg_addr_reg = '0;
logic [31:0] cq_cfg_data_reg = '0;

assign cq_cfg_we = cq_cfg_we_reg;
assign cq_map_we = cq_map_we_reg;
assign cq_cfg_addr = cq_cfg_addr_reg;
assign cq_cfg_data = cq_cfg_data_reg;

localparam logic [15:0] WQ_BASE = 16'h1000;

logic [1:0] wq_cfg_we_reg = '0;
logic [WQ_QP_W+2:0] wq_cfg_addr_reg = '0;

assign wq_cfg_we = wq_cfg_we_reg;
assign wq_cfg_addr = wq_cfg_addr_reg;
assign wq_cfg_data = cq_cfg_data_reg;

wire [31:0] caps = {16'(RT_QPS), 4'(CC_W), 1'b1, 1'b1, 1'b1, engine_present, 8'(NEIGH_N)};

always_ff @(posedge clk) begin
    s_axil_awready_reg <= 1'b0;
    s_axil_wready_reg <= 1'b0;
    s_axil_bvalid_reg <= s_axil_bvalid_reg && !s_axil_wr.bready;

    s_axil_arready_reg <= 1'b0;
    s_axil_rvalid_reg <= s_axil_rvalid_reg && !s_axil_rd.rready;

    qp_ctx_push_reg <= 1'b0;
    qp_conn_push_reg <= 1'b0;
    sq_push_reg <= 1'b0;
    rq_push_reg <= 1'b0;
    cq_pop_reg <= 1'b0;
    cq_irq_reg <= 1'b0;

    // CQ interrupt: fire once when armed and the CQ is not empty
    if (cq_irq_en_reg && cq_irq_armed_reg && cq_fifo_m_valid) begin
        cq_irq_reg <= 1'b1;
        cq_irq_armed_reg <= 1'b0;
    end

    if (qp_ctx_push_reg && !qp_ctx_fifo_s_ready) overflow_reg <= 1'b1;
    if (qp_conn_push_reg && !qp_conn_fifo_s_ready) overflow_reg <= 1'b1;
    if (sq_push_reg && !sq_fifo_s_ready) overflow_reg <= 1'b1;
    if (rq_push_reg && !rq_fifo_s_ready) overflow_reg <= 1'b1;
    if (stat_rq_post_refused) rq_refused_reg <= 1'b1;
    any_err_reg <= |qp_err;

    // write
    wr_en_reg <= 1'b0;
    if (s_axil_wr.awvalid && s_axil_wr.wvalid && !s_axil_bvalid_reg) begin
        s_axil_awready_reg <= 1'b1;
        s_axil_wready_reg <= 1'b1;
        s_axil_bvalid_reg <= 1'b1;
        wr_en_reg <= 1'b1;
        waddr <= {s_axil_wr.awaddr[15:2], 2'b00};
        wdata <= s_axil_wr.wdata;
    end

    cq_cfg_we_reg <= wr_en_reg && waddr[15:CQN_W+5] == CQ_BASE[15:CQN_W+5];
    cq_map_we_reg <= wr_en_reg && waddr == 16'h0310;
    cq_cfg_addr_reg <= waddr[2 +: CQN_W+3];
    cq_cfg_data_reg <= wdata;
    wq_cfg_we_reg[0] <= wr_en_reg && waddr[15:WQ_QP_W+5] == WQ_BASE[15:WQ_QP_W+5];
    wq_cfg_we_reg[1] <= wr_en_reg && waddr[15:WQ_QP_W+5] == WQ_BASE[15:WQ_QP_W+5] + 1;
    wq_cfg_addr_reg <= waddr[2 +: WQ_QP_W+3];

    if (wr_en_reg) begin
        case (waddr)
            16'h0010: begin
                net_cfg_reg.ipv4_en <= wdata[0];
                net_cfg_reg.ipv6_en <= wdata[1];
            end
            16'h0014: net_cfg_reg.local_ip <= wdata;
            16'h0018: net_cfg_reg.local_mac[31:0] <= wdata;
            16'h001C: net_cfg_reg.local_mac[47:32] <= wdata[15:0];
            16'h0024: begin
                if (wdata[8]) overflow_reg <= 1'b0;
                if (wdata[9]) rq_refused_reg <= 1'b0;
            end
            16'h0030: net_cfg_reg.local_ip6[31:0] <= wdata;
            16'h0034: net_cfg_reg.local_ip6[63:32] <= wdata;
            16'h0038: net_cfg_reg.local_ip6[95:64] <= wdata;
            16'h003C: net_cfg_reg.local_ip6[127:96] <= wdata;
            16'h0040: begin
                net_cfg_reg.vlan_vid <= wdata[11:0];
                net_cfg_reg.vlan_pcp <= wdata[14:12];
                net_cfg_reg.vlan_tx_en <= wdata[16];
                net_cfg_reg.vlan_rx_filter <= wdata[17];
            end
            16'h0044: begin
                net_cfg_reg.dscp <= wdata[5:0];
                net_cfg_reg.ecn <= wdata[7:6];
                net_cfg_reg.qos_en <= wdata[8];
                cc_cfg_reg.cnp_dscp <= wdata[21:16];
            end
            16'h0048: mr_enforce_reg <= wdata[0];
            16'h0050: begin
                net_cfg_reg.pfc_en <= wdata[0];
                net_cfg_reg.pfc_prio <= wdata[3:1];
            end
            16'h0054: begin
                net_cfg_reg.pfc_xoff <= wdata[15:0];
                net_cfg_reg.pfc_xon <= wdata[31:16];
            end
            16'h0058: retry_cfg_reg <= retry_cfg_t'(wdata);
            16'h004C: begin
                cq_irq_en_reg <= wdata[0];
                if (wdata[1]) cq_irq_armed_reg <= 1'b1;
            end
            16'h0118: qp_ctx_push_reg <= 1'b1;
            16'h0158: qp_conn_push_reg <= 1'b1;
            16'h021C: sq_push_reg <= 1'b1;
            16'h0250: rq_push_reg <= 1'b1;
            16'h0600: begin
                cc_cfg_reg.np_en <= wdata[0];
                cc_cfg_reg.rp_en <= wdata[1];
            end
            16'h0604: cc_cfg_reg.line_rate <= wdata[RATE_W-1:0];
            16'h0608: cc_cfg_reg.min_rate <= wdata[RATE_W-1:0];
            16'h060C: cc_cfg_reg.rate_ai <= wdata[RATE_W-1:0];
            16'h0610: cc_cfg_reg.rate_hai <= wdata[RATE_W-1:0];
            16'h0614: cc_cfg_reg.timer_t <= wdata[15:0];
            16'h0618: cc_cfg_reg.timer_k <= wdata[15:0];
            16'h061C: cc_cfg_reg.byte_b <= wdata;
            16'h0620: begin
                cc_cfg_reg.stage_f <= wdata[7:0];
                cc_cfg_reg.g_shift <= wdata[11:8];
            end
            16'h0624: cc_cfg_reg.cnp_interval <= wdata[15:0];
            16'h0628: cc_cfg_reg.burst <= wdata;
            16'h0630: cc_sel_reg <= wdata[CC_W-1:0];
            default: begin end
        endcase

        for (int i = 0; i < QP_CTX_WORDS; i++) begin
            if (waddr == 16'h0100 + 16'(4*i)) qp_ctx_stage_reg[i] <= wdata;
        end
        for (int i = 0; i < QP_CONN_WORDS; i++) begin
            if (waddr == 16'h0140 + 16'(4*i)) qp_conn_stage_reg[i] <= wdata;
        end
        for (int i = 0; i < SQ_WORDS; i++) begin
            if (waddr == 16'h0200 + 16'(4*i)) sq_stage_reg[i] <= wdata;
        end
        for (int i = 0; i < RQ_WORDS; i++) begin
            if (waddr == 16'h0240 + 16'(4*i)) rq_stage_reg[i] <= wdata;
        end
        for (int n = 0; n < N_MR; n++) begin
            if (waddr == 16'h0A00 + 16'(32*n))        mr_reg[n].va[31:0]   <= wdata;
            if (waddr == 16'h0A00 + 16'(32*n + 4))    mr_reg[n].va[63:32]  <= wdata;
            if (waddr == 16'h0A00 + 16'(32*n + 8))    mr_reg[n].len[31:0]  <= wdata;
            if (waddr == 16'h0A00 + 16'(32*n + 12))   mr_reg[n].len[63:32] <= wdata;
            if (waddr == 16'h0A00 + 16'(32*n + 16))   mr_reg[n].dma[31:0]  <= wdata;
            if (waddr == 16'h0A00 + 16'(32*n + 20))   mr_reg[n].dma[63:32] <= wdata;
            if (waddr == 16'h0A00 + 16'(32*n + 24)) begin
                mr_reg[n].valid <= wdata[0];
                mr_reg[n].wr <= wdata[1];
                mr_reg[n].rd <= wdata[2];
            end
        end
        for (int n = 0; n < NEIGH_N; n++) begin
            for (int w = 0; w < 4; w++) begin
                if (waddr == 16'h0400 + 16'(32*n + 4*w)) neigh_reg[n].ip[w*32 +: 32] <= wdata;
            end
            if (waddr == 16'h0410 + 16'(32*n)) neigh_reg[n].mac[31:0] <= wdata;
            if (waddr == 16'h0414 + 16'(32*n)) begin
                neigh_reg[n].mac[47:32] <= wdata[15:0];
                neigh_reg[n].v6 <= wdata[30];
                neigh_reg[n].valid <= wdata[31];
            end
        end
    end

    // read
    if (s_axil_rd.arvalid && !s_axil_rvalid_reg) begin
        s_axil_arready_reg <= 1'b1;
        s_axil_rvalid_reg <= 1'b1;
        s_axil_rdata_reg <= '0;

        case (raddr)
            16'h0000: s_axil_rdata_reg <= 32'h54434E01;
            16'h0004: s_axil_rdata_reg <= 32'h00020000;
            16'h0008: s_axil_rdata_reg <= caps;
            16'h000C: s_axil_rdata_reg <= {4'd0, 4'(WQ_QP_W), 4'(CQN_W), 4'(RQ_DEPTH_W), 4'(RQ_QP_W), 1'b0, engine_present, 1'b1, 1'b1, 8'(N_MR)};
            16'h0050: s_axil_rdata_reg <= {28'd0, net_cfg_reg.pfc_prio, net_cfg_reg.pfc_en};
            16'h0054: s_axil_rdata_reg <= {net_cfg_reg.pfc_xon, net_cfg_reg.pfc_xoff};
            16'h0048: s_axil_rdata_reg <= {31'd0, mr_enforce_reg};
            16'h0058: s_axil_rdata_reg <= retry_cfg_reg;
            16'h004C: s_axil_rdata_reg <= {30'd0, cq_irq_armed_reg, cq_irq_en_reg};
            16'h0010: s_axil_rdata_reg <= {30'd0, net_cfg_reg.ipv6_en, net_cfg_reg.ipv4_en};
            16'h0014: s_axil_rdata_reg <= net_cfg_reg.local_ip;
            16'h0018: s_axil_rdata_reg <= net_cfg_reg.local_mac[31:0];
            16'h001C: s_axil_rdata_reg <= {16'd0, net_cfg_reg.local_mac[47:32]};
            16'h0020: s_axil_rdata_reg <= {16'(cq_count), 5'd0, any_err_reg, rq_refused_reg, overflow_reg, 4'd0,
                                           rq_fifo_s_ready, sq_fifo_s_ready, qp_conn_fifo_s_ready, qp_ctx_fifo_s_ready};
            16'h0030: s_axil_rdata_reg <= net_cfg_reg.local_ip6[31:0];
            16'h0034: s_axil_rdata_reg <= net_cfg_reg.local_ip6[63:32];
            16'h0038: s_axil_rdata_reg <= net_cfg_reg.local_ip6[95:64];
            16'h003C: s_axil_rdata_reg <= net_cfg_reg.local_ip6[127:96];
            16'h0040: s_axil_rdata_reg <= {14'd0, net_cfg_reg.vlan_rx_filter, net_cfg_reg.vlan_tx_en,
                                           1'b0, net_cfg_reg.vlan_pcp, net_cfg_reg.vlan_vid};
            16'h0044: s_axil_rdata_reg <= {10'd0, cc_cfg_reg.cnp_dscp, 7'd0, net_cfg_reg.qos_en,
                                           net_cfg_reg.ecn, net_cfg_reg.dscp};
            16'h0300: s_axil_rdata_reg <= 32'(cq_count);
            16'h0304: begin
                if (cq_fifo_m_valid) begin
                    s_axil_rdata_reg <= cq_fifo_m_data[31:0];
                    cq_len_reg <= cq_fifo_m_data[63:32];
                    cq_imm_reg <= cq_fifo_m_data[95:64];
                    cq_pop_reg <= 1'b1;
                end
            end
            16'h0308: s_axil_rdata_reg <= cq_len_reg;
            16'h030C: s_axil_rdata_reg <= cq_imm_reg;
            16'h0600: s_axil_rdata_reg <= {30'd0, cc_cfg_reg.rp_en, cc_cfg_reg.np_en};
            16'h0604: s_axil_rdata_reg <= 32'(cc_cfg_reg.line_rate);
            16'h0608: s_axil_rdata_reg <= 32'(cc_cfg_reg.min_rate);
            16'h060C: s_axil_rdata_reg <= 32'(cc_cfg_reg.rate_ai);
            16'h0610: s_axil_rdata_reg <= 32'(cc_cfg_reg.rate_hai);
            16'h0614: s_axil_rdata_reg <= 32'(cc_cfg_reg.timer_t);
            16'h0618: s_axil_rdata_reg <= 32'(cc_cfg_reg.timer_k);
            16'h061C: s_axil_rdata_reg <= cc_cfg_reg.byte_b;
            16'h0620: s_axil_rdata_reg <= {20'd0, cc_cfg_reg.g_shift, cc_cfg_reg.stage_f};
            16'h0624: s_axil_rdata_reg <= 32'(cc_cfg_reg.cnp_interval);
            16'h0628: s_axil_rdata_reg <= cc_cfg_reg.burst;
            16'h0630: s_axil_rdata_reg <= 32'(cc_sel_reg);
            16'h0634: s_axil_rdata_reg <= 32'(cc_stat_rc);
            16'h0638: s_axil_rdata_reg <= 32'(cc_stat_rt);
            16'h063C: s_axil_rdata_reg <= {cc_stat_active, 20'd0, cc_stat_alpha};
            default: begin end
        endcase

        for (int i = 0; i < QP_CTX_WORDS; i++) begin
            if (raddr == 16'h0100 + 16'(4*i)) s_axil_rdata_reg <= qp_ctx_stage_reg[i];
        end
        for (int i = 0; i < QP_CONN_WORDS; i++) begin
            if (raddr == 16'h0140 + 16'(4*i)) s_axil_rdata_reg <= qp_conn_stage_reg[i];
        end
        for (int i = 0; i < SQ_WORDS; i++) begin
            if (raddr == 16'h0200 + 16'(4*i)) s_axil_rdata_reg <= sq_stage_reg[i];
        end
        for (int i = 0; i < RQ_WORDS; i++) begin
            if (raddr == 16'h0240 + 16'(4*i)) s_axil_rdata_reg <= rq_stage_reg[i];
        end
        for (int n = 0; n < N_MR; n++) begin
            if (raddr == 16'h0A00 + 16'(32*n))        s_axil_rdata_reg <= mr_reg[n].va[31:0];
            if (raddr == 16'h0A00 + 16'(32*n + 4))    s_axil_rdata_reg <= mr_reg[n].va[63:32];
            if (raddr == 16'h0A00 + 16'(32*n + 8))    s_axil_rdata_reg <= mr_reg[n].len[31:0];
            if (raddr == 16'h0A00 + 16'(32*n + 12))   s_axil_rdata_reg <= mr_reg[n].len[63:32];
            if (raddr == 16'h0A00 + 16'(32*n + 16))   s_axil_rdata_reg <= mr_reg[n].dma[31:0];
            if (raddr == 16'h0A00 + 16'(32*n + 20))   s_axil_rdata_reg <= mr_reg[n].dma[63:32];
            if (raddr == 16'h0A00 + 16'(32*n + 24))   s_axil_rdata_reg <= {29'd0, mr_reg[n].rd, mr_reg[n].wr, mr_reg[n].valid};
        end
        for (int n = 0; n < NEIGH_N; n++) begin
            for (int w = 0; w < 4; w++) begin
                if (raddr == 16'h0400 + 16'(32*n + 4*w)) s_axil_rdata_reg <= neigh_reg[n].ip[w*32 +: 32];
            end
            if (raddr == 16'h0410 + 16'(32*n)) s_axil_rdata_reg <= neigh_reg[n].mac[31:0];
            if (raddr == 16'h0414 + 16'(32*n)) s_axil_rdata_reg <= {neigh_reg[n].valid, neigh_reg[n].v6, 14'd0, neigh_reg[n].mac[47:32]};
        end
        for (int i = 0; i < 2**CORE_QP_W/32; i++) begin
            if (raddr == 16'h0080 + 16'(4*i)) s_axil_rdata_reg <= qp_err[i*32 +: 32];
        end
        for (int n = 1; n < 2**CQN_W; n++) begin
            if (raddr == CQ_BASE + 16'(32*n + 16)) begin
                s_axil_rdata_reg <= {cq_stat[n].overflow, cq_stat[n].armed, cq_stat[n].busy, cq_stat[n].enabled,
                                     12'd0, cq_stat[n].done};
            end
        end
        for (int n = 0; n < 2**WQ_QP_W; n++) begin
            if (raddr == WQ_BASE + 16'(32*n + 16)) begin
                s_axil_rdata_reg <= {sq_stat[n].error, sq_stat[n].busy, sq_stat[n].enabled, 13'd0, sq_stat[n].done};
            end
            if (raddr == WQ_BASE + 16'(32*(2**WQ_QP_W + n) + 16)) begin
                s_axil_rdata_reg <= {rq_stat[n].error, rq_stat[n].busy, rq_stat[n].enabled, 13'd0, rq_stat[n].done};
            end
        end
        for (int k = 0; k < CNT_N; k++) begin
            if (raddr == 16'h0800 + 16'(4*k)) s_axil_rdata_reg <= counter(k);
        end
    end

    if (rst) begin
        s_axil_awready_reg <= 1'b0;
        s_axil_wready_reg <= 1'b0;
        s_axil_bvalid_reg <= 1'b0;
        wr_en_reg <= 1'b0;
        s_axil_arready_reg <= 1'b0;
        s_axil_rvalid_reg <= 1'b0;

        overflow_reg <= 1'b0;
        qp_ctx_push_reg <= 1'b0;
        qp_conn_push_reg <= 1'b0;
        sq_push_reg <= 1'b0;
        rq_push_reg <= 1'b0;
        rq_refused_reg <= 1'b0;
        cq_pop_reg <= 1'b0;
        cq_cfg_we_reg <= 1'b0;
        cq_map_we_reg <= 1'b0;
        wq_cfg_we_reg <= '0;
        cc_sel_reg <= '0;

        net_cfg_reg <= '0;
        net_cfg_reg.ecn <= 2'b10;          // ECT(0)
        net_cfg_reg.dscp <= 6'd26;
        net_cfg_reg.pfc_xoff <= 16'd8192;
        net_cfg_reg.pfc_xon <= 16'd4096;

        // DCQCN defaults (Zhu et al. 2015), 25G line rate
        cc_cfg_reg.np_en <= 1'b0;
        cc_cfg_reg.rp_en <= 1'b0;
        cc_cfg_reg.line_rate <= RATE_W'(25000);
        cc_cfg_reg.min_rate <= RATE_W'(10);
        cc_cfg_reg.rate_ai <= RATE_W'(40);
        cc_cfg_reg.rate_hai <= RATE_W'(100);
        cc_cfg_reg.timer_t <= 16'd55;
        cc_cfg_reg.timer_k <= 16'd55;
        cc_cfg_reg.byte_b <= 32'd10485760;
        cc_cfg_reg.stage_f <= 8'd5;
        cc_cfg_reg.g_shift <= 4'd8;
        cc_cfg_reg.cnp_interval <= 16'd50;
        cc_cfg_reg.burst <= 32'd65536;
        cc_cfg_reg.cnp_dscp <= 6'd48;

        for (int n = 0; n < NEIGH_N; n++) begin
            neigh_reg[n].valid <= 1'b0;
        end

        retry_cfg_reg <= '{attempts: 4'd12, time_first: 12'd611, time_later: 16'd39063};
        mr_enforce_reg <= 1'b0;
        cq_irq_en_reg <= 1'b0;
        cq_irq_armed_reg <= 1'b0;
        cq_irq_reg <= 1'b0;
        for (int n = 0; n < N_MR; n++) begin
            mr_reg[n].valid <= 1'b0;
        end
    end
end

endmodule

`resetall
