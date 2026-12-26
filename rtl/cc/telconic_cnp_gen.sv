// SPDX-License-Identifier: CERN-OHL-S-2.0
/*
 * telconic: DCQCN notification point, CNP generator (clk)
 *
 * For each CE event (a CE-marked packet arrived on our QP), send a RoCEv2 CNP
 * to the sender, at most one per QP every cfg_interval_us microseconds.
 *
 * CNP packet (IP, no Ethernet header; telconic_eth_insert adds it):
 *   IPv4 (60 B): IPv4 | UDP (dst 4791, len 40, csum 0) | BTH | 16 B reserved | ICRC
 *   IPv6 (80 B): IPv6 | UDP | BTH | 16 B reserved | ICRC
 *   BTH: opcode 0x81, P_Key 0xFFFF, destination QP = the sender's QP, PSN 0
 *   DSCP = cfg_dscp, ECN = 0. Output tuser = 1 so the QoS rewrite skips it.
 *   IPv4 checksum is left 0 here and filled in by telconic_eth_insert.
 *
 * ICRC (IBA annex A17, same procedure as Linux rxe_icrc.c): CRC-32 (reflected,
 * polynomial 0xEDB88320) seeded with 0xFFFFFFFF over 8 bytes of 0xFF (masked
 * LRH) and then the IP packet with the variant fields set to all ones
 * (IPv4: TOS, TTL, header checksum; IPv6: traffic class, flow label,
 * hop limit; UDP checksum; BTH resv8a). The ICRC is the inverted CRC, sent
 * least significant byte first. One byte is processed per clock cycle.
 */

`resetall
`timescale 1ns / 1ps
`default_nettype none

module telconic_cnp_gen #(
    parameter int CC_W = 4
)
(
    input  wire logic              clk,
    input  wire logic              rst,

    // CE event: cc index, sender QP, sender address
    input  wire logic              s_ev_valid,
    input  wire logic [CC_W-1:0]   s_ev_idx,
    input  wire logic [23:0]       s_ev_dst_qpn,
    input  wire logic [127:0]      s_ev_dst_ip,
    input  wire logic              s_ev_v6,

    telconic_axis_if.src               m_axis,

    input  wire logic              enable,
    input  wire logic [31:0]       local_ip,
    input  wire logic [127:0]      local_ip6,
    input  wire logic [5:0]        cfg_dscp,
    input  wire logic [15:0]       cfg_interval_us,
    input  wire logic [15:0]       now_us,

    output wire logic              stat_cnp_sent,
    output wire logic              stat_cnp_suppressed
);

import telconic_pkg::*;

localparam int DATA_W = m_axis.DATA_W;
localparam int B = m_axis.KEEP_W;
localparam int N_CC = 2**CC_W;
localparam int MAX_LEN = 80;
localparam int MAX_BEATS = (MAX_LEN + B - 1) / B;

function automatic logic [31:0] crc32_byte(input logic [31:0] c, input logic [7:0] d);
    logic [31:0] r;
    r = c ^ {24'd0, d};
    for (int k = 0; k < 8; k++) begin
        r = r[0] ? (r >> 1) ^ 32'hEDB88320 : (r >> 1);
    end
    return r;
endfunction

// ---------------------------------------------------------------------------
// Event FIFO
// ---------------------------------------------------------------------------

localparam int EV_W = CC_W + 24 + 128 + 1;

wire            ev_fifo_s_ready;
wire [EV_W-1:0] ev_fifo_m_data;
wire            ev_fifo_m_valid;
logic           ev_fifo_m_ready;

telconic_sync_fifo #(
    .WIDTH(EV_W),
    .DEPTH(8)
)
ev_fifo_inst (
    .clk(clk),
    .rst(rst),
    .s_data({s_ev_v6, s_ev_dst_ip, s_ev_dst_qpn, s_ev_idx}),
    .s_valid(s_ev_valid && enable),
    .s_ready(ev_fifo_s_ready),
    .m_data(ev_fifo_m_data),
    .m_valid(ev_fifo_m_valid),
    .m_ready(ev_fifo_m_ready),
    .count()
);

// event being handled, taken from the FIFO in ST_IDLE
logic [EV_W-1:0] ev_reg = '0;

wire [CC_W-1:0] ev_idx = ev_reg[0 +: CC_W];
wire [23:0]     ev_qpn = ev_reg[CC_W +: 24];
wire [127:0]    ev_ip  = ev_reg[CC_W+24 +: 128];
wire            ev_v6  = ev_reg[EV_W-1];

// ---------------------------------------------------------------------------
// Rate limit per QP
// ---------------------------------------------------------------------------

logic [15:0] last_us_reg[N_CC];
logic        sent_once_reg[N_CC];

// looked up while the event leaves the FIFO, used one cycle later
wire [CC_W-1:0] next_idx = ev_fifo_m_data[0 +: CC_W];
wire [15:0] since = now_us - last_us_reg[next_idx];
logic allowed_reg = 1'b0;

// ---------------------------------------------------------------------------
// Packet build, ICRC, send
// ---------------------------------------------------------------------------

typedef enum logic [1:0] {
    ST_IDLE,
    ST_CHECK,
    ST_CRC,
    ST_SEND
} state_t;

state_t state_reg = ST_IDLE;

logic [7:0]  pkt_reg[MAX_LEN];
logic [6:0]  len_reg = '0;          // packet length including ICRC
logic        v6_reg = 1'b0;
logic [6:0]  crc_idx_reg = '0;      // 0..7 = masked LRH, then packet bytes
logic [31:0] crc_reg = '0;
logic [1:0]  beat_reg = '0;

logic stat_sent_reg = 1'b0;
logic stat_supp_reg = 1'b0;

assign stat_cnp_sent = stat_sent_reg;
assign stat_cnp_suppressed = stat_supp_reg || (s_ev_valid && enable && !ev_fifo_s_ready);

// byte fed to the CRC
logic [7:0] crc_in;

always_comb begin
    int p;
    p = int'(crc_idx_reg) - 8;
    if (crc_idx_reg < 7'd8) begin
        crc_in = 8'hFF;
    end else begin
        crc_in = pkt_reg[p];
        if (v6_reg) begin
            if (p == 0) crc_in = pkt_reg[0] | 8'h0F;
            if (p == 1 || p == 2 || p == 3 || p == 7 || p == 46 || p == 47 || p == 52) crc_in = 8'hFF;
        end else begin
            if (p == 1 || p == 8 || p == 10 || p == 11 || p == 26 || p == 27 || p == 32) crc_in = 8'hFF;
        end
    end
end

// output beat
logic [DATA_W-1:0] out_data;
logic [B-1:0]      out_keep;
wire               out_last = (int'(beat_reg) + 1) * B >= int'(len_reg);

always_comb begin
    out_data = '0;
    out_keep = '0;
    for (int i = 0; i < B; i++) begin
        if (int'(beat_reg)*B + i < int'(len_reg)) begin
            out_data[i*8 +: 8] = pkt_reg[int'(beat_reg)*B + i];
            out_keep[i] = 1'b1;
        end
    end
end

assign m_axis.tdata  = out_data;
assign m_axis.tkeep  = out_keep;
assign m_axis.tstrb  = out_keep;
assign m_axis.tid    = '0;
assign m_axis.tdest  = '0;
assign m_axis.tuser  = 1'b1;
assign m_axis.tlast  = out_last;
assign m_axis.tvalid = state_reg == ST_SEND;

assign ev_fifo_m_ready = state_reg == ST_IDLE;

always_ff @(posedge clk) begin
    stat_sent_reg <= 1'b0;
    stat_supp_reg <= 1'b0;

    case (state_reg)
        ST_IDLE: begin
            ev_reg <= ev_fifo_m_data;
            allowed_reg <= !sent_once_reg[next_idx] || since >= cfg_interval_us;

            if (ev_fifo_m_valid) begin
                state_reg <= ST_CHECK;
            end
        end
        ST_CHECK: begin
            if (!allowed_reg) begin
                stat_supp_reg <= 1'b1;
                state_reg <= ST_IDLE;
            end else begin
                last_us_reg[ev_idx] <= now_us;
                sent_once_reg[ev_idx] <= 1'b1;

                for (int i = 0; i < MAX_LEN; i++) pkt_reg[i] <= 8'h00;

                v6_reg <= ev_v6;

                if (ev_v6) begin
                    len_reg <= 7'd80;
                    // IPv6
                    pkt_reg[0] <= {4'h6, cfg_dscp[5:2]};
                    pkt_reg[1] <= {cfg_dscp[1:0], 2'b00, 4'h0};
                    pkt_reg[4] <= 8'h00;
                    pkt_reg[5] <= 8'd40;           // payload length
                    pkt_reg[6] <= 8'd17;           // UDP
                    pkt_reg[7] <= 8'd64;           // hop limit
                    for (int i = 0; i < 16; i++) begin
                        pkt_reg[8+i]  <= local_ip6[(15-i)*8 +: 8];
                        pkt_reg[24+i] <= ev_ip[(15-i)*8 +: 8];
                    end
                    // UDP at 40
                    pkt_reg[40] <= {2'b11, ev_qpn[13:8]};
                    pkt_reg[41] <= ev_qpn[7:0];
                    pkt_reg[42] <= ROCE_UDP_PORT[15:8];
                    pkt_reg[43] <= ROCE_UDP_PORT[7:0];
                    pkt_reg[45] <= 8'd40;
                    // BTH at 48
                    pkt_reg[48] <= BTH_OP_CNP;
                    pkt_reg[50] <= 8'hFF;
                    pkt_reg[51] <= 8'hFF;
                    pkt_reg[53] <= ev_qpn[23:16];
                    pkt_reg[54] <= ev_qpn[15:8];
                    pkt_reg[55] <= ev_qpn[7:0];
                end else begin
                    len_reg <= 7'd60;
                    // IPv4
                    pkt_reg[0] <= 8'h45;
                    pkt_reg[1] <= {cfg_dscp, 2'b00};
                    pkt_reg[3] <= 8'd60;           // total length
                    pkt_reg[6] <= 8'h40;           // DF
                    pkt_reg[8] <= 8'd64;           // TTL
                    pkt_reg[9] <= 8'd17;           // UDP
                    for (int i = 0; i < 4; i++) begin
                        pkt_reg[12+i] <= local_ip[(3-i)*8 +: 8];
                        pkt_reg[16+i] <= ev_ip[(3-i)*8 +: 8];
                    end
                    // UDP at 20
                    pkt_reg[20] <= {2'b11, ev_qpn[13:8]};
                    pkt_reg[21] <= ev_qpn[7:0];
                    pkt_reg[22] <= ROCE_UDP_PORT[15:8];
                    pkt_reg[23] <= ROCE_UDP_PORT[7:0];
                    pkt_reg[25] <= 8'd40;
                    // BTH at 28
                    pkt_reg[28] <= BTH_OP_CNP;
                    pkt_reg[30] <= 8'hFF;
                    pkt_reg[31] <= 8'hFF;
                    pkt_reg[33] <= ev_qpn[23:16];
                    pkt_reg[34] <= ev_qpn[15:8];
                    pkt_reg[35] <= ev_qpn[7:0];
                end

                crc_idx_reg <= '0;
                crc_reg <= 32'hFFFFFFFF;
                state_reg <= ST_CRC;
            end
        end
        ST_CRC: begin
            crc_reg <= crc32_byte(crc_reg, crc_in);
            crc_idx_reg <= crc_idx_reg + 1;

            if (int'(crc_idx_reg) == 8 + int'(len_reg) - 4 - 1) begin
                // last byte before the ICRC field
                logic [31:0] icrc;
                icrc = ~crc32_byte(crc_reg, crc_in);
                for (int i = 0; i < 4; i++) begin
                    pkt_reg[int'(len_reg) - 4 + i] <= icrc[i*8 +: 8];
                end
                beat_reg <= '0;
                state_reg <= ST_SEND;
            end
        end
        ST_SEND: begin
            if (m_axis.tready) begin
                beat_reg <= beat_reg + 1;
                if (out_last) begin
                    stat_sent_reg <= 1'b1;
                    state_reg <= ST_IDLE;
                end
            end
        end
        default: begin
            state_reg <= ST_IDLE;
        end
    endcase

    if (rst) begin
        state_reg <= ST_IDLE;
        stat_sent_reg <= 1'b0;
        stat_supp_reg <= 1'b0;
        for (int n = 0; n < N_CC; n++) begin
            sent_once_reg[n] <= 1'b0;
        end
    end
end

endmodule

`resetall
