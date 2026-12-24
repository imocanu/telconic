// SPDX-License-Identifier: CERN-OHL-S-2.0
/*
 * telconic: RX frame classifier (MAC RX clock domain)
 *
 * Splits the MAC receive stream into RoCEv2 frames and all other frames.
 * A frame goes to m_axis_roce when:
 *   - it is untagged, or carries one 802.1Q tag (TPID 0x8100) and either
 *     vlan_rx_filter is 0 or the VID equals vlan_vid
 *   - IPv4 (ipv4_en): EtherType 0x0800, IHL 5, not a fragment, protocol 17,
 *     destination = local_ip
 *   - IPv6 (ipv6_en): EtherType 0x86DD, next header 17 (no extension
 *     headers), destination = local_ip6
 *   - UDP destination port 4791
 * All other frames go to m_axis_nic unchanged (tuser carries the bad-frame
 * flag and the PTP timestamp), so Linux still sees ARP, ND, other VLANs etc.
 *
 * Header bytes 0..61 are collected while the frame is buffered in a small FIFO;
 * the decision is made two cycles after byte 61 or tlast. The MAC RX stream
 * has no backpressure, so both outputs must always accept data.
 *
 * cfg is quasi-static: change it only while RoCE is disabled.
 */

`resetall
`timescale 1ns / 1ps
`default_nettype none

module telconic_rx_classify #(
    parameter int DATA_FIFO_DEPTH = 32,
    parameter int DEC_FIFO_DEPTH = 8
)
(
    input  wire logic               clk,
    input  wire logic               rst,

    telconic_axis_if.snk                s_axis,
    telconic_axis_if.src                m_axis_nic,
    telconic_axis_if.src                m_axis_roce,

    input  telconic_pkg::net_cfg_t  cfg,

    output wire logic               stat_roce_frame,
    output wire logic               stat_nic_frame
);

import telconic_pkg::*;

localparam int DATA_W = s_axis.DATA_W;
localparam int KEEP_W = s_axis.KEEP_W;
localparam int USER_W = s_axis.USER_W;
localparam int BYTES = KEEP_W;

// up to the UDP destination port of a VLAN-tagged IPv6 frame: 18 + 40 + 4
localparam int HDR_BYTES = ETH_VLAN_HDR_BYTES + IPV6_HDR_BYTES + 4;
localparam int HDR_BEATS = (HDR_BYTES + BYTES - 1) / BYTES;
localparam int BEAT_CNT_W = $clog2(HDR_BEATS + 1) + 1;

if (DATA_W != BYTES*8)
    $fatal(0, "Error: telconic_rx_classify needs byte-granular tkeep (instance %m)");

// ---------------------------------------------------------------------------
// Input side: data FIFO and header capture
// ---------------------------------------------------------------------------

localparam int ENTRY_W = DATA_W + KEEP_W + USER_W + 1;

wire               data_fifo_s_ready;
wire [ENTRY_W-1:0] data_fifo_m_data;
wire               data_fifo_m_valid;
logic              data_fifo_m_ready;

wire               dec_fifo_s_ready;
wire               dec_fifo_s_valid;
wire               dec_fifo_s_data;
wire               dec_fifo_m_data;
wire               dec_fifo_m_valid;
logic              dec_fifo_m_ready;

assign s_axis.tready = data_fifo_s_ready && dec_fifo_s_ready;

wire in_xfer = s_axis.tvalid && s_axis.tready;

telconic_sync_fifo #(
    .WIDTH(ENTRY_W),
    .DEPTH(DATA_FIFO_DEPTH)
)
data_fifo_inst (
    .clk(clk),
    .rst(rst),
    .s_data({s_axis.tlast, s_axis.tuser, s_axis.tkeep, s_axis.tdata}),
    .s_valid(s_axis.tvalid && dec_fifo_s_ready),
    .s_ready(data_fifo_s_ready),
    .m_data(data_fifo_m_data),
    .m_valid(data_fifo_m_valid),
    .m_ready(data_fifo_m_ready),
    .count()
);

telconic_sync_fifo #(
    .WIDTH(1),
    .DEPTH(DEC_FIFO_DEPTH)
)
dec_fifo_inst (
    .clk(clk),
    .rst(rst),
    .s_data(dec_fifo_s_data),
    .s_valid(dec_fifo_s_valid),
    .s_ready(dec_fifo_s_ready),
    .m_data(dec_fifo_m_data),
    .m_valid(dec_fifo_m_valid),
    .m_ready(dec_fifo_m_ready),
    .count()
);

logic [7:0] hdr_reg[HDR_BYTES];
logic [7:0] hdr_cur[HDR_BYTES];
logic [BEAT_CNT_W-1:0] beat_cnt_reg = '0;
logic decided_reg = 1'b0;
logic dec_pending_reg = 1'b0;       // hdr_reg holds a header to classify
logic dec_complete_reg = 1'b0;      // all HDR_BYTES were received

// header bytes including the current beat
always_comb begin
    for (int b = 0; b < HDR_BYTES; b++) begin
        hdr_cur[b] = hdr_reg[b];
    end
    for (int i = 0; i < BYTES; i++) begin
        for (int b = 0; b < HDR_BYTES; b++) begin
            if (int'(beat_cnt_reg)*BYTES + i == b) begin
                hdr_cur[b] = s_axis.tdata[i*8 +: 8];
            end
        end
    end
end

// ---------------------------------------------------------------------------
// Parse (from hdr_reg, the cycle after the last header beat)
// ---------------------------------------------------------------------------

wire        is_tagged = {hdr_reg[12], hdr_reg[13]} == ETH_TYPE_VLAN;
wire [11:0] vid       = {hdr_reg[14][3:0], hdr_reg[15]};
wire [15:0] eth_type  = is_tagged ? {hdr_reg[16], hdr_reg[17]} : {hdr_reg[12], hdr_reg[13]};

// bytes of the IP header (after the optional VLAN tag)
localparam int L3_BYTES = IPV6_HDR_BYTES + 4;

logic [7:0]   l3[L3_BYTES];
logic [31:0]  v4_dst;
logic [127:0] v6_dst;

always_comb begin
    for (int k = 0; k < L3_BYTES; k++) begin
        l3[k] = is_tagged ? hdr_reg[ETH_VLAN_HDR_BYTES + k] : hdr_reg[ETH_HDR_BYTES + k];
    end
    for (int i = 0; i < 4; i++) begin
        v4_dst[(3-i)*8 +: 8] = l3[16 + i];
    end
    for (int i = 0; i < 16; i++) begin
        v6_dst[(15-i)*8 +: 8] = l3[24 + i];
    end
end

wire [7:0] l3_b0 = l3[0];
wire [7:0] l3_b6 = l3[6];

// field comparisons, registered before they are combined
logic cmp_valid_reg = 1'b0;
logic cmp_complete_reg = 1'b0;
logic cmp_vlan_ok_reg = 1'b0;
logic cmp_v4_hdr_reg = 1'b0;
logic cmp_v4_port_reg = 1'b0;
logic cmp_v4_dst_reg = 1'b0;
logic cmp_v6_hdr_reg = 1'b0;
logic cmp_v6_port_reg = 1'b0;
logic cmp_v6_dst_hi_reg = 1'b0;
logic cmp_v6_dst_lo_reg = 1'b0;

always_ff @(posedge clk) begin
    if (dec_fifo_s_ready) begin
        cmp_valid_reg <= dec_pending_reg;
        cmp_complete_reg <= dec_complete_reg;
        cmp_vlan_ok_reg <= !is_tagged || !cfg.vlan_rx_filter || vid == cfg.vlan_vid;

        cmp_v4_hdr_reg <= cfg.ipv4_en
            && eth_type == ETH_TYPE_IPV4
            && l3_b0 == 8'h45
            && {l3_b6[5:0], l3[7]} == 14'd0        // MF = 0, fragment offset = 0
            && l3[9] == 8'd17;
        cmp_v4_port_reg <= {l3[22], l3[23]} == ROCE_UDP_PORT;
        cmp_v4_dst_reg <= v4_dst == cfg.local_ip;

        cmp_v6_hdr_reg <= cfg.ipv6_en
            && eth_type == ETH_TYPE_IPV6
            && l3_b0[7:4] == 4'd6
            && l3_b6 == 8'd17;
        cmp_v6_port_reg <= {l3[42], l3[43]} == ROCE_UDP_PORT;
        cmp_v6_dst_hi_reg <= v6_dst[127:64] == cfg.local_ip6[127:64];
        cmp_v6_dst_lo_reg <= v6_dst[63:0] == cfg.local_ip6[63:0];
    end

    if (rst) begin
        cmp_valid_reg <= 1'b0;
    end
end

wire is_v4 = cmp_v4_hdr_reg && cmp_v4_port_reg && cmp_v4_dst_reg;
wire is_v6 = cmp_v6_hdr_reg && cmp_v6_port_reg && cmp_v6_dst_hi_reg && cmp_v6_dst_lo_reg;

wire hdr_complete = (int'(beat_cnt_reg) + 1) * BYTES >= HDR_BYTES;

// RoCE frames are at least 62 bytes, so a frame that ends earlier is not RoCE;
// the header fields checked lie inside the received bytes otherwise
wire is_roce = cmp_complete_reg && cmp_vlan_ok_reg && (is_v4 || is_v6);

// If the decision FIFO is full, s_axis.tready is low and all stages hold their
// values, so no decision is lost.
assign dec_fifo_s_valid = cmp_valid_reg;
assign dec_fifo_s_data = is_roce;

always_ff @(posedge clk) begin
    if (dec_fifo_s_ready) begin
        dec_pending_reg <= 1'b0;
    end

    if (in_xfer) begin
        for (int b = 0; b < HDR_BYTES; b++) begin
            hdr_reg[b] <= hdr_cur[b];
        end

        if (!hdr_complete) begin
            beat_cnt_reg <= beat_cnt_reg + 1;
        end

        if (!decided_reg && (hdr_complete || s_axis.tlast)) begin
            dec_pending_reg <= 1'b1;
            dec_complete_reg <= hdr_complete;
            decided_reg <= 1'b1;
        end

        if (s_axis.tlast) begin
            beat_cnt_reg <= '0;
            decided_reg <= 1'b0;
        end
    end

    if (rst) begin
        beat_cnt_reg <= '0;
        decided_reg <= 1'b0;
        dec_pending_reg <= 1'b0;
    end
end

// ---------------------------------------------------------------------------
// Output side: route whole frames
// ---------------------------------------------------------------------------

wire [DATA_W-1:0] out_data = data_fifo_m_data[0 +: DATA_W];
wire [KEEP_W-1:0] out_keep = data_fifo_m_data[DATA_W +: KEEP_W];
wire [USER_W-1:0] out_user = data_fifo_m_data[DATA_W+KEEP_W +: USER_W];
wire              out_last = data_fifo_m_data[ENTRY_W-1];

logic in_frame_reg = 1'b0;
logic route_reg = 1'b0;

wire route_valid = in_frame_reg || dec_fifo_m_valid;
wire route_cur = in_frame_reg ? route_reg : dec_fifo_m_data;
wire out_valid = data_fifo_m_valid && route_valid;
wire out_ready = route_cur ? m_axis_roce.tready : m_axis_nic.tready;
wire out_xfer = out_valid && out_ready;

assign data_fifo_m_ready = route_valid && out_ready;
assign dec_fifo_m_ready = !in_frame_reg && out_xfer;

assign m_axis_nic.tdata  = out_data;
assign m_axis_nic.tkeep  = out_keep;
assign m_axis_nic.tstrb  = out_keep;
assign m_axis_nic.tid    = '0;
assign m_axis_nic.tdest  = '0;
assign m_axis_nic.tuser  = out_user;
assign m_axis_nic.tlast  = out_last;
assign m_axis_nic.tvalid = out_valid && !route_cur;

assign m_axis_roce.tdata  = out_data;
assign m_axis_roce.tkeep  = out_keep;
assign m_axis_roce.tstrb  = out_keep;
assign m_axis_roce.tid    = '0;
assign m_axis_roce.tdest  = '0;
assign m_axis_roce.tuser  = out_user;
assign m_axis_roce.tlast  = out_last;
assign m_axis_roce.tvalid = out_valid && route_cur;

logic stat_roce_frame_reg = 1'b0;
logic stat_nic_frame_reg = 1'b0;

assign stat_roce_frame = stat_roce_frame_reg;
assign stat_nic_frame = stat_nic_frame_reg;

always_ff @(posedge clk) begin
    stat_roce_frame_reg <= 1'b0;
    stat_nic_frame_reg <= 1'b0;

    if (out_xfer) begin
        if (!in_frame_reg) begin
            route_reg <= dec_fifo_m_data;
        end
        in_frame_reg <= !out_last;

        if (out_last) begin
            stat_roce_frame_reg <= route_cur;
            stat_nic_frame_reg <= !route_cur;
        end
    end

    if (rst) begin
        in_frame_reg <= 1'b0;
        stat_roce_frame_reg <= 1'b0;
        stat_nic_frame_reg <= 1'b0;
    end
end

endmodule

`resetall
