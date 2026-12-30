// SPDX-License-Identifier: CERN-OHL-S-2.0
/*
 * telconic: bridge from telconic_roce_engine to telconic_roce_stack
 *
 * Only compiled with `TELCONIC_ROCE_HLS. Uses the sources in engine/roce
 * (roce.f: telconic_roce_pkg, interfaces, telconic_roce_stack and helpers)
 * plus the RoCEv2 HLS core telconic_rocev2_ip, which hls/build.sh generates.
 *
 * Conventions:
 *   - telconic QPN = {vfid, pid}; pid is the low PID_BITS bits.
 *   - IPv4 addresses in telconic registers are 32'haabbccdd for a.b.c.d.
 *     The RoCE stack uses the byte-reversed form, so local_ip and the low
 *     32 bits of remote_ip_address are byte-swapped here.
 *   - All memory is host memory (strm = STRM_HOST, host = 1).
 *   - Work requests are split into packets by telconic_roce_req_split.
 *   - The stack has no receive queue; telconic_roce_rq adds it. It also handles
 *     received immediate data, with telconic_roce_rx_adjust.
 *   - telconic_roce_flow (in the stack) keeps the error state of the QPs.
 *   - The HLS core is built for IPv4. telconic_roce_ip6_rx and telconic_roce_ip6_tx
 *     change the headers of connections over IPv6, on this side of the ICRC.
 */

`ifdef TELCONIC_ROCE_HLS

`resetall
`timescale 1ns / 1ps
`default_nettype none

import telconic_roce_pkg::*;

module telconic_roce_bridge
(
    input  wire logic                 clk,
    input  wire logic                 rst,

    telconic_axis_if.snk                  s_axis_rx,
    telconic_axis_if.src                  m_axis_tx,

    input  telconic_pkg::qp_ctx_t     s_qp_ctx,
    input  wire logic                 s_qp_ctx_valid,
    output wire logic                 s_qp_ctx_ready,

    input  telconic_pkg::qp_conn_t    s_qp_conn,
    input  wire logic                 s_qp_conn_valid,
    output wire logic                 s_qp_conn_ready,

    input  telconic_pkg::sq_wqe_t     s_sq,
    input  wire logic                 s_sq_valid,
    output wire logic                 s_sq_ready,

    input  telconic_pkg::rq_wqe_t     s_rq,
    input  wire logic                 s_rq_valid,
    output wire logic                 s_rq_ready,
    output wire logic [2**telconic_pkg::RQ_QP_W-1:0] rq_room,

    output telconic_pkg::cqe_t        m_cq,
    output wire logic                 m_cq_valid,
    input  wire logic                 m_cq_ready,

    telconic_axis_if.snk                  s_axis_sq_data,

    output telconic_pkg::mem_req_t    m_rd_req,
    output wire logic                 m_rd_req_valid,
    input  wire logic                 m_rd_req_ready,
    telconic_axis_if.snk                  s_axis_rd_rsp,

    output telconic_pkg::mem_req_t    m_wr_req,
    output wire logic                 m_wr_req_valid,
    input  wire logic                 m_wr_req_ready,
    telconic_axis_if.src                  m_axis_wr,

    output telconic_pkg::rt_cmd_t     m_rt_wr_cmd,
    output wire logic                 m_rt_wr_cmd_valid,
    input  wire logic                 m_rt_wr_cmd_ready,
    telconic_axis_if.src                  m_axis_rt_wr,

    output telconic_pkg::rt_cmd_t     m_rt_rd_cmd,
    output wire logic                 m_rt_rd_cmd_valid,
    input  wire logic                 m_rt_rd_cmd_ready,
    telconic_axis_if.snk                  s_axis_rt_rd,

    input  wire logic [31:0]          local_ip,
    input  wire logic [127:0]         local_ip6,
    input  telconic_pkg::retry_cfg_t  retry_cfg,
    output wire logic [2**telconic_pkg::CORE_QP_W-1:0] qp_err,
    output wire logic [31:0]          stat_ibv_rx,
    output wire logic [31:0]          stat_ibv_tx,
    output wire logic [31:0]          stat_crc_drop,
    output wire logic [31:0]          stat_psn_drop,
    output wire logic [31:0]          stat_retrans,
    output wire logic                 stat_rq_post_refused,
    output wire logic                 stat_rq_no_buf,
    output wire logic                 stat_rx_unsupported,
    output wire logic                 stat_rq_len_err,
    output wire logic                 stat_rx_stall_drop,
    output wire logic                 stat_qp_failed
);

wire nresetn = !rst;

function automatic logic [31:0] bswap32(input logic [31:0] v);
    return {v[7:0], v[15:8], v[23:16], v[31:24]};
endfunction

// a connection with an address above 32 bits uses IPv6
wire conn_v6 = |s_qp_conn.remote_ip_address[127:32];

// ---------------------------------------------------------------------------
// RoCE stack interface instances
// ---------------------------------------------------------------------------

telconic_roce_axi4s #(.AXI4S_DATA_BITS(AXI_NET_BITS)) axis_rx       (.aclk(clk), .aresetn(nresetn));
telconic_roce_axi4s #(.AXI4S_DATA_BITS(AXI_NET_BITS)) axis_tx       (.aclk(clk), .aresetn(nresetn));
telconic_roce_axi4s #(.AXI4S_DATA_BITS(AXI_NET_BITS)) axis_sq_data  (.aclk(clk), .aresetn(nresetn));
telconic_roce_axi4s #(.AXI4S_DATA_BITS(AXI_NET_BITS)) axis_rd_rsp   (.aclk(clk), .aresetn(nresetn));
telconic_roce_axi4s #(.AXI4S_DATA_BITS(AXI_NET_BITS)) axis_wr       (.aclk(clk), .aresetn(nresetn));
telconic_roce_axi4s #(.AXI4S_DATA_BITS(AXI_NET_BITS)) axis_mem_rd   (.aclk(clk), .aresetn(nresetn));
telconic_roce_axi4s #(.AXI4S_DATA_BITS(AXI_NET_BITS)) axis_mem_wr   (.aclk(clk), .aresetn(nresetn));

telconic_roce_metaintf #(.STYPE(rdma_qp_ctx_t))  qp_ctx_if  (.aclk(clk), .aresetn(nresetn));
telconic_roce_metaintf #(.STYPE(rdma_qp_conn_t)) qp_conn_if (.aclk(clk), .aresetn(nresetn));
telconic_roce_metaintf #(.STYPE(dreq_t))         sq_if      (.aclk(clk), .aresetn(nresetn));
telconic_roce_metaintf #(.STYPE(ack_t))          ack_if     (.aclk(clk), .aresetn(nresetn));
telconic_roce_metaintf #(.STYPE(req_t))          rd_req_if  (.aclk(clk), .aresetn(nresetn));
telconic_roce_metaintf #(.STYPE(req_t))          wr_req_if  (.aclk(clk), .aresetn(nresetn));
telconic_roce_metaintf #(.STYPE(logic[MEM_CMD_BITS-1:0])) mem_rd_cmd_if (.aclk(clk), .aresetn(nresetn));
telconic_roce_metaintf #(.STYPE(logic[MEM_CMD_BITS-1:0])) mem_wr_cmd_if (.aclk(clk), .aresetn(nresetn));
telconic_roce_metaintf #(.STYPE(logic[MEM_STS_BITS-1:0])) mem_rd_sts_if (.aclk(clk), .aresetn(nresetn));
telconic_roce_metaintf #(.STYPE(logic[MEM_STS_BITS-1:0])) mem_wr_sts_if (.aclk(clk), .aresetn(nresetn));

// ---------------------------------------------------------------------------
// Streams
// ---------------------------------------------------------------------------

// network RX (telconic -> ICRC check -> IPv6 to IPv4 -> receive queue check -> RoCE stack)
telconic_axis_if #(.DATA_W(AXI_NET_BITS), .KEEP_EN(1), .LAST_EN(1)) axis_rx_crc(), axis_rx_ip4(), axis_rx_ok();
telconic_axis_if #(.DATA_W(AXI_NET_BITS), .KEEP_EN(1), .LAST_EN(1), .USER_EN(1), .USER_W(2)) axis_rx_rq();

telconic_roce_icrc_check
icrc_check_inst (
    .clk(clk),
    .rst(rst),
    .s_axis(s_axis_rx),
    .m_axis(axis_rx_crc),
    .drop_cnt(stat_crc_drop),
    .stat_stall_drop(stat_rx_stall_drop)
);

telconic_roce_ip6_rx
ip6_rx_inst (
    .clk(clk),
    .rst(rst),
    .s_axis(axis_rx_crc),
    .m_axis(axis_rx_ip4)
);

telconic_pkg::mem_req_t stack_wr_req;
telconic_pkg::cqe_t     rq_cq;
wire                    rq_cq_valid, rq_cq_ready;

telconic_roce_rq
rq_inst (
    .clk(clk),
    .rst(rst),
    .qp_ctx(s_qp_ctx),
    .qp_ctx_valid(s_qp_ctx_valid),
    .qp_ctx_ready(s_qp_ctx_ready),
    .qp_err(qp_err),
    .s_rq(s_rq),
    .s_rq_valid(s_rq_valid),
    .s_rq_ready(s_rq_ready),
    .rq_room(rq_room),
    .s_axis_rx(axis_rx_ip4),
    .m_axis_rx(axis_rx_rq),
    .s_wr_req(stack_wr_req),
    .s_wr_req_opcode(5'(wr_req_if.data.opcode)),
    .s_wr_req_valid(wr_req_if.valid),
    .s_wr_req_ready(wr_req_if.ready),
    .m_wr_req(m_wr_req),
    .m_wr_req_valid(m_wr_req_valid),
    .m_wr_req_ready(m_wr_req_ready),
    .m_cq(rq_cq),
    .m_cq_valid(rq_cq_valid),
    .m_cq_ready(rq_cq_ready),
    .stat_post_refused(stat_rq_post_refused),
    .stat_no_buf(stat_rq_no_buf),
    .stat_unsupported(stat_rx_unsupported),
    .stat_len_err(stat_rq_len_err)
);

telconic_roce_rx_adjust
rx_adjust_inst (
    .clk(clk),
    .rst(rst),
    .s_axis(axis_rx_rq),
    .m_axis(axis_rx_ok)
);

assign axis_rx.tdata  = axis_rx_ok.tdata;
assign axis_rx.tkeep  = axis_rx_ok.tkeep;
assign axis_rx.tlast  = axis_rx_ok.tlast;
assign axis_rx.tvalid = axis_rx_ok.tvalid;
assign axis_rx_ok.tready = axis_rx.tready;

// network TX (RoCE stack -> IPv4 to IPv6 -> ICRC -> telconic)
telconic_axis_if #(.DATA_W(AXI_NET_BITS), .KEEP_EN(1), .LAST_EN(1)) axis_tx_ip4(), axis_tx_ip();

assign axis_tx_ip4.tdata  = axis_tx.tdata;
assign axis_tx_ip4.tkeep  = axis_tx.tkeep;
assign axis_tx_ip4.tstrb  = axis_tx.tkeep;
assign axis_tx_ip4.tid    = '0;
assign axis_tx_ip4.tdest  = '0;
assign axis_tx_ip4.tuser  = '0;
assign axis_tx_ip4.tlast  = axis_tx.tlast;
assign axis_tx_ip4.tvalid = axis_tx.tvalid;
assign axis_tx.tready = axis_tx_ip4.tready;

telconic_roce_ip6_tx
ip6_tx_inst (
    .clk(clk),
    .rst(rst),
    .conn_we(s_qp_conn_valid && s_qp_conn_ready && conn_v6 && s_qp_conn.local_qpn[15:telconic_pkg::CORE_QP_W] == 0),
    .conn_qpn(s_qp_conn.local_qpn[telconic_pkg::CORE_QP_W-1:0]),
    .conn_ip6(s_qp_conn.remote_ip_address),
    .local_ip6(local_ip6),
    .s_axis(axis_tx_ip4),
    .m_axis(axis_tx_ip)
);

telconic_roce_icrc_insert
icrc_insert_inst (
    .clk(clk),
    .rst(rst),
    .s_tdata(axis_tx_ip.tdata),
    .s_tkeep(axis_tx_ip.tkeep),
    .s_tlast(axis_tx_ip.tlast),
    .s_tvalid(axis_tx_ip.tvalid),
    .s_tready(axis_tx_ip.tready),
    .m_tdata(m_axis_tx.tdata),
    .m_tkeep(m_axis_tx.tkeep),
    .m_tlast(m_axis_tx.tlast),
    .m_tvalid(m_axis_tx.tvalid),
    .m_tready(m_axis_tx.tready)
);

assign m_axis_tx.tstrb  = m_axis_tx.tkeep;
assign m_axis_tx.tid    = '0;
assign m_axis_tx.tdest  = '0;
assign m_axis_tx.tuser  = '0;

// SQ payload (host -> gate -> RoCE stack)
telconic_axis_if #(.DATA_W(AXI_NET_BITS), .KEEP_EN(1), .LAST_EN(1)) axis_sq_ok();

wire gate_ready;
wire sq_refused;

telconic_roce_sq_gate
sq_gate_inst (
    .clk(clk),
    .rst(rst),
    .s_pkt_refused(sq_refused),
    .s_pkt_len(32'(sq_if.data.req_1.len)),
    .s_pkt_valid(sq_if.valid && sq_if.ready && !is_opcode_rd_req(sq_if.data.req_1.opcode)
            && sq_if.data.req_1.len != 0),
    .s_pkt_ready(gate_ready),
    .s_axis(s_axis_sq_data),
    .m_axis(axis_sq_ok)
);

assign axis_sq_data.tdata  = axis_sq_ok.tdata;
assign axis_sq_data.tkeep  = axis_sq_ok.tkeep;
assign axis_sq_data.tlast  = axis_sq_ok.tlast;
assign axis_sq_data.tvalid = axis_sq_ok.tvalid;
assign axis_sq_ok.tready = axis_sq_data.tready;

// READ response payload (host -> RoCE stack)
assign axis_rd_rsp.tdata  = s_axis_rd_rsp.tdata;
assign axis_rd_rsp.tkeep  = s_axis_rd_rsp.tkeep;
assign axis_rd_rsp.tlast  = s_axis_rd_rsp.tlast;
assign axis_rd_rsp.tvalid = s_axis_rd_rsp.tvalid;
assign s_axis_rd_rsp.tready = axis_rd_rsp.tready;

// incoming payload (RoCE stack -> host)
assign m_axis_wr.tdata  = axis_wr.tdata;
assign m_axis_wr.tkeep  = axis_wr.tkeep;
assign m_axis_wr.tstrb  = axis_wr.tkeep;
assign m_axis_wr.tid    = '0;
assign m_axis_wr.tdest  = '0;
assign m_axis_wr.tuser  = '0;
assign m_axis_wr.tlast  = axis_wr.tlast;
assign m_axis_wr.tvalid = axis_wr.tvalid;
assign axis_wr.tready = m_axis_wr.tready;

// retransmission buffer
assign m_axis_rt_wr.tdata  = axis_mem_wr.tdata;
assign m_axis_rt_wr.tkeep  = axis_mem_wr.tkeep;
assign m_axis_rt_wr.tstrb  = axis_mem_wr.tkeep;
assign m_axis_rt_wr.tid    = '0;
assign m_axis_rt_wr.tdest  = '0;
assign m_axis_rt_wr.tuser  = '0;
assign m_axis_rt_wr.tlast  = axis_mem_wr.tlast;
assign m_axis_rt_wr.tvalid = axis_mem_wr.tvalid;
assign axis_mem_wr.tready = m_axis_rt_wr.tready;

assign axis_mem_rd.tdata  = s_axis_rt_rd.tdata;
assign axis_mem_rd.tkeep  = s_axis_rt_rd.tkeep;
assign axis_mem_rd.tlast  = s_axis_rt_rd.tlast;
assign axis_mem_rd.tvalid = s_axis_rt_rd.tvalid;
assign s_axis_rt_rd.tready = axis_mem_rd.tready;

// ---------------------------------------------------------------------------
// Control
// ---------------------------------------------------------------------------

// One QP context at a time: the core reports when it is in place (ctx_busy). With
// this address the core only changes the r_key, and reports nothing.
wire ctx_busy;
wire ctx_rkey_only = s_qp_ctx.vaddr == 48'hDEADBEEF;

assign qp_ctx_if.valid = s_qp_ctx_valid && !ctx_busy;
assign qp_ctx_if.data  = rdma_qp_ctx_t'(s_qp_ctx);
assign s_qp_ctx_ready  = qp_ctx_if.ready && !ctx_busy;

always_comb begin
    qp_conn_if.data = rdma_qp_conn_t'(s_qp_conn);
    // The core takes the upper 32 bits. For IPv6 it gets an address that telconic_roce_ip6_tx
    // recognizes.
    qp_conn_if.data.remote_ip_address = {4{bswap32(conn_v6 ? telconic_roce_ip6_pkg::ip6_tag(s_qp_conn.local_qpn[7:0])
            : s_qp_conn.remote_ip_address[31:0])}};
end

assign qp_conn_if.valid = s_qp_conn_valid;
assign s_qp_conn_ready  = qp_conn_if.ready;

// one request per packet
telconic_pkg::sq_wqe_t pkt;
wire                   pkt_valid, pkt_ready;
telconic_pkg::cqe_t    err_cq;
wire                   err_cq_valid, err_cq_ready;

// a request posted after a QP context must not overtake it
wire split_sq_ready;
assign s_sq_ready = split_sq_ready && !s_qp_ctx_valid;

telconic_roce_req_split
req_split_inst (
    .clk(clk),
    .rst(rst),
    .s_sq(s_sq),
    .s_sq_valid(s_sq_valid && !s_qp_ctx_valid),
    .s_sq_ready(split_sq_ready),
    .m_sq(pkt),
    .m_sq_valid(pkt_valid),
    .m_sq_ready(pkt_ready),
    .m_err(err_cq),
    .m_err_valid(err_cq_valid),
    .m_err_ready(err_cq_ready)
);

// packet -> dreq_t (see the packing in telconic_roce_stack.sv): req_1.vaddr is
// the remote address, req_2.vaddr the local one, and {req_2.offs, req_2.len} the
// immediate data
always_comb begin
    sq_if.data = '0;

    sq_if.data.req_1.opcode = OPCODE_BITS'(pkt.opcode);
    sq_if.data.req_1.strm   = STRM_BITS'(STRM_HOST);
    sq_if.data.req_1.pid    = pkt.qpn[PID_BITS-1:0];
    sq_if.data.req_1.vfid   = DEST_BITS'(pkt.qpn >> PID_BITS);
    sq_if.data.req_1.last   = pkt.signal;
    sq_if.data.req_1.vaddr  = VADDR_BITS'(pkt.remote_addr);
    sq_if.data.req_1.len    = LEN_BITS'(pkt.len);
    sq_if.data.req_1.host   = 1'b1;
    sq_if.data.req_1.actv   = 1'b1;

    sq_if.data.req_2.opcode = OPCODE_BITS'(pkt.opcode);
    sq_if.data.req_2.strm   = STRM_BITS'(STRM_HOST);
    sq_if.data.req_2.vaddr  = VADDR_BITS'(pkt.local_addr);
    sq_if.data.req_2.len    = LEN_BITS'(pkt.imm);
    sq_if.data.req_2.offs   = OFFS_BITS'(pkt.imm[31:28]);
end

// gate_ready only falls when a packet is taken, so valid is never taken back
assign sq_if.valid = pkt_valid && gate_ready;
assign pkt_ready   = sq_if.ready;

// Completion -> CQE (the stack only delivers the last one of a signaled
// request); requests that were not executed complete between the ACKs.
// Received messages go first: telconic_cq_fence may hold back a READ until the
// engine's next write request, which must not wait for the queue in rq_inst.
always_comb begin
    if (rq_cq_valid) begin
        m_cq = rq_cq;
    end else if (ack_if.valid) begin
        m_cq = '0;
        m_cq.opcode = 5'(ack_if.data.opcode);
        m_cq.qpn    = 16'({ack_if.data.vfid, ack_if.data.pid});
        m_cq.status = 8'(ack_if.data.rsrvd);
        m_cq.error  = ack_if.data.rsrvd != 0;
        m_cq.last   = 1'b1;
    end else begin
        m_cq = err_cq;
    end
end

assign m_cq_valid   = rq_cq_valid || ack_if.valid || err_cq_valid;
assign rq_cq_ready  = m_cq_ready;
assign ack_if.ready = m_cq_ready && !rq_cq_valid;
assign err_cq_ready = m_cq_ready && !rq_cq_valid && !ack_if.valid;

// memory requests
assign m_rd_req.addr  = 64'(rd_req_if.data.vaddr);
assign m_rd_req.len   = 32'(rd_req_if.data.len);
assign m_rd_req.qpn   = 16'({rd_req_if.data.vfid, rd_req_if.data.pid});
assign m_rd_req.last  = rd_req_if.data.last;
assign m_rd_req.no_buf = 1'b0;
assign m_rd_req.dma = 1'b0;
assign m_rd_req.rd_done = 1'b0;
assign m_rd_req.fence = {rd_req_if.data.rsrvd, rd_req_if.data.sid};
assign m_rd_req_valid = rd_req_if.valid;
assign rd_req_if.ready = m_rd_req_ready;

assign stack_wr_req.addr  = 64'(wr_req_if.data.vaddr);
assign stack_wr_req.len   = 32'(wr_req_if.data.len);
assign stack_wr_req.qpn   = 16'({wr_req_if.data.vfid, wr_req_if.data.pid});
assign stack_wr_req.last  = wr_req_if.data.last;
// READ data that no request waits for any more, or a WRITE or READ without data (see
// rx_exh_fsm in the core). The address means nothing then.
assign stack_wr_req.no_buf = !wr_req_if.data.host;
assign stack_wr_req.dma = !wr_req_if.data.host;
assign stack_wr_req.fence = '0;
assign stack_wr_req.rd_done = wr_req_if.data.last && is_opcode_rd_resp(wr_req_if.data.opcode);

assign m_rt_rd_cmd.addr = mem_rd_cmd_if.data[0 +: 64];
assign m_rt_rd_cmd.len  = mem_rd_cmd_if.data[64 +: 32];
assign m_rt_rd_cmd_valid = mem_rd_cmd_if.valid;
assign mem_rd_cmd_if.ready = m_rt_rd_cmd_ready;

assign m_rt_wr_cmd.addr = mem_wr_cmd_if.data[0 +: 64];
assign m_rt_wr_cmd.len  = mem_wr_cmd_if.data[64 +: 32];
assign m_rt_wr_cmd_valid = mem_wr_cmd_if.valid;
assign mem_wr_cmd_if.ready = m_rt_wr_cmd_ready;

// roce_stack ignores memory status
assign mem_rd_sts_if.valid = 1'b0;
assign mem_rd_sts_if.data  = '0;
assign mem_wr_sts_if.valid = 1'b0;
assign mem_wr_sts_if.data  = '0;

// ---------------------------------------------------------------------------
// Counters
// ---------------------------------------------------------------------------

wire        ibv_rx_valid, ibv_tx_valid, psn_drop_valid, retrans_valid;
wire [31:0] ibv_rx_data, ibv_tx_data, psn_drop_data, retrans_data;

logic [31:0] ibv_rx_reg = '0, ibv_tx_reg = '0, psn_drop_reg = '0, retrans_reg = '0;

always_ff @(posedge clk) begin
    if (ibv_rx_valid)   ibv_rx_reg   <= ibv_rx_data;
    if (ibv_tx_valid)   ibv_tx_reg   <= ibv_tx_data;
    if (psn_drop_valid) psn_drop_reg <= psn_drop_data;
    if (retrans_valid)  retrans_reg  <= retrans_data;

    if (rst) begin
        ibv_rx_reg <= '0;
        ibv_tx_reg <= '0;
        psn_drop_reg <= '0;
        retrans_reg <= '0;
    end
end

assign stat_ibv_rx = ibv_rx_reg;
assign stat_ibv_tx = ibv_tx_reg;
assign stat_psn_drop = psn_drop_reg;
assign stat_retrans = retrans_reg;

// ---------------------------------------------------------------------------
// RoCE stack
// ---------------------------------------------------------------------------

telconic_roce_stack
roce_stack_inst (
    .nclk(clk),
    .nresetn(nresetn),

    .s_axis_rx(axis_rx),
    .m_axis_tx(axis_tx),

    .s_rdma_qp_interface(qp_ctx_if),
    .s_rdma_conn_interface(qp_conn_if),

    .s_rdma_sq(sq_if),
    .m_rdma_ack(ack_if),

    .s_ctx_start(s_qp_ctx_valid && s_qp_ctx_ready && !ctx_rkey_only),
    .s_ctx_qpn(s_qp_ctx.qp_num[7:0]),
    .ctx_busy(ctx_busy),
    .qp_err(qp_err),
    .qp_failed(stat_qp_failed),
    .rdma_sq_refused(sq_refused),
    .retry_cfg(retry_cfg),

    .m_rdma_rd_req(rd_req_if),
    .m_rdma_wr_req(wr_req_if),
    .s_axis_rdma_rd_req(axis_sq_data),
    .s_axis_rdma_rd_rsp(axis_rd_rsp),
    .m_axis_rdma_wr(axis_wr),

    .local_ip_address(bswap32(local_ip)),

    .m_rdma_mem_rd_cmd(mem_rd_cmd_if),
    .m_rdma_mem_wr_cmd(mem_wr_cmd_if),
    .s_rdma_mem_rd_sts(mem_rd_sts_if),
    .s_rdma_mem_wr_sts(mem_wr_sts_if),
    .s_axis_rdma_mem_rd(axis_mem_rd),
    .m_axis_rdma_mem_wr(axis_mem_wr),

    .ibv_rx_pkg_count_valid(ibv_rx_valid),
    .ibv_rx_pkg_count_data(ibv_rx_data),
    .ibv_tx_pkg_count_valid(ibv_tx_valid),
    .ibv_tx_pkg_count_data(ibv_tx_data),
    // the core does not check the ICRC
    .crc_drop_pkg_count_valid(),
    .crc_drop_pkg_count_data(),
    .psn_drop_pkg_count_valid(psn_drop_valid),
    .psn_drop_pkg_count_data(psn_drop_data),
    .retrans_count_valid(retrans_valid),
    .retrans_count_data(retrans_data)
);

endmodule

`resetall

`endif
