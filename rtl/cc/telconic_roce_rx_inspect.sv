// SPDX-License-Identifier: CERN-OHL-S-2.0
/*
 * telconic: inspect received RoCEv2 packets for congestion control (clk)
 *
 * Input: IP packets (IPv4 IHL 5 or IPv6 without extension headers, as
 * accepted by telconic_rx_classify). For every packet the first beat is
 * parsed (one extra cycle per packet):
 *   - CNP (BTH opcode 0x81): reported on cnp_* (reaction point) and dropped,
 *     the RoCE engine never sees it
 *   - ECN = CE (2'b11) on any other packet: reported on ce_* (notification
 *     point) with the BTH destination QP (our QP) and the source address
 * All other packets pass through unchanged.
 */

`resetall
`timescale 1ns / 1ps
`default_nettype none

module telconic_roce_rx_inspect
(
    input  wire logic          clk,
    input  wire logic          rst,

    telconic_axis_if.snk           s_axis,
    telconic_axis_if.src           m_axis,

    // CE-marked packet received
    output wire logic          ce_valid,
    output wire logic [23:0]   ce_qpn,       // BTH destination QP = local QP
    output wire logic [127:0]  ce_src_ip,
    output wire logic          ce_v6,

    // CNP received
    output wire logic          cnp_valid,
    output wire logic [23:0]   cnp_qpn       // BTH destination QP = local QP
);

import telconic_pkg::*;

localparam int DATA_W = s_axis.DATA_W;
localparam int B = s_axis.KEEP_W;

if (B < IPV6_HDR_BYTES + UDP_HDR_BYTES + 12)
    $fatal(0, "Error: the first beat must hold IPv6 + UDP + BTH (instance %m)");

function automatic logic [7:0] byte_at(input logic [DATA_W-1:0] d, input int idx);
    return d[idx*8 +: 8];
endfunction

// ---------------------------------------------------------------------------
// Parse the first beat (registered)
// ---------------------------------------------------------------------------

wire [7:0] b0 = byte_at(s_axis.tdata, 0);
wire [7:0] b1 = byte_at(s_axis.tdata, 1);
wire       v6 = b0[7:4] == 4'd6;
wire [1:0] ecn = v6 ? b1[5:4] : b1[1:0];

// BTH starts at byte 28 (IPv4) or 48 (IPv6): opcode at +0, destination QP at +5..+7

logic [7:0]   opcode;
logic [23:0]  dqpn;
logic [127:0] src_ip;

always_comb begin
    if (v6) begin
        opcode = byte_at(s_axis.tdata, 48);
        dqpn = {byte_at(s_axis.tdata, 53), byte_at(s_axis.tdata, 54), byte_at(s_axis.tdata, 55)};
        for (int i = 0; i < 16; i++) src_ip[(15-i)*8 +: 8] = byte_at(s_axis.tdata, 8+i);
    end else begin
        opcode = byte_at(s_axis.tdata, 28);
        dqpn = {byte_at(s_axis.tdata, 33), byte_at(s_axis.tdata, 34), byte_at(s_axis.tdata, 35)};
        src_ip = '0;
        for (int i = 0; i < 4; i++) src_ip[(3-i)*8 +: 8] = byte_at(s_axis.tdata, 12+i);
    end
end

typedef enum logic [1:0] {
    ST_IDLE,     // waiting for the first beat
    ST_DECIDED,  // first beat parsed, forward or drop it
    ST_PASS,     // forwarding the rest of the packet
    ST_DROP      // dropping the rest of a CNP
} state_t;

state_t state_reg = ST_IDLE;

logic         ce_valid_reg = 1'b0;
logic         cnp_valid_reg = 1'b0;
logic [23:0]  qpn_reg = '0;
logic [127:0] src_ip_reg = '0;
logic         v6_reg = 1'b0;
logic         is_cnp_reg = 1'b0;
logic         is_ce_reg = 1'b0;

assign ce_valid = ce_valid_reg;
assign ce_qpn = qpn_reg;
assign ce_src_ip = src_ip_reg;
assign ce_v6 = v6_reg;
assign cnp_valid = cnp_valid_reg;
assign cnp_qpn = qpn_reg;

wire forwarding = state_reg == ST_PASS || (state_reg == ST_DECIDED && !is_cnp_reg);
wire dropping   = state_reg == ST_DROP || (state_reg == ST_DECIDED && is_cnp_reg);

assign m_axis.tdata  = s_axis.tdata;
assign m_axis.tkeep  = s_axis.tkeep;
assign m_axis.tstrb  = s_axis.tkeep;
assign m_axis.tid    = '0;
assign m_axis.tdest  = '0;
assign m_axis.tuser  = s_axis.tuser;
assign m_axis.tlast  = s_axis.tlast;
assign m_axis.tvalid = s_axis.tvalid && forwarding;

assign s_axis.tready = (forwarding && m_axis.tready) || dropping;

wire xfer = s_axis.tvalid && s_axis.tready;

always_ff @(posedge clk) begin
    ce_valid_reg <= 1'b0;
    cnp_valid_reg <= 1'b0;

    case (state_reg)
        ST_IDLE: begin
            if (s_axis.tvalid) begin
                qpn_reg <= dqpn;
                src_ip_reg <= src_ip;
                v6_reg <= v6;
                is_cnp_reg <= opcode == BTH_OP_CNP;
                is_ce_reg <= opcode != BTH_OP_CNP && ecn == 2'b11;
                state_reg <= ST_DECIDED;
            end
        end
        ST_DECIDED: begin
            if (xfer) begin
                ce_valid_reg <= is_ce_reg;
                cnp_valid_reg <= is_cnp_reg;
                if (s_axis.tlast) begin
                    state_reg <= ST_IDLE;
                end else begin
                    state_reg <= is_cnp_reg ? ST_DROP : ST_PASS;
                end
            end
        end
        ST_PASS, ST_DROP: begin
            if (xfer && s_axis.tlast) begin
                state_reg <= ST_IDLE;
            end
        end
        default: begin
            state_reg <= ST_IDLE;
        end
    endcase

    if (rst) begin
        state_reg <= ST_IDLE;
        ce_valid_reg <= 1'b0;
        cnp_valid_reg <= 1'b0;
    end
end

endmodule

`resetall
