// SPDX-License-Identifier: CERN-OHL-S-2.0
/*
 * telconic: RoCEv2 congestion control (DCQCN), clk domain
 *
 * Sits between telconic_net_shim and the RoCE engine:
 *
 *   net RX -> rx_inspect ------------------------------------> engine RX
 *               | CE-marked packet          | CNP received (dropped)
 *               v                           v
 *            cnp_gen (notification point)  dcqcn (reaction point, per-QP rate)
 *               |                           |
 *   net TX <- arbiter <---------- tx_pacer <---------------------- engine TX
 *            (CNPs first)
 *
 * Connection table: QP connection writes (local QPN, remote QPN, remote IP)
 * are snooped on their way to the engine and stored at index
 * local_qpn[CC_W-1:0]. Software must therefore use local QPNs that are
 * unique in their low CC_W bits. IPv6 is assumed when remote_ip[127:32] != 0.
 */

`resetall
`timescale 1ns / 1ps
`default_nettype none

module telconic_cc #(
    parameter int CC_W = 4
)
(
    input  wire logic                               clk,
    input  wire logic                               rst,

    telconic_axis_if.snk                                s_axis_net_rx,
    telconic_axis_if.src                                m_axis_eng_rx,
    telconic_axis_if.snk                                s_axis_eng_tx,
    telconic_axis_if.src                                m_axis_net_tx,

    // QP connection snoop
    input  telconic_pkg::qp_conn_t                  qp_conn,
    input  wire logic                               qp_conn_fire,

    input  wire logic                               tick_us,
    input  telconic_pkg::cc_cfg_t                   cfg,
    input  telconic_pkg::net_cfg_t                  net_cfg,

    // status
    input  wire logic [CC_W-1:0]                    stat_sel,
    output wire logic [telconic_pkg::RATE_W-1:0]    stat_rc,
    output wire logic [telconic_pkg::RATE_W-1:0]    stat_rt,
    output wire logic [telconic_pkg::ALPHA_W-1:0]   stat_alpha,
    output wire logic                               stat_active,

    output wire logic                               stat_ce_rx,
    output wire logic                               stat_cnp_rx,
    output wire logic                               stat_cnp_tx,
    output wire logic                               stat_cnp_suppressed,
    output wire logic                               stat_pacer_stall
);

import telconic_pkg::*;

localparam int N_CC = 2**CC_W;
localparam int NET_W = s_axis_net_rx.DATA_W;

// ---------------------------------------------------------------------------
// Microsecond counter (CNP rate limit timestamps)
// ---------------------------------------------------------------------------

logic [15:0] now_us_reg = '0;

always_ff @(posedge clk) begin
    if (tick_us) now_us_reg <= now_us_reg + 1;
    if (rst) now_us_reg <= '0;
end

// ---------------------------------------------------------------------------
// Connection table
// ---------------------------------------------------------------------------

cc_qp_t tbl_reg[N_CC];

logic            qp_reset_valid_reg = 1'b0;
logic [CC_W-1:0] qp_reset_idx_reg = '0;

always_ff @(posedge clk) begin
    qp_reset_valid_reg <= 1'b0;

    if (qp_conn_fire) begin
        automatic int i = int'(qp_conn.local_qpn[CC_W-1:0]);
        tbl_reg[i].valid <= 1'b1;
        tbl_reg[i].v6 <= |qp_conn.remote_ip_address[127:32];
        tbl_reg[i].local_qpn <= qp_conn.local_qpn;
        tbl_reg[i].remote_qpn <= qp_conn.remote_qpn;
        tbl_reg[i].remote_ip <= qp_conn.remote_ip_address;
        qp_reset_valid_reg <= 1'b1;
        qp_reset_idx_reg <= qp_conn.local_qpn[CC_W-1:0];
    end

    if (rst) begin
        qp_reset_valid_reg <= 1'b0;
        for (int n = 0; n < N_CC; n++) begin
            tbl_reg[n].valid <= 1'b0;
        end
    end
end

// ---------------------------------------------------------------------------
// RX inspection
// ---------------------------------------------------------------------------

wire         ce_valid;
wire [23:0]  ce_qpn;
wire [127:0] ce_src_ip;
wire         ce_v6;
wire         cnp_valid;
wire [23:0]  cnp_qpn;

telconic_roce_rx_inspect
rx_inspect_inst (
    .clk(clk),
    .rst(rst),
    .s_axis(s_axis_net_rx),
    .m_axis(m_axis_eng_rx),
    .ce_valid(ce_valid),
    .ce_qpn(ce_qpn),
    .ce_src_ip(ce_src_ip),
    .ce_v6(ce_v6),
    .cnp_valid(cnp_valid),
    .cnp_qpn(cnp_qpn)
);

// resolve local QPN -> cc index (registered)
function automatic logic tbl_match(input cc_qp_t e, input logic [23:0] qpn);
    return e.valid && qpn[23:16] == 8'd0 && e.local_qpn == qpn[15:0];
endfunction

logic            ce_ev_valid_reg = 1'b0;
logic [CC_W-1:0] ce_ev_idx_reg = '0;
logic [23:0]     ce_ev_qpn_reg = '0;
logic [127:0]    ce_ev_ip_reg = '0;
logic            ce_ev_v6_reg = 1'b0;

logic            cnp_ev_valid_reg = 1'b0;
logic [CC_W-1:0] cnp_ev_idx_reg = '0;

logic stat_ce_reg = 1'b0;
logic stat_cnp_rx_reg = 1'b0;

assign stat_ce_rx = stat_ce_reg;
assign stat_cnp_rx = stat_cnp_rx_reg;

always_ff @(posedge clk) begin
    ce_ev_valid_reg <= 1'b0;
    cnp_ev_valid_reg <= 1'b0;
    stat_ce_reg <= ce_valid;
    stat_cnp_rx_reg <= cnp_valid;

    if (ce_valid) begin
        ce_ev_valid_reg <= tbl_match(tbl_reg[ce_qpn[CC_W-1:0]], ce_qpn);
        ce_ev_idx_reg <= ce_qpn[CC_W-1:0];
        ce_ev_qpn_reg <= tbl_reg[ce_qpn[CC_W-1:0]].remote_qpn;
        ce_ev_ip_reg <= ce_src_ip;
        ce_ev_v6_reg <= ce_v6;
    end

    if (cnp_valid) begin
        cnp_ev_valid_reg <= tbl_match(tbl_reg[cnp_qpn[CC_W-1:0]], cnp_qpn);
        cnp_ev_idx_reg <= cnp_qpn[CC_W-1:0];
    end

    if (rst) begin
        ce_ev_valid_reg <= 1'b0;
        cnp_ev_valid_reg <= 1'b0;
        stat_ce_reg <= 1'b0;
        stat_cnp_rx_reg <= 1'b0;
    end
end

// ---------------------------------------------------------------------------
// Notification point
// ---------------------------------------------------------------------------

telconic_axis_if #(.DATA_W(NET_W), .KEEP_EN(1), .LAST_EN(1), .USER_EN(1), .USER_W(1)) tx_arb_in[2](), tx_arb_out();

telconic_cnp_gen #(
    .CC_W(CC_W)
)
cnp_gen_inst (
    .clk(clk),
    .rst(rst),

    .s_ev_valid(ce_ev_valid_reg),
    .s_ev_idx(ce_ev_idx_reg),
    .s_ev_dst_qpn(ce_ev_qpn_reg),
    .s_ev_dst_ip(ce_ev_ip_reg),
    .s_ev_v6(ce_ev_v6_reg),

    .m_axis(tx_arb_in[0]),

    .enable(cfg.np_en),
    .local_ip(net_cfg.local_ip),
    .local_ip6(net_cfg.local_ip6),
    .cfg_dscp(cfg.cnp_dscp),
    .cfg_interval_us(cfg.cnp_interval),
    .now_us(now_us_reg),

    .stat_cnp_sent(stat_cnp_tx),
    .stat_cnp_suppressed(stat_cnp_suppressed)
);

// ---------------------------------------------------------------------------
// Reaction point
// ---------------------------------------------------------------------------

wire [RATE_W-1:0] rate[N_CC];
wire              active[N_CC];

wire             sent_valid;
wire [CC_W-1:0]  sent_idx;
wire [15:0]      sent_len;

telconic_dcqcn #(
    .CC_W(CC_W)
)
dcqcn_inst (
    .clk(clk),
    .rst(rst),

    .tick_us(tick_us),
    .cfg(cfg),

    .qp_reset_valid(qp_reset_valid_reg),
    .qp_reset_idx(qp_reset_idx_reg),

    .cnp_valid(cnp_ev_valid_reg),
    .cnp_idx(cnp_ev_idx_reg),

    .sent_valid(sent_valid),
    .sent_idx(sent_idx),
    .sent_len(sent_len),

    .rate(rate),
    .active(active),

    .stat_sel(stat_sel),
    .stat_rc(stat_rc),
    .stat_rt(stat_rt),
    .stat_alpha(stat_alpha),
    .stat_active(stat_active)
);

telconic_tx_pacer #(
    .CC_W(CC_W)
)
pacer_inst (
    .clk(clk),
    .rst(rst),

    .s_axis(s_axis_eng_tx),
    .m_axis(tx_arb_in[1]),

    .tick_us(tick_us),
    .cfg(cfg),
    .qp_tbl(tbl_reg),
    .rate(rate),
    .active(active),

    .sent_valid(sent_valid),
    .sent_idx(sent_idx),
    .sent_len(sent_len),

    .stat_stall(stat_pacer_stall)
);

// CNPs (port 0) have priority over engine traffic
telconic_axis_arb_mux #(
    .S_COUNT(2),
    .UPDATE_TID(1'b0),
    .ARB_ROUND_ROBIN(1'b0),
    .ARB_LSB_HIGH_PRIO(1'b1)
)
tx_arb_inst (
    .clk(clk),
    .rst(rst),
    .s_axis(tx_arb_in),
    .m_axis(tx_arb_out)
);

telconic_axis_register
tx_out_inst (
    .clk(clk),
    .rst(rst),
    .s_axis(tx_arb_out),
    .m_axis(m_axis_net_tx)
);

endmodule

`resetall
