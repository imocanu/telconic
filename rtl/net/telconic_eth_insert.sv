// SPDX-License-Identifier: CERN-OHL-S-2.0
/*
 * telconic: add an Ethernet header to each IP packet
 *
 * - EtherType from the IP version: 0x0800 (IPv4) or 0x86DD (IPv6).
 * - With cfg.vlan_tx_en, an 802.1Q tag {PCP, DEI=0, VID} is added (18-byte
 *   header). The PCP selects the PFC priority on the switch.
 * - The destination MAC comes from the neighbor table, looked up by the IP
 *   destination address (IPv4 bytes 16..19, IPv6 bytes 24..39). Packets with
 *   no matching entry are dropped and counted.
 * - With cfg.qos_en, DSCP and ECN of the packet are set to cfg.dscp/cfg.ecn
 *   (ECT(0) lets switches mark congestion for DCQCN). Packets whose first beat
 *   has tuser[0] = 1 (CNPs built by telconic) keep their own DSCP/ECN.
 * - The IPv4 header checksum is recomputed (IHL 5). The ICRC does not cover
 *   TOS/traffic class, TTL or the IPv4 checksum, so these changes keep it valid.
 *
 * tkeep must be contiguous from bit 0, only the last beat of a packet may be
 * partial, and the first beat must hold the full IP header (40 bytes).
 *
 * Two pipeline stages: the first rewrites the QoS field, adds up the checksum
 * and looks up the neighbor; the second folds the checksum, builds the header
 * and shifts the data. Match and MAC are registered together, so a table update
 * cannot give a waiting packet the MAC of another entry.
 */

`resetall
`timescale 1ns / 1ps
`default_nettype none

module telconic_eth_insert #(
    parameter int NEIGH_N = 8
)
(
    input  wire logic               clk,
    input  wire logic               rst,

    telconic_axis_if.snk                s_axis,
    telconic_axis_if.src                m_axis,

    input  telconic_pkg::net_cfg_t  cfg,
    input  telconic_pkg::neigh_t    neigh[NEIGH_N],

    output wire logic               stat_pkt,
    output wire logic               stat_neigh_miss
);

import telconic_pkg::*;

localparam int DATA_W = s_axis.DATA_W;
localparam int B = s_axis.KEEP_W;
localparam int S0 = ETH_HDR_BYTES;
localparam int S1 = ETH_VLAN_HDR_BYTES;

if (B < IPV6_HDR_BYTES || S1 >= B)
    $fatal(0, "Error: the first beat must hold the 40-byte IPv6 header (instance %m)");

// ---------------------------------------------------------------------------
// Stage 1: QoS rewrite, checksum sum, neighbor lookup (used on first beats)
// ---------------------------------------------------------------------------

wire [7:0] in_b0 = s_axis.tdata[0 +: 8];
wire       pkt_v6 = in_b0[7:4] == 4'd6;
wire       keep_qos = s_axis.tuser[0];

logic [DATA_W-1:0] qos_data;

always_comb begin
    qos_data = s_axis.tdata;
    if (cfg.qos_en && !keep_qos) begin
        if (pkt_v6) begin
            // traffic class = {byte0[3:0], byte1[7:4]} = {DSCP, ECN}
            qos_data[0*8 +: 4] = cfg.dscp[5:2];
            qos_data[1*8+4 +: 4] = {cfg.dscp[1:0], cfg.ecn};
        end else begin
            qos_data[1*8 +: 8] = {cfg.dscp, cfg.ecn};
        end
    end
end

// IPv4 header checksum over bytes 0..19 with bytes 10..11 treated as zero
logic [19:0] ip_sum;

always_comb begin
    ip_sum = '0;
    for (int w = 0; w < 10; w++) begin
        if (w != 5) begin
            ip_sum = ip_sum + {qos_data[(2*w)*8 +: 8], qos_data[(2*w+1)*8 +: 8]};
        end
    end
end

// destination address
logic [127:0] dst_ip;

always_comb begin
    dst_ip = '0;
    if (pkt_v6) begin
        for (int i = 0; i < 16; i++) dst_ip[(15-i)*8 +: 8] = s_axis.tdata[(24+i)*8 +: 8];
    end else begin
        for (int i = 0; i < 4; i++)  dst_ip[(3-i)*8 +: 8] = s_axis.tdata[(16+i)*8 +: 8];
    end
end

logic        hit;
logic [47:0] dst_mac;

always_comb begin
    hit = 1'b0;
    dst_mac = '0;
    for (int n = NEIGH_N-1; n >= 0; n--) begin
        if (neigh[n].valid && neigh[n].v6 == pkt_v6 && neigh[n].ip == dst_ip) begin
            hit = 1'b1;
            dst_mac = neigh[n].mac;
        end
    end
end

// registered beat; s1_ready: stage 2 takes it (or it is empty)
logic               s1_valid_reg = 1'b0;
logic               s1_first_reg = 1'b1;
logic [DATA_W-1:0]  s1_data_reg = '0;
logic [B-1:0]       s1_keep_reg = '0;
logic               s1_last_reg = 1'b0;
logic               s1_v6_reg = 1'b0;
logic [19:0]        s1_ip_sum_reg = '0;
logic               s1_hit_reg = 1'b0;
logic [47:0]        s1_dst_mac_reg = '0;

// next input beat starts a packet
logic               in_first_reg = 1'b1;

wire s2_ready;
wire s1_ready = !s1_valid_reg || s2_ready;

assign s_axis.tready = s1_ready;

always_ff @(posedge clk) begin
    if (s1_ready) begin
        s1_valid_reg <= s_axis.tvalid;
        s1_first_reg <= in_first_reg;
        s1_data_reg <= in_first_reg ? qos_data : s_axis.tdata;
        s1_keep_reg <= s_axis.tkeep;
        s1_last_reg <= s_axis.tlast;
        s1_v6_reg <= pkt_v6;
        s1_ip_sum_reg <= ip_sum;
        s1_hit_reg <= hit;
        s1_dst_mac_reg <= dst_mac;

        if (s_axis.tvalid) begin
            in_first_reg <= s_axis.tlast;
        end
    end

    if (rst) begin
        s1_valid_reg <= 1'b0;
        in_first_reg <= 1'b1;
    end
end

// ---------------------------------------------------------------------------
// Stage 2: checksum, Ethernet header
// ---------------------------------------------------------------------------

logic [15:0] ip_csum;

always_comb begin
    logic [19:0] sum;
    sum = {4'd0, s1_ip_sum_reg[15:0]} + {16'd0, s1_ip_sum_reg[19:16]};
    sum = {4'd0, sum[15:0]} + {16'd0, sum[19:16]};
    ip_csum = ~sum[15:0];
end

logic [DATA_W-1:0] cur_data;

always_comb begin
    cur_data = s1_data_reg;
    if (s1_first_reg && !s1_v6_reg) begin
        cur_data[10*8 +: 8] = ip_csum[15:8];
        cur_data[11*8 +: 8] = ip_csum[7:0];
    end
end

// Ethernet header, byte 0 first on the wire (S1 bytes; untagged uses S0)
wire [15:0] eth_type = s1_v6_reg ? ETH_TYPE_IPV6 : ETH_TYPE_IPV4;
wire [15:0] vlan_tci = {cfg.vlan_pcp, 1'b0, cfg.vlan_vid};

logic [S1*8-1:0] hdr_untagged;
logic [S1*8-1:0] hdr_tagged;

always_comb begin
    hdr_untagged = '0;
    hdr_tagged = '0;
    for (int i = 0; i < 6; i++) begin
        hdr_untagged[i*8 +: 8]     = s1_dst_mac_reg[(5-i)*8 +: 8];
        hdr_untagged[(6+i)*8 +: 8] = cfg.local_mac[(5-i)*8 +: 8];
        hdr_tagged[i*8 +: 8]       = s1_dst_mac_reg[(5-i)*8 +: 8];
        hdr_tagged[(6+i)*8 +: 8]   = cfg.local_mac[(5-i)*8 +: 8];
    end
    hdr_untagged[12*8 +: 8] = eth_type[15:8];
    hdr_untagged[13*8 +: 8] = eth_type[7:0];

    hdr_tagged[12*8 +: 8] = ETH_TYPE_VLAN[15:8];
    hdr_tagged[13*8 +: 8] = ETH_TYPE_VLAN[7:0];
    hdr_tagged[14*8 +: 8] = vlan_tci[15:8];
    hdr_tagged[15*8 +: 8] = vlan_tci[7:0];
    hdr_tagged[16*8 +: 8] = eth_type[15:8];
    hdr_tagged[17*8 +: 8] = eth_type[7:0];
end

// ---------------------------------------------------------------------------
// Shift datapath (shift S0 or S1, fixed per packet)
// ---------------------------------------------------------------------------

logic              drop_reg = 1'b0;
logic              tag_reg = 1'b0;
logic [S1*8-1:0]   res_data_reg = '0;
logic [S1-1:0]     res_keep_reg = '0;
logic              flush_reg = 1'b0;

logic [DATA_W-1:0] out_data_reg = '0;
logic [B-1:0]      out_keep_reg = '0;
logic              out_last_reg = 1'b0;
logic              out_valid_reg = 1'b0;

logic stat_pkt_reg = 1'b0;
logic stat_miss_reg = 1'b0;

assign stat_pkt = stat_pkt_reg;
assign stat_neigh_miss = stat_miss_reg;

wire out_can_load = !out_valid_reg || m_axis.tready;

assign s2_ready = (out_can_load && !flush_reg) || drop_reg;

assign m_axis.tdata  = out_data_reg;
assign m_axis.tkeep  = out_keep_reg;
assign m_axis.tstrb  = out_keep_reg;
assign m_axis.tid    = '0;
assign m_axis.tdest  = '0;
assign m_axis.tuser  = '0;
assign m_axis.tlast  = out_last_reg;
assign m_axis.tvalid = out_valid_reg;

wire               tag_cur = s1_first_reg ? cfg.vlan_tx_en : tag_reg;

// low part of the output beat: residual of the previous beat, or the header
wire [DATA_W-1:0] low_data = !s1_first_reg ? DATA_W'(res_data_reg)
                           : (tag_cur ? DATA_W'(hdr_tagged) : DATA_W'(hdr_untagged[S0*8-1:0]));
wire [B-1:0]      low_keep = !s1_first_reg ? B'(res_keep_reg)
                           : (tag_cur ? B'({S1{1'b1}}) : B'({S0{1'b1}}));

wire [DATA_W-1:0] out_data_next = tag_cur ? (low_data | (cur_data << (S1*8))) : (low_data | (cur_data << (S0*8)));
wire [B-1:0]      out_keep_next = tag_cur ? (low_keep | (s1_keep_reg << S1)) : (low_keep | (s1_keep_reg << S0));

wire [S1*8-1:0]   res_data_next = tag_cur ? cur_data[(B-S1)*8 +: S1*8] : (S1*8)'(cur_data[(B-S0)*8 +: S0*8]);
wire [S1-1:0]     res_keep_next = tag_cur ? s1_keep_reg[B-S1 +: S1] : S1'(s1_keep_reg[B-S0 +: S0]);
wire              spill = tag_cur ? s1_keep_reg[B-S1] : s1_keep_reg[B-S0];

always_ff @(posedge clk) begin
    stat_pkt_reg <= 1'b0;
    stat_miss_reg <= 1'b0;

    if (m_axis.tready) begin
        out_valid_reg <= 1'b0;
    end

    if (drop_reg) begin
        // discard the rest of a packet with no neighbor entry
        if (s1_valid_reg && s1_last_reg) begin
            drop_reg <= 1'b0;
        end
    end else if (out_can_load) begin
        if (flush_reg) begin
            out_data_reg <= DATA_W'(res_data_reg);
            out_keep_reg <= B'(res_keep_reg);
            out_last_reg <= 1'b1;
            out_valid_reg <= 1'b1;
            flush_reg <= 1'b0;
        end else if (s1_valid_reg) begin
            if (s1_first_reg && !s1_hit_reg) begin
                stat_miss_reg <= 1'b1;
                if (!s1_last_reg) begin
                    drop_reg <= 1'b1;
                end
            end else begin
                if (s1_first_reg) begin
                    stat_pkt_reg <= 1'b1;
                    tag_reg <= cfg.vlan_tx_en;
                end

                out_data_reg <= out_data_next;
                out_keep_reg <= out_keep_next;
                out_valid_reg <= 1'b1;
                out_last_reg <= 1'b0;

                res_data_reg <= res_data_next;
                res_keep_reg <= res_keep_next;

                if (s1_last_reg) begin
                    if (spill) begin
                        flush_reg <= 1'b1;
                    end else begin
                        out_last_reg <= 1'b1;
                    end
                end
            end
        end
    end

    if (rst) begin
        drop_reg <= 1'b0;
        flush_reg <= 1'b0;
        out_valid_reg <= 1'b0;
        stat_pkt_reg <= 1'b0;
        stat_miss_reg <= 1'b0;
    end
end

endmodule

`resetall
