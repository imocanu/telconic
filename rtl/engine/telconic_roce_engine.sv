// SPDX-License-Identifier: CERN-OHL-S-2.0
/*
 * telconic: RoCEv2 engine boundary
 *
 * With `TELCONIC_ROCE_HLS defined, this wraps telconic_roce_stack through
 * telconic_roce_bridge (needs engine/roce/roce.f and the telconic_rocev2_ip
 * HLS core).
 *
 * Without it, a null engine is used so the rest of telconic elaborates and
 * simulates without vendor IP:
 *   - received RoCE packets are dropped and counted
 *   - QP context and connection writes are accepted and ignored
 *   - every signaled SQ request completes with error = 1
 *   - receive buffers are refused
 *   - SQ payload streams are drained
 *   - no packets are transmitted and no memory requests are made
 *
 * All ports are in the clk domain.
 */

`resetall
`timescale 1ns / 1ps
`default_nettype none

module telconic_roce_engine
(
    input  wire logic                 clk,
    input  wire logic                 rst,

    /*
     * Network (IPv4 packets, no Ethernet header)
     */
    telconic_axis_if.snk                  s_axis_rx,
    telconic_axis_if.src                  m_axis_tx,

    /*
     * Control
     */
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
    // per QP: room for WQ_BURST more receive buffers
    output wire logic [2**telconic_pkg::RQ_QP_W-1:0] rq_room,

    output telconic_pkg::cqe_t        m_cq,
    output wire logic                 m_cq_valid,
    input  wire logic                 m_cq_ready,

    /*
     * Host memory
     */
    telconic_axis_if.snk                  s_axis_sq_data,   // payload of outgoing WRITE/SEND

    output telconic_pkg::mem_req_t    m_rd_req,         // READ response payload request
    output wire logic                 m_rd_req_valid,
    input  wire logic                 m_rd_req_ready,
    telconic_axis_if.snk                  s_axis_rd_rsp,

    output telconic_pkg::mem_req_t    m_wr_req,         // incoming WRITE/SEND/READ-response payload
    output wire logic                 m_wr_req_valid,
    input  wire logic                 m_wr_req_ready,
    telconic_axis_if.src                  m_axis_wr,

    /*
     * Retransmission buffer
     */
    output telconic_pkg::rt_cmd_t     m_rt_wr_cmd,
    output wire logic                 m_rt_wr_cmd_valid,
    input  wire logic                 m_rt_wr_cmd_ready,
    telconic_axis_if.src                  m_axis_rt_wr,

    output telconic_pkg::rt_cmd_t     m_rt_rd_cmd,
    output wire logic                 m_rt_rd_cmd_valid,
    input  wire logic                 m_rt_rd_cmd_ready,
    telconic_axis_if.snk                  s_axis_rt_rd,

    /*
     * Configuration and status
     */
    input  wire logic [31:0]          local_ip,         // a.b.c.d as 32'haabbccdd
    input  wire logic [127:0]         local_ip6,        // first address byte in [127:120]
    input  telconic_pkg::retry_cfg_t  retry_cfg,
    output wire logic [2**telconic_pkg::CORE_QP_W-1:0] qp_err,   // QPs in the error state
    output wire logic                 engine_present,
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

`ifdef TELCONIC_ROCE_HLS

assign engine_present = 1'b1;

telconic_roce_bridge
bridge_inst (
    .clk(clk),
    .rst(rst),
    .s_axis_rx(s_axis_rx),
    .m_axis_tx(m_axis_tx),
    .s_qp_ctx(s_qp_ctx),
    .s_qp_ctx_valid(s_qp_ctx_valid),
    .s_qp_ctx_ready(s_qp_ctx_ready),
    .s_qp_conn(s_qp_conn),
    .s_qp_conn_valid(s_qp_conn_valid),
    .s_qp_conn_ready(s_qp_conn_ready),
    .s_sq(s_sq),
    .s_sq_valid(s_sq_valid),
    .s_sq_ready(s_sq_ready),
    .s_rq(s_rq),
    .s_rq_valid(s_rq_valid),
    .s_rq_ready(s_rq_ready),
    .rq_room(rq_room),
    .m_cq(m_cq),
    .m_cq_valid(m_cq_valid),
    .m_cq_ready(m_cq_ready),
    .s_axis_sq_data(s_axis_sq_data),
    .m_rd_req(m_rd_req),
    .m_rd_req_valid(m_rd_req_valid),
    .m_rd_req_ready(m_rd_req_ready),
    .s_axis_rd_rsp(s_axis_rd_rsp),
    .m_wr_req(m_wr_req),
    .m_wr_req_valid(m_wr_req_valid),
    .m_wr_req_ready(m_wr_req_ready),
    .m_axis_wr(m_axis_wr),
    .m_rt_wr_cmd(m_rt_wr_cmd),
    .m_rt_wr_cmd_valid(m_rt_wr_cmd_valid),
    .m_rt_wr_cmd_ready(m_rt_wr_cmd_ready),
    .m_axis_rt_wr(m_axis_rt_wr),
    .m_rt_rd_cmd(m_rt_rd_cmd),
    .m_rt_rd_cmd_valid(m_rt_rd_cmd_valid),
    .m_rt_rd_cmd_ready(m_rt_rd_cmd_ready),
    .s_axis_rt_rd(s_axis_rt_rd),
    .local_ip(local_ip),
    .local_ip6(local_ip6),
    .retry_cfg(retry_cfg),
    .qp_err(qp_err),
    .stat_ibv_rx(stat_ibv_rx),
    .stat_ibv_tx(stat_ibv_tx),
    .stat_crc_drop(stat_crc_drop),
    .stat_psn_drop(stat_psn_drop),
    .stat_retrans(stat_retrans),
    .stat_rq_post_refused(stat_rq_post_refused),
    .stat_rq_no_buf(stat_rq_no_buf),
    .stat_rx_unsupported(stat_rx_unsupported),
    .stat_rq_len_err(stat_rq_len_err),
    .stat_rx_stall_drop(stat_rx_stall_drop),
    .stat_qp_failed(stat_qp_failed)
);

`else

// ---------------------------------------------------------------------------
// Null engine
// ---------------------------------------------------------------------------

assign engine_present = 1'b0;

logic [31:0] rx_cnt_reg = '0;

assign s_axis_rx.tready = 1'b1;

always_ff @(posedge clk) begin
    if (s_axis_rx.tvalid && s_axis_rx.tlast) begin
        rx_cnt_reg <= rx_cnt_reg + 1;
    end
    if (rst) begin
        rx_cnt_reg <= '0;
    end
end

assign m_axis_tx.tdata  = '0;
assign m_axis_tx.tkeep  = '0;
assign m_axis_tx.tstrb  = '0;
assign m_axis_tx.tid    = '0;
assign m_axis_tx.tdest  = '0;
assign m_axis_tx.tuser  = '0;
assign m_axis_tx.tlast  = 1'b0;
assign m_axis_tx.tvalid = 1'b0;

assign s_qp_ctx_ready = 1'b1;
assign s_qp_conn_ready = 1'b1;

// SQ: complete signaled requests with an error
telconic_pkg::cqe_t cq_reg = '0;
logic cq_valid_reg = 1'b0;

assign s_sq_ready = !cq_valid_reg || m_cq_ready;
assign m_cq = cq_reg;
assign m_cq_valid = cq_valid_reg;

always_ff @(posedge clk) begin
    if (m_cq_ready) begin
        cq_valid_reg <= 1'b0;
    end

    if (s_sq_valid && s_sq_ready && s_sq.signal) begin
        cq_reg <= '0;
        cq_reg.opcode <= s_sq.opcode;
        cq_reg.qpn <= s_sq.qpn;
        cq_reg.error <= 1'b1;
        cq_reg.status <= telconic_pkg::CQE_ST_INVALID;
        cq_reg.last <= 1'b1;
        cq_valid_reg <= 1'b1;
    end

    if (rst) begin
        cq_valid_reg <= 1'b0;
    end
end

assign s_axis_sq_data.tready = 1'b1;
assign s_axis_rd_rsp.tready = 1'b1;
assign s_axis_rt_rd.tready = 1'b1;

assign m_rd_req = '0;
assign m_rd_req_valid = 1'b0;
assign m_wr_req = '0;
assign m_wr_req_valid = 1'b0;

assign m_axis_wr.tdata  = '0;
assign m_axis_wr.tkeep  = '0;
assign m_axis_wr.tstrb  = '0;
assign m_axis_wr.tid    = '0;
assign m_axis_wr.tdest  = '0;
assign m_axis_wr.tuser  = '0;
assign m_axis_wr.tlast  = 1'b0;
assign m_axis_wr.tvalid = 1'b0;

assign m_rt_wr_cmd = '0;
assign m_rt_wr_cmd_valid = 1'b0;
assign m_rt_rd_cmd = '0;
assign m_rt_rd_cmd_valid = 1'b0;

assign m_axis_rt_wr.tdata  = '0;
assign m_axis_rt_wr.tkeep  = '0;
assign m_axis_rt_wr.tstrb  = '0;
assign m_axis_rt_wr.tid    = '0;
assign m_axis_rt_wr.tdest  = '0;
assign m_axis_rt_wr.tuser  = '0;
assign m_axis_rt_wr.tlast  = 1'b0;
assign m_axis_rt_wr.tvalid = 1'b0;

assign stat_ibv_rx = rx_cnt_reg;
assign stat_ibv_tx = '0;
assign stat_crc_drop = '0;
assign stat_psn_drop = '0;
assign stat_retrans = '0;

assign s_rq_ready = 1'b1;
assign rq_room = '1;
assign stat_rq_post_refused = s_rq_valid;
assign stat_rq_no_buf = 1'b0;
assign stat_rx_unsupported = 1'b0;
assign stat_rq_len_err = 1'b0;
assign stat_rx_stall_drop = 1'b0;
assign stat_qp_failed = 1'b0;
assign qp_err = '0;

`endif

endmodule

`resetall
