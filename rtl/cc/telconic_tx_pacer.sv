// SPDX-License-Identifier: CERN-OHL-S-2.0
/*
 * telconic: DCQCN reaction point, transmit pacer (clk)
 *
 * Sits on the RoCE engine's transmit stream (IP packets). For each packet the
 * first beat is parsed (one extra cycle per packet): the BTH destination QP
 * and the IP destination are matched against the connection table to find
 * the cc index. If that index is rate limited (DCQCN active and rp_en), the
 * packet waits until the index's token bucket is positive, then its IP length
 * (in bits) is taken from the bucket. Buckets refill every microsecond by the
 * current DCQCN rate (Mbit/s = bits/us), capped at cfg.burst.
 *
 * ACKs (BTH opcode 0x11) are never delayed.
 *
 * The engine has a single transmit stream, so a paced packet also delays the
 * packets behind it (head-of-line blocking across QPs).
 */

`resetall
`timescale 1ns / 1ps
`default_nettype none

module telconic_tx_pacer #(
    parameter int CC_W = 4
)
(
    input  wire logic                               clk,
    input  wire logic                               rst,

    telconic_axis_if.snk                                s_axis,
    telconic_axis_if.src                                m_axis,

    input  wire logic                               tick_us,
    input  telconic_pkg::cc_cfg_t                   cfg,
    input  telconic_pkg::cc_qp_t                    qp_tbl[2**CC_W],
    input  wire logic [telconic_pkg::RATE_W-1:0]    rate[2**CC_W],
    input  wire logic                               active[2**CC_W],

    // bytes sent per index (to DCQCN byte counter)
    output wire logic                               sent_valid,
    output wire logic [CC_W-1:0]                    sent_idx,
    output wire logic [15:0]                        sent_len,

    output wire logic                               stat_stall
);

import telconic_pkg::*;

localparam int DATA_W = s_axis.DATA_W;
localparam int N_CC = 2**CC_W;

function automatic logic [7:0] byte_at(input logic [DATA_W-1:0] d, input int idx);
    return d[idx*8 +: 8];
endfunction

// ---------------------------------------------------------------------------
// Parse first beat
// ---------------------------------------------------------------------------

wire [7:0] b0 = byte_at(s_axis.tdata, 0);
wire       v6 = b0[7:4] == 4'd6;

logic [7:0]   opcode;
logic [23:0]  dqpn;
logic [127:0] dst_ip;
logic [15:0]  ip_len;

always_comb begin
    dst_ip = '0;
    if (v6) begin
        opcode = byte_at(s_axis.tdata, 48);
        dqpn = {byte_at(s_axis.tdata, 53), byte_at(s_axis.tdata, 54), byte_at(s_axis.tdata, 55)};
        for (int i = 0; i < 16; i++) dst_ip[(15-i)*8 +: 8] = byte_at(s_axis.tdata, 24+i);
        ip_len = {byte_at(s_axis.tdata, 4), byte_at(s_axis.tdata, 5)} + 16'(IPV6_HDR_BYTES);
    end else begin
        opcode = byte_at(s_axis.tdata, 28);
        dqpn = {byte_at(s_axis.tdata, 33), byte_at(s_axis.tdata, 34), byte_at(s_axis.tdata, 35)};
        for (int i = 0; i < 4; i++) dst_ip[(3-i)*8 +: 8] = byte_at(s_axis.tdata, 16+i);
        ip_len = {byte_at(s_axis.tdata, 2), byte_at(s_axis.tdata, 3)};
    end
end

logic            hit;
logic [CC_W-1:0] hit_idx;

always_comb begin
    hit = 1'b0;
    hit_idx = '0;
    for (int n = N_CC-1; n >= 0; n--) begin
        if (qp_tbl[n].valid && qp_tbl[n].v6 == v6 && qp_tbl[n].remote_qpn == dqpn && qp_tbl[n].remote_ip == dst_ip) begin
            hit = 1'b1;
            hit_idx = CC_W'(n);
        end
    end
end

// ---------------------------------------------------------------------------
// Token buckets (bits, signed)
// ---------------------------------------------------------------------------

logic signed [33:0] tokens_reg[N_CC];

// ---------------------------------------------------------------------------
// Gate
// ---------------------------------------------------------------------------

typedef enum logic [1:0] {
    ST_IDLE,
    ST_DECIDED,
    ST_PASS
} state_t;

state_t state_reg = ST_IDLE;

logic            pace_reg = 1'b0;
logic [CC_W-1:0] idx_reg = '0;
logic [15:0]     len_reg = '0;
logic            track_reg = 1'b0;

wire may_go = !pace_reg || tokens_reg[idx_reg] > 0;
wire forwarding = state_reg == ST_PASS || (state_reg == ST_DECIDED && may_go);

assign m_axis.tdata  = s_axis.tdata;
assign m_axis.tkeep  = s_axis.tkeep;
assign m_axis.tstrb  = s_axis.tkeep;
assign m_axis.tid    = s_axis.tid;
assign m_axis.tdest  = s_axis.tdest;
assign m_axis.tuser  = s_axis.tuser;
assign m_axis.tlast  = s_axis.tlast;
assign m_axis.tvalid = s_axis.tvalid && forwarding;
assign s_axis.tready = forwarding && m_axis.tready;

wire xfer = s_axis.tvalid && s_axis.tready;
wire first_xfer = state_reg == ST_DECIDED && xfer;

logic sent_valid_reg = 1'b0;
logic stall_reg = 1'b0;

assign sent_valid = sent_valid_reg;
assign sent_idx = idx_reg;
assign sent_len = len_reg;
assign stat_stall = stall_reg;

always_ff @(posedge clk) begin
    sent_valid_reg <= 1'b0;
    stall_reg <= state_reg == ST_DECIDED && s_axis.tvalid && !may_go;

    case (state_reg)
        ST_IDLE: begin
            if (s_axis.tvalid) begin
                idx_reg <= hit_idx;
                len_reg <= ip_len;
                track_reg <= hit && opcode != 8'h11;
                pace_reg <= cfg.rp_en && hit && active[hit_idx] && opcode != 8'h11;
                state_reg <= ST_DECIDED;
            end
        end
        ST_DECIDED: begin
            if (xfer) begin
                sent_valid_reg <= track_reg;
                state_reg <= s_axis.tlast ? ST_IDLE : ST_PASS;
            end
        end
        ST_PASS: begin
            if (xfer && s_axis.tlast) begin
                state_reg <= ST_IDLE;
            end
        end
        default: begin
            state_reg <= ST_IDLE;
        end
    endcase

    // refill every microsecond, take the packet length on send
    for (int n = 0; n < N_CC; n++) begin
        logic signed [33:0] t;
        t = tokens_reg[n];
        if (tick_us) begin
            t = t + $signed({14'd0, rate[n]});
            if (t > $signed({2'b00, cfg.burst})) begin
                t = $signed({2'b00, cfg.burst});
            end
        end
        if (first_xfer && pace_reg && idx_reg == CC_W'(n)) begin
            t = t - $signed({15'd0, len_reg, 3'd0});
        end
        if (!active[n]) begin
            t = $signed({2'b00, cfg.burst});
        end
        tokens_reg[n] <= t;
    end

    if (rst) begin
        state_reg <= ST_IDLE;
        sent_valid_reg <= 1'b0;
        stall_reg <= 1'b0;
        for (int n = 0; n < N_CC; n++) begin
            tokens_reg[n] <= '0;
        end
    end
end

endmodule

`resetall
