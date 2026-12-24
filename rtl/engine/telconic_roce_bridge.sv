// SPDX-License-Identifier: CERN-OHL-S-2.0
/*
 * telconic: bridge from telconic_roce_engine to telconic_roce_stack
 *
 * Only compiled with `TELCONIC_ROCE_HLS. Uses the sources in engine/roce
 * (roce.f: telconic_roce_pkg, interfaces, telconic_roce_stack and helpers)
 * plus the RoCEv2 HLS core telconic_rocev2_ip, which is not part of the
 * project (see README.md).
 *
 * Conventions:
 *   - telconic QPN = {vfid, pid}; pid is the low PID_BITS bits.
 *   - IPv4 addresses in telconic registers are 32'haabbccdd for a.b.c.d.
 *     The RoCE stack uses the byte-reversed form, so local_ip and the low
 *     32 bits of remote_ip_address are byte-swapped here.
 *   - All memory is host memory (strm = STRM_HOST, host = 1).
 *   - vaddr is used as the DMA address (no MR translation in the MVP).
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
    input  wire logic                 ipv6_en,
    output wire logic [31:0]          stat_ibv_rx,
    output wire logic [31:0]          stat_ibv_tx,
    output wire logic [31:0]          stat_crc_drop,
    output wire logic [31:0]          stat_psn_drop,
    output wire logic [31:0]          stat_retrans
);

wire nresetn = !rst;

function automatic logic [31:0] bswap32(input logic [31:0] v);
    return {v[7:0], v[15:8], v[23:16], v[31:24]};
endfunction

function automatic logic [127:0] bswap128(input logic [127:0] v);
    logic [127:0] r;
    for (int i = 0; i < 16; i++) r[i*8 +: 8] = v[(15-i)*8 +: 8];
    return r;
endfunction

// Local address for telconic_rocev2_ip. IPv4: the address is passed four times.
// IPv6 needs an IPv6 build of the HLS core (IP_VERSION 6); the byte order below
// follows the stack's LSB-first convention and is unverified.
wire [127:0] hls_local_ip = ipv6_en ? bswap128(local_ip6) : {4{bswap32(local_ip)}};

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
telconic_roce_metaintf #(.STYPE(dack_t))         ack_if     (.aclk(clk), .aresetn(nresetn));
telconic_roce_metaintf #(.STYPE(req_t))          rd_req_if  (.aclk(clk), .aresetn(nresetn));
telconic_roce_metaintf #(.STYPE(req_t))          wr_req_if  (.aclk(clk), .aresetn(nresetn));
telconic_roce_metaintf #(.STYPE(logic[MEM_CMD_BITS-1:0])) mem_rd_cmd_if (.aclk(clk), .aresetn(nresetn));
telconic_roce_metaintf #(.STYPE(logic[MEM_CMD_BITS-1:0])) mem_wr_cmd_if (.aclk(clk), .aresetn(nresetn));
telconic_roce_metaintf #(.STYPE(logic[MEM_STS_BITS-1:0])) mem_rd_sts_if (.aclk(clk), .aresetn(nresetn));
telconic_roce_metaintf #(.STYPE(logic[MEM_STS_BITS-1:0])) mem_wr_sts_if (.aclk(clk), .aresetn(nresetn));

// ---------------------------------------------------------------------------
// Streams
// ---------------------------------------------------------------------------

// network RX (telconic -> RoCE stack)
assign axis_rx.tdata  = s_axis_rx.tdata;
assign axis_rx.tkeep  = s_axis_rx.tkeep;
assign axis_rx.tlast  = s_axis_rx.tlast;
assign axis_rx.tvalid = s_axis_rx.tvalid;
assign s_axis_rx.tready = axis_rx.tready;

// network TX (RoCE stack -> telconic)
assign m_axis_tx.tdata  = axis_tx.tdata;
assign m_axis_tx.tkeep  = axis_tx.tkeep;
assign m_axis_tx.tstrb  = axis_tx.tkeep;
assign m_axis_tx.tid    = '0;
assign m_axis_tx.tdest  = '0;
assign m_axis_tx.tuser  = '0;
assign m_axis_tx.tlast  = axis_tx.tlast;
assign m_axis_tx.tvalid = axis_tx.tvalid;
assign axis_tx.tready = m_axis_tx.tready;

// SQ payload (host -> RoCE stack)
assign axis_sq_data.tdata  = s_axis_sq_data.tdata;
assign axis_sq_data.tkeep  = s_axis_sq_data.tkeep;
assign axis_sq_data.tlast  = s_axis_sq_data.tlast;
assign axis_sq_data.tvalid = s_axis_sq_data.tvalid;
assign s_axis_sq_data.tready = axis_sq_data.tready;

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

assign qp_ctx_if.valid = s_qp_ctx_valid;
assign qp_ctx_if.data  = rdma_qp_ctx_t'(s_qp_ctx);
assign s_qp_ctx_ready  = qp_ctx_if.ready;

always_comb begin
    qp_conn_if.data = rdma_qp_conn_t'(s_qp_conn);
    if (|s_qp_conn.remote_ip_address[127:32]) begin
        // IPv6
        qp_conn_if.data.remote_ip_address = bswap128(s_qp_conn.remote_ip_address);
    end else begin
        qp_conn_if.data.remote_ip_address[31:0] = bswap32(s_qp_conn.remote_ip_address[31:0]);
    end
end

assign qp_conn_if.valid = s_qp_conn_valid;
assign s_qp_conn_ready  = qp_conn_if.ready;

// SQ: telconic WQE -> dreq_t (see the packing in telconic_roce_stack.sv)
always_comb begin
    sq_if.data = '0;

    sq_if.data.req_1.opcode = OPCODE_BITS'(s_sq.opcode);
    sq_if.data.req_1.strm   = STRM_BITS'(STRM_HOST);
    sq_if.data.req_1.pid    = s_sq.qpn[PID_BITS-1:0];
    sq_if.data.req_1.vfid   = DEST_BITS'(s_sq.qpn >> PID_BITS);
    sq_if.data.req_1.dest   = '0;
    sq_if.data.req_1.last   = s_sq.signal;
    sq_if.data.req_1.vaddr  = VADDR_BITS'(s_sq.local_addr);
    sq_if.data.req_1.len    = LEN_BITS'(s_sq.len);
    sq_if.data.req_1.host   = 1'b1;
    sq_if.data.req_1.actv   = 1'b1;

    sq_if.data.req_2.opcode = OPCODE_BITS'(s_sq.opcode);
    sq_if.data.req_2.strm   = STRM_BITS'(STRM_HOST);
    sq_if.data.req_2.vaddr  = VADDR_BITS'(s_sq.remote_addr);
    // immediate data travels as {req_2.offs[3:0], req_2.len[27:0]}
    sq_if.data.req_2.len    = LEN_BITS'(s_sq.imm[27:0]);
    sq_if.data.req_2.offs   = OFFS_BITS'(s_sq.imm[31:28]);
end

assign sq_if.valid = s_sq_valid;
assign s_sq_ready  = sq_if.ready;

// ACK -> CQE
assign m_cq.opcode = 5'(ack_if.data.ack.opcode);
assign m_cq.qpn    = 16'({ack_if.data.ack.vfid, ack_if.data.ack.pid});
assign m_cq.error  = 1'b0;
assign m_cq.rsvd   = '0;
assign m_cq.last   = ack_if.data.last;
assign m_cq_valid  = ack_if.valid;
assign ack_if.ready = m_cq_ready;

// memory requests
assign m_rd_req.addr  = 64'(rd_req_if.data.vaddr);
assign m_rd_req.len   = 32'(rd_req_if.data.len);
assign m_rd_req.qpn   = 16'({rd_req_if.data.vfid, rd_req_if.data.pid});
assign m_rd_req.last  = rd_req_if.data.last;
assign m_rd_req_valid = rd_req_if.valid;
assign rd_req_if.ready = m_rd_req_ready;

assign m_wr_req.addr  = 64'(wr_req_if.data.vaddr);
assign m_wr_req.len   = 32'(wr_req_if.data.len);
assign m_wr_req.qpn   = 16'({wr_req_if.data.vfid, wr_req_if.data.pid});
assign m_wr_req.last  = wr_req_if.data.last;
assign m_wr_req_valid = wr_req_if.valid;
assign wr_req_if.ready = m_wr_req_ready;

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

wire        ibv_rx_valid, ibv_tx_valid, crc_drop_valid, psn_drop_valid, retrans_valid;
wire [31:0] ibv_rx_data, ibv_tx_data, crc_drop_data, psn_drop_data, retrans_data;

logic [31:0] ibv_rx_reg = '0, ibv_tx_reg = '0, crc_drop_reg = '0, psn_drop_reg = '0, retrans_reg = '0;

always_ff @(posedge clk) begin
    if (ibv_rx_valid)   ibv_rx_reg   <= ibv_rx_data;
    if (ibv_tx_valid)   ibv_tx_reg   <= ibv_tx_data;
    if (crc_drop_valid) crc_drop_reg <= crc_drop_data;
    if (psn_drop_valid) psn_drop_reg <= psn_drop_data;
    if (retrans_valid)  retrans_reg  <= retrans_data;

    if (rst) begin
        ibv_rx_reg <= '0;
        ibv_tx_reg <= '0;
        crc_drop_reg <= '0;
        psn_drop_reg <= '0;
        retrans_reg <= '0;
    end
end

assign stat_ibv_rx = ibv_rx_reg;
assign stat_ibv_tx = ibv_tx_reg;
assign stat_crc_drop = crc_drop_reg;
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

    .m_rdma_rd_req(rd_req_if),
    .m_rdma_wr_req(wr_req_if),
    .s_axis_rdma_rd_req(axis_sq_data),
    .s_axis_rdma_rd_rsp(axis_rd_rsp),
    .m_axis_rdma_wr(axis_wr),

    .local_ip_address(hls_local_ip),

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
    .crc_drop_pkg_count_valid(crc_drop_valid),
    .crc_drop_pkg_count_data(crc_drop_data),
    .psn_drop_pkg_count_valid(psn_drop_valid),
    .psn_drop_pkg_count_data(psn_drop_data),
    .retrans_count_valid(retrans_valid),
    .retrans_count_data(retrans_data)
);

endmodule

`resetall

`endif
