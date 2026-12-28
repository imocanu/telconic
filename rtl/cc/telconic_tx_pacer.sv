// SPDX-License-Identifier: CERN-OHL-S-2.0
/*
 * telconic: DCQCN reaction point, transmit pacer (clk)
 *
 * Sits on the RoCE engine's transmit stream (IP packets), behind a register
 * stage. For each packet the first beat is parsed: the BTH destination QP and
 * the IP destination are matched against the connection table to find the cc
 * index. If that index is rate limited (DCQCN active and rp_en), the packet
 * waits until the index's token bucket is positive, then its IP length (in
 * bits) is taken from the bucket. Buckets refill every microsecond by the
 * current DCQCN rate (Mbit/s = bits/us), capped at cfg.burst.
 *
 * Parsing takes three cycles per packet, and a little more for a rate limited
 * one. All buckets share one adder: a charge or the refill of one bucket takes
 * four cycles, so all of them are refilled well within a microsecond.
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

if (N_CC*5 + 10 > 250)
    $fatal(0, "Error: too many buckets to refill in a microsecond (instance %m)");

// ---------------------------------------------------------------------------
// Input register: keeps the ready of the network out of the engine's logic
// ---------------------------------------------------------------------------

telconic_axis_if #(.DATA_W(DATA_W), .KEEP_EN(1), .LAST_EN(1), .USER_EN(1), .USER_W(1)) in();

telconic_axis_register
in_reg_inst (
    .clk(clk),
    .rst(rst),
    .s_axis(s_axis),
    .m_axis(in)
);

// ---------------------------------------------------------------------------
// Parse first beat
// ---------------------------------------------------------------------------

wire [7:0] b0 = byte_at(in.tdata, 0);
wire       v6 = b0[7:4] == 4'd6;

logic [7:0]   opcode;
logic [23:0]  dqpn;
logic [127:0] dst_ip;
logic [15:0]  ip_len;

always_comb begin
    dst_ip = '0;
    if (v6) begin
        opcode = byte_at(in.tdata, 48);
        dqpn = {byte_at(in.tdata, 53), byte_at(in.tdata, 54), byte_at(in.tdata, 55)};
        for (int i = 0; i < 16; i++) dst_ip[(15-i)*8 +: 8] = byte_at(in.tdata, 24+i);
        ip_len = {byte_at(in.tdata, 4), byte_at(in.tdata, 5)} + 16'(IPV6_HDR_BYTES);
    end else begin
        opcode = byte_at(in.tdata, 28);
        dqpn = {byte_at(in.tdata, 33), byte_at(in.tdata, 34), byte_at(in.tdata, 35)};
        for (int i = 0; i < 4; i++) dst_ip[(3-i)*8 +: 8] = byte_at(in.tdata, 16+i);
        ip_len = {byte_at(in.tdata, 2), byte_at(in.tdata, 3)};
    end
end

// ---------------------------------------------------------------------------
// Gate
// ---------------------------------------------------------------------------

typedef enum logic [1:0] {
    ST_IDLE,    // match the first beat
    ST_INDEX,
    ST_CHECK,   // wait for tokens
    ST_PASS
} state_t;

state_t state_reg = ST_IDLE;

logic [N_CC-1:0] match_reg = '0;
logic            ack_reg = 1'b0;
logic            pace_reg = 1'b0;
logic [CC_W-1:0] idx_reg = '0;
logic [15:0]     len_reg = '0;
logic            track_reg = 1'b0;
logic            first_reg = 1'b0;
logic            tok_known_reg = 1'b0;
logic            tok_pos_reg = 1'b0;

logic [CC_W-1:0] match_idx;

always_comb begin
    match_idx = '0;
    for (int n = N_CC-1; n >= 0; n--) begin
        if (match_reg[n]) match_idx = CC_W'(n);
    end
end

wire may_go = !pace_reg || (tok_known_reg && tok_pos_reg);
wire forwarding = state_reg == ST_PASS;

assign m_axis.tdata  = in.tdata;
assign m_axis.tkeep  = in.tkeep;
assign m_axis.tstrb  = in.tkeep;
assign m_axis.tid    = '0;
assign m_axis.tdest  = '0;
assign m_axis.tuser  = in.tuser;
assign m_axis.tlast  = in.tlast;
assign m_axis.tvalid = in.tvalid && forwarding;
assign in.tready = forwarding && m_axis.tready;

wire xfer = in.tvalid && in.tready;

logic sent_valid_reg = 1'b0;
logic stall_reg = 1'b0;

assign sent_valid = sent_valid_reg;
assign sent_idx = idx_reg;
assign sent_len = len_reg;
assign stat_stall = stall_reg;

// ---------------------------------------------------------------------------
// Token buckets (bits, signed)
// ---------------------------------------------------------------------------

(* ram_style = "distributed" *)
logic signed [33:0] tokens_mem[N_CC];

initial begin
    for (int n = 0; n < N_CC; n++) tokens_mem[n] = '0;
end

// packet that is still to be taken from its bucket
logic               charge_reg = 1'b0;
logic [CC_W-1:0]    charge_idx_reg = '0;
logic [15:0]        charge_len_reg = '0;

logic               walk_reg = 1'b0;
logic [CC_W-1:0]    walk_idx_reg = '0;

// one operation at a time: read, add, compare, write
logic [3:0]         op_step_reg = '0;
logic               op_charge_reg = 1'b0;
logic [CC_W-1:0]    op_idx_reg = '0;
logic signed [33:0] op_tok_reg = '0;
logic signed [33:0] op_add_reg = '0;
logic signed [33:0] op_sum_reg = '0;
logic               op_full_reg = 1'b0;

always_ff @(posedge clk) begin
    sent_valid_reg <= 1'b0;
    stall_reg <= state_reg == ST_CHECK && !may_go;

    for (int n = 0; n < N_CC; n++) begin
        match_reg[n] <= qp_tbl[n].valid && qp_tbl[n].v6 == v6 && qp_tbl[n].remote_qpn == dqpn && qp_tbl[n].remote_ip == dst_ip;
    end
    ack_reg <= opcode == 8'h11;

    // the bucket is only looked at when the last packet was taken from it
    tok_known_reg <= state_reg == ST_CHECK && !charge_reg;
    tok_pos_reg <= tokens_mem[idx_reg] > 0;

    case (state_reg)
        ST_IDLE: begin
            if (in.tvalid) begin
                state_reg <= ST_INDEX;
            end
        end
        ST_INDEX: begin
            idx_reg <= match_idx;
            len_reg <= ip_len;
            track_reg <= |match_reg && !ack_reg;
            pace_reg <= cfg.rp_en && |match_reg && active[match_idx] && !ack_reg;
            state_reg <= ST_CHECK;
        end
        ST_CHECK: begin
            first_reg <= 1'b1;
            if (may_go) begin
                state_reg <= ST_PASS;
            end
        end
        default: begin
            if (xfer) begin
                first_reg <= 1'b0;
                sent_valid_reg <= first_reg && track_reg;
                if (in.tlast) begin
                    state_reg <= ST_IDLE;
                end
            end
        end
    endcase

    // take the packet length on send, refill every microsecond
    op_step_reg <= op_step_reg << 1;

    if (op_step_reg == 0) begin
        if (charge_reg) begin
            op_step_reg <= 4'b0001;
            op_charge_reg <= 1'b1;
            op_idx_reg <= charge_idx_reg;
        end else if (walk_reg) begin
            op_step_reg <= 4'b0001;
            op_charge_reg <= 1'b0;
            op_idx_reg <= walk_idx_reg;
            walk_idx_reg <= walk_idx_reg + 1;
            walk_reg <= walk_idx_reg != '1;
        end
    end
    if (op_step_reg[0]) begin
        op_tok_reg <= tokens_mem[op_idx_reg];
        op_add_reg <= op_charge_reg ? -$signed({15'd0, charge_len_reg, 3'd0}) : $signed({14'd0, rate[op_idx_reg]});
    end
    if (op_step_reg[1]) begin
        op_sum_reg <= op_tok_reg + op_add_reg;
    end
    if (op_step_reg[2]) begin
        op_full_reg <= op_sum_reg > $signed({2'b00, cfg.burst}) || !active[op_idx_reg];
    end
    if (op_step_reg[3]) begin
        tokens_mem[op_idx_reg] <= op_full_reg ? $signed({2'b00, cfg.burst}) : op_sum_reg;
        if (op_charge_reg) begin
            charge_reg <= 1'b0;
        end
    end

    if (state_reg == ST_PASS && xfer && first_reg && pace_reg) begin
        charge_reg <= 1'b1;
        charge_idx_reg <= idx_reg;
        charge_len_reg <= len_reg;
    end
    if (tick_us) begin
        walk_reg <= 1'b1;
        walk_idx_reg <= '0;
    end

    if (rst) begin
        state_reg <= ST_IDLE;
        sent_valid_reg <= 1'b0;
        stall_reg <= 1'b0;
        charge_reg <= 1'b0;
        walk_reg <= 1'b0;
        op_step_reg <= '0;
    end
end

endmodule

`resetall
