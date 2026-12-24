// SPDX-License-Identifier: CERN-OHL-S-2.0
/*
 * telconic: per-port network shim between the MAC, NIC core and the RoCE engine
 *
 * RX: MAC -> classifier -> NIC core           (other frames, MAC RX clock)
 *                       -> CDC/width FIFO -> Ethernet strip -> RoCE engine
 *                                              (RoCE frames, clk, NET_W)
 * TX: RoCE engine -> Ethernet insert -> CDC/width FIFO -+
 *     NIC core ---------------------------------------- arbiter -> MAC
 *     RoCE frames carry tid MSB = 1; their MAC completions are dropped
 *     before they reach NIC core.
 *
 * Clock domains: mac_rx_clk, mac_tx_clk (MAC), clk (core and RoCE engine).
 * Configuration inputs are in clk and are quasi-static: change them only while
 * RoCE is disabled (cfg.ipv4_en = cfg.ipv6_en = 0).
 *
 * VLAN: RX accepts untagged and 802.1Q-tagged RoCE frames (optional VID
 * filter); TX tags RoCE frames when cfg.vlan_tx_en is set.
 * IPv6: RoCEv2 over IPv6 is classified, stripped and encapsulated the same way.
 * PFC: with cfg.pfc_en, m_mac_tx_pfc_req requests a PFC pause for
 * cfg.pfc_prio while the RoCE RX FIFO holds at least cfg.pfc_xoff bytes, and
 * releases it at cfg.pfc_xon bytes or less (connect to the MAC's tx_pfc_req).
 */

`resetall
`timescale 1ns / 1ps
`default_nettype none

module telconic_net_shim #(
    parameter int NEIGH_N = 8,
    parameter int ROCE_RX_FIFO_DEPTH = 16384,
    parameter int ROCE_TX_FIFO_DEPTH = 16384
)
(
    input  wire logic          clk,
    input  wire logic          rst,

    /*
     * MAC side
     */
    input  wire logic          mac_rx_clk,
    input  wire logic          mac_rx_rst,
    telconic_axis_if.snk           s_mac_axis_rx,

    input  wire logic          mac_tx_clk,
    input  wire logic          mac_tx_rst,
    telconic_axis_if.src           m_mac_axis_tx,
    telconic_axis_if.snk           s_mac_axis_tx_cpl,

    /*
     * NIC core side (MAC clock domains, same format as the MAC)
     */
    telconic_axis_if.src           m_core_axis_rx,
    telconic_axis_if.snk           s_core_axis_tx,
    telconic_axis_if.src           m_core_axis_tx_cpl,

    /*
     * RoCE engine side (clk, IPv4 packets without Ethernet header)
     */
    telconic_axis_if.src           m_roce_axis_rx,
    telconic_axis_if.snk           s_roce_axis_tx,

    /*
     * Configuration (clk)
     */
    input  telconic_pkg::net_cfg_t cfg,
    input  telconic_pkg::neigh_t   neigh[NEIGH_N],

    /*
     * Statistics (clk, one-cycle pulses)
     */
    output wire logic          stat_rx_roce_pkt,
    output wire logic          stat_rx_roce_overflow,
    output wire logic          stat_rx_roce_bad_frame,
    output wire logic          stat_tx_roce_pkt,
    output wire logic          stat_tx_neigh_miss,

    /*
     * PFC pause request to the MAC (mac_tx_clk), one bit per priority
     */
    output wire logic [7:0]    m_mac_tx_pfc_req
);

localparam int MAC_DATA_W = s_mac_axis_rx.DATA_W;
localparam int NET_W = m_roce_axis_rx.DATA_W;
localparam int TX_ID_W = m_mac_axis_tx.ID_W;

// ---------------------------------------------------------------------------
// Configuration into the MAC RX domain (quasi-static)
// ---------------------------------------------------------------------------

(* ASYNC_REG = "TRUE" *) telconic_pkg::net_cfg_t rx_cfg_sync_1_reg = '0;
(* ASYNC_REG = "TRUE" *) telconic_pkg::net_cfg_t rx_cfg_sync_2_reg = '0;

always_ff @(posedge mac_rx_clk) begin
    rx_cfg_sync_1_reg <= cfg;
    rx_cfg_sync_2_reg <= rx_cfg_sync_1_reg;

    if (mac_rx_rst) begin
        rx_cfg_sync_1_reg <= '0;
        rx_cfg_sync_2_reg <= '0;
    end
end

// ---------------------------------------------------------------------------
// RX
// ---------------------------------------------------------------------------

telconic_axis_if #(
    .DATA_W(MAC_DATA_W),
    .USER_EN(1),
    .USER_W(s_mac_axis_rx.USER_W)
) rx_roce_mac();

telconic_rx_classify
rx_classify_inst (
    .clk(mac_rx_clk),
    .rst(mac_rx_rst),

    .s_axis(s_mac_axis_rx),
    .m_axis_nic(m_core_axis_rx),
    .m_axis_roce(rx_roce_mac),

    .cfg(rx_cfg_sync_2_reg),

    .stat_roce_frame(),
    .stat_nic_frame()
);

telconic_axis_if #(
    .DATA_W(NET_W),
    .USER_EN(1),
    .USER_W(1)
) rx_roce_eth();

wire [$clog2(ROCE_RX_FIFO_DEPTH):0] rx_roce_fifo_depth;

telconic_axis_async_fifo_adapter #(
    .DEPTH(ROCE_RX_FIFO_DEPTH),
    .RAM_PIPELINE(2),
    .FRAME_FIFO(1),
    .USER_BAD_FRAME_VALUE(1'b1),
    .USER_BAD_FRAME_MASK(1'b1),
    .DROP_OVERSIZE_FRAME(1),
    .DROP_BAD_FRAME(1),
    .DROP_WHEN_FULL(1)
)
rx_fifo_inst (
    .s_clk(mac_rx_clk),
    .s_rst(mac_rx_rst),
    .s_axis(rx_roce_mac),

    .m_clk(clk),
    .m_rst(rst),
    .m_axis(rx_roce_eth),

    .s_pause_req(1'b0),
    .s_pause_ack(),
    .m_pause_req(1'b0),
    .m_pause_ack(),

    .s_status_depth(rx_roce_fifo_depth),
    .s_status_depth_commit(),
    .s_status_overflow(),
    .s_status_bad_frame(),
    .s_status_good_frame(),
    .m_status_depth(),
    .m_status_depth_commit(),
    .m_status_overflow(stat_rx_roce_overflow),
    .m_status_bad_frame(stat_rx_roce_bad_frame),
    .m_status_good_frame()
);

// ---------------------------------------------------------------------------
// PFC: pause the peer while the RoCE RX FIFO is filling (MAC RX clock),
// with hysteresis between XOFF and XON; then cross to the MAC TX clock
// ---------------------------------------------------------------------------

logic pfc_xoff_reg = 1'b0;

always_ff @(posedge mac_rx_clk) begin
    if (!rx_cfg_sync_2_reg.pfc_en) begin
        pfc_xoff_reg <= 1'b0;
    end else if (32'(rx_roce_fifo_depth) >= 32'(rx_cfg_sync_2_reg.pfc_xoff)) begin
        pfc_xoff_reg <= 1'b1;
    end else if (32'(rx_roce_fifo_depth) <= 32'(rx_cfg_sync_2_reg.pfc_xon)) begin
        pfc_xoff_reg <= 1'b0;
    end

    if (mac_rx_rst) begin
        pfc_xoff_reg <= 1'b0;
    end
end

// decode into registers, so that the synchronizer inputs cannot glitch
logic [7:0] pfc_req_rx_reg = '0;

always_ff @(posedge mac_rx_clk) begin
    pfc_req_rx_reg <= pfc_xoff_reg ? 8'(1) << rx_cfg_sync_2_reg.pfc_prio : 8'd0;

    if (mac_rx_rst) begin
        pfc_req_rx_reg <= '0;
    end
end

(* ASYNC_REG = "TRUE" *) logic [7:0] pfc_sync_1_reg = '0;
(* ASYNC_REG = "TRUE" *) logic [7:0] pfc_sync_2_reg = '0;

always_ff @(posedge mac_tx_clk) begin
    pfc_sync_1_reg <= pfc_req_rx_reg;
    pfc_sync_2_reg <= pfc_sync_1_reg;

    if (mac_tx_rst) begin
        pfc_sync_1_reg <= '0;
        pfc_sync_2_reg <= '0;
    end
end

assign m_mac_tx_pfc_req = pfc_sync_2_reg;

telconic_eth_strip
eth_strip_inst (
    .clk(clk),
    .rst(rst),
    .s_axis(rx_roce_eth),
    .m_axis(m_roce_axis_rx)
);

assign stat_rx_roce_pkt = m_roce_axis_rx.tvalid && m_roce_axis_rx.tready && m_roce_axis_rx.tlast;

// ---------------------------------------------------------------------------
// TX
// ---------------------------------------------------------------------------

telconic_axis_if #(
    .DATA_W(NET_W),
    .USER_EN(1),
    .USER_W(1)
) tx_roce_eth();

telconic_eth_insert #(
    .NEIGH_N(NEIGH_N)
)
eth_insert_inst (
    .clk(clk),
    .rst(rst),

    .s_axis(s_roce_axis_tx),
    .m_axis(tx_roce_eth),

    .cfg(cfg),
    .neigh(neigh),

    .stat_pkt(stat_tx_roce_pkt),
    .stat_neigh_miss(stat_tx_neigh_miss)
);

telconic_axis_if #(
    .DATA_W(MAC_DATA_W),
    .USER_EN(1),
    .USER_W(1)
) tx_roce_mac();

telconic_axis_async_fifo_adapter #(
    .DEPTH(ROCE_TX_FIFO_DEPTH),
    .RAM_PIPELINE(2),
    .FRAME_FIFO(1),
    .USER_BAD_FRAME_VALUE(1'b1),
    .USER_BAD_FRAME_MASK(1'b1),
    .DROP_OVERSIZE_FRAME(1),
    .DROP_BAD_FRAME(1),
    .DROP_WHEN_FULL(0)
)
tx_fifo_inst (
    .s_clk(clk),
    .s_rst(rst),
    .s_axis(tx_roce_eth),

    .m_clk(mac_tx_clk),
    .m_rst(mac_tx_rst),
    .m_axis(tx_roce_mac),

    .s_pause_req(1'b0),
    .s_pause_ack(),
    .m_pause_req(1'b0),
    .m_pause_ack(),

    .s_status_depth(),
    .s_status_depth_commit(),
    .s_status_overflow(),
    .s_status_bad_frame(),
    .s_status_good_frame(),
    .m_status_depth(),
    .m_status_depth_commit(),
    .m_status_overflow(),
    .m_status_bad_frame(),
    .m_status_good_frame()
);

// arbiter inputs carry tid explicitly (ID_EN=1): MSB 0 = NIC core, 1 = RoCE
telconic_axis_if #(
    .DATA_W(MAC_DATA_W),
    .ID_EN(1),
    .ID_W(TX_ID_W),
    .USER_EN(1),
    .USER_W(m_mac_axis_tx.USER_W)
) tx_arb_in[2](), tx_arb_out();

assign tx_arb_in[0].tdata  = s_core_axis_tx.tdata;
assign tx_arb_in[0].tkeep  = s_core_axis_tx.tkeep;
assign tx_arb_in[0].tstrb  = s_core_axis_tx.tstrb;
assign tx_arb_in[0].tid    = {1'b0, s_core_axis_tx.tid[TX_ID_W-2:0]};
assign tx_arb_in[0].tdest  = '0;
assign tx_arb_in[0].tuser  = s_core_axis_tx.tuser;
assign tx_arb_in[0].tlast  = s_core_axis_tx.tlast;
assign tx_arb_in[0].tvalid = s_core_axis_tx.tvalid;
assign s_core_axis_tx.tready = tx_arb_in[0].tready;

assign tx_arb_in[1].tdata  = tx_roce_mac.tdata;
assign tx_arb_in[1].tkeep  = tx_roce_mac.tkeep;
assign tx_arb_in[1].tstrb  = tx_roce_mac.tkeep;
assign tx_arb_in[1].tid    = {1'b1, {(TX_ID_W-1){1'b0}}};
assign tx_arb_in[1].tdest  = '0;
assign tx_arb_in[1].tuser  = '0;
assign tx_arb_in[1].tlast  = tx_roce_mac.tlast;
assign tx_arb_in[1].tvalid = tx_roce_mac.tvalid;
assign tx_roce_mac.tready = tx_arb_in[1].tready;

telconic_axis_arb_mux #(
    .S_COUNT(2),
    .UPDATE_TID(1'b0),
    .ARB_ROUND_ROBIN(1'b1),
    .ARB_LSB_HIGH_PRIO(1'b1)
)
tx_arb_inst (
    .clk(mac_tx_clk),
    .rst(mac_tx_rst),
    .s_axis(tx_arb_in),
    .m_axis(tx_arb_out)
);

// The MAC reads tid even when its interface has ID_EN=0, so drive it directly.
telconic_axis_pass
tx_out_inst (
    .s_axis(tx_arb_out),
    .m_axis(m_mac_axis_tx)
);

telconic_tx_cpl_filter
tx_cpl_filter_inst (
    .s_axis_cpl(s_mac_axis_tx_cpl),
    .m_axis_cpl(m_core_axis_tx_cpl),
    .stat_roce_cpl()
);

endmodule

`resetall
