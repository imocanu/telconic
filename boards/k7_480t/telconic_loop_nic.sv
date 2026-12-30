// SPDX-License-Identifier: CERN-OHL-S-2.0
/*
 * telconic: in place of the NIC core: sends frames that are not RoCE, and checks those that
 * come from the other side
 *
 * Frame number k has a length of 60 to 1514 bytes and a content that both sides know. Four
 * kinds, all close to RoCE, so that the classifier has to look at every field:
 *   0 ARP, 1 UDP port 4791 to another address, 2 UDP port 4790, 3 TCP port 4791
 */

`resetall
`timescale 1ns / 1ps
`default_nettype none

module telconic_loop_nic
(
    input  wire logic         clk,
    input  wire logic         rst,

    input  wire logic         enable,
    input  wire logic [7:0]   gap,              // between frames, units of 16 cycles
    input  wire logic [31:0]  local_ip,
    input  wire logic [31:0]  remote_ip,

    telconic_axis_if.src      m_axis,
    telconic_axis_if.snk      s_axis,
    telconic_axis_if.snk      s_axis_cpl,

    output wire logic [31:0]  stat_sent,
    output wire logic [31:0]  stat_received,
    output wire logic [31:0]  stat_wrong,       // received, not the expected frame
    output wire logic [31:0]  stat_cpl
);

function automatic logic [31:0] mix(input logic [31:0] seq);
    logic [31:0] x;
    x = seq ^ 32'h5A17_C0DE;
    x = x ^ (x << 13);
    x = x ^ (x >> 17);
    x = x ^ (x << 5);
    return x;
endfunction

function automatic logic [10:0] frame_len(input logic [31:0] h);
    case (h[31:29])
        3'd0: return 11'd60;
        3'd1: return 11'd1514;
        default: return 11'd60 + 11'(h[9:0]) + 11'(h[17:10]);
    endcase
endfunction

// eight bytes of a frame, the first one in the lowest bits
function automatic logic [63:0] frame_word(input logic [31:0] seq, input logic [31:0] h,
        input logic [10:0] len, input logic [7:0] i, input logic [31:0] to);
    logic [1:0]  kind;
    logic [31:0] dst;
    logic [15:0] port;
    logic [15:0] ip_len;
    kind = h[19:18];
    dst = kind == 1 ? to ^ 32'h80 : to;
    port = kind == 2 ? 16'd4790 : 16'd4791;
    ip_len = 16'(len) - 16'd14;
    case (i)
        8'd0: return 64'h5A02_0000_0000_0002;
        8'd1: return {8'h00, 8'h45, kind == 0 ? 8'h06 : 8'h00, 8'h08, 32'h04030201};
        8'd2: return {kind == 3 ? 8'd6 : 8'd17, 8'h40, 16'h0000, seq[15:0], ip_len[7:0], ip_len[15:8]};
        8'd3: return {dst[23:16], dst[31:24], 32'h0200000A, 16'h0000};
        8'd4: return {16'h0000, port[7:0], port[15:8], 16'h3412, dst[7:0], dst[15:8]};
        default: return {h ^ {24'd0, i}, seq ^ {i, 24'd0}};
    endcase
endfunction

function automatic logic [7:0] last_keep(input logic [10:0] len);
    return len[2:0] == 0 ? 8'hFF : 8'((9'd1 << len[2:0]) - 9'd1);
endfunction

// ---------------------------------------------------------------------------
// Send
// ---------------------------------------------------------------------------

typedef enum logic [1:0] {TX_GAP, TX_MIX, TX_LEN, TX_RUN} tx_state_t;
tx_state_t   tx_state_reg = TX_GAP;
logic [31:0] tx_seq_reg = '0, tx_h_reg = '0;
logic [10:0] tx_len_reg = '0;
logic [7:0]  tx_i_reg = '0;
logic [11:0] tx_gap_reg = '0;
logic [63:0] tx_data_reg = '0;
logic [7:0]  tx_keep_reg = '0;
logic        tx_last_reg = 1'b0, tx_valid_reg = 1'b0;

wire tx_end = tx_i_reg == 8'((tx_len_reg - 11'd1) >> 3);

always_ff @(posedge clk) begin
    if (m_axis.tready) tx_valid_reg <= 1'b0;
    if (tx_gap_reg != 0) tx_gap_reg <= tx_gap_reg - 1;

    case (tx_state_reg)
        TX_GAP: if (enable && tx_gap_reg == 0) tx_state_reg <= TX_MIX;
        TX_MIX: begin
            tx_h_reg <= mix(tx_seq_reg);
            tx_state_reg <= TX_LEN;
        end
        TX_LEN: begin
            tx_len_reg <= frame_len(tx_h_reg);
            tx_i_reg <= '0;
            tx_state_reg <= TX_RUN;
        end
        default: if (!tx_valid_reg || m_axis.tready) begin
            tx_valid_reg <= 1'b1;
            tx_data_reg <= frame_word(tx_seq_reg, tx_h_reg, tx_len_reg, tx_i_reg, remote_ip);
            tx_keep_reg <= tx_end ? last_keep(tx_len_reg) : 8'hFF;
            tx_last_reg <= tx_end;
            tx_i_reg <= tx_i_reg + 1;
            if (tx_end) begin
                tx_seq_reg <= tx_seq_reg + 1;
                tx_gap_reg <= {gap, 4'd0};
                tx_state_reg <= TX_GAP;
            end
        end
    endcase

    if (rst) begin
        tx_state_reg <= TX_GAP;
        tx_seq_reg <= '0;
        tx_gap_reg <= '0;
        tx_valid_reg <= 1'b0;
    end
end

assign m_axis.tdata  = tx_data_reg;
assign m_axis.tkeep  = tx_keep_reg;
assign m_axis.tstrb  = tx_keep_reg;
assign m_axis.tid    = '0;
assign m_axis.tdest  = '0;
assign m_axis.tuser  = '0;
assign m_axis.tlast  = tx_last_reg;
assign m_axis.tvalid = tx_valid_reg;

// ---------------------------------------------------------------------------
// Receive: the values of the next frame are ready before this one ends
// ---------------------------------------------------------------------------

logic [31:0] rx_seq_reg = '0, rx_h_reg = '0;
logic [31:0] next_seq_reg = '0, next_h_reg = '0;
logic [10:0] rx_len_reg = '0, next_len_reg = '0;
logic [1:0]  init_reg = '0;     // the first frame after a reset
logic [7:0]  rx_i_reg = '0;

logic        cmp_valid_reg = 1'b0, cmp_last_reg = 1'b0, cmp_end_reg = 1'b0, cmp_ok_reg = 1'b1;
logic [63:0] cmp_data_reg = '0, cmp_want_reg = '0;
logic [7:0]  cmp_keep_reg = '0, cmp_want_keep_reg = '0;

logic [31:0] received_reg = '0, wrong_reg = '0, cpl_reg = '0;

wire rx_xfer = s_axis.tvalid;
wire rx_end = rx_i_reg == 8'((rx_len_reg - 11'd1) >> 3);
wire load = (rx_xfer && s_axis.tlast) || init_reg == 2;

logic beat_ok;
always_comb begin
    beat_ok = cmp_keep_reg == cmp_want_keep_reg && cmp_last_reg == cmp_end_reg;
    for (int b = 0; b < 8; b++) begin
        if (cmp_want_keep_reg[b] && cmp_data_reg[b*8 +: 8] != cmp_want_reg[b*8 +: 8]) beat_ok = 1'b0;
    end
end

assign s_axis.tready = 1'b1;
assign s_axis_cpl.tready = 1'b1;

always_ff @(posedge clk) begin
    if (init_reg != 3) init_reg <= init_reg + 1;
    next_h_reg <= mix(next_seq_reg);
    next_len_reg <= frame_len(next_h_reg);

    cmp_valid_reg <= rx_xfer;
    cmp_data_reg <= s_axis.tdata;
    cmp_keep_reg <= s_axis.tkeep;
    cmp_last_reg <= s_axis.tlast;
    cmp_want_reg <= frame_word(rx_seq_reg, rx_h_reg, rx_len_reg, rx_i_reg, local_ip);
    cmp_want_keep_reg <= rx_end ? last_keep(rx_len_reg) : 8'hFF;
    cmp_end_reg <= rx_end;

    if (rx_xfer) rx_i_reg <= s_axis.tlast ? '0 : rx_i_reg + 1;
    if (load) begin
        rx_seq_reg <= next_seq_reg;
        rx_h_reg <= next_h_reg;
        rx_len_reg <= next_len_reg;
        next_seq_reg <= next_seq_reg + 1;
    end

    if (cmp_valid_reg) begin
        cmp_ok_reg <= cmp_last_reg || (cmp_ok_reg && beat_ok);
        if (cmp_last_reg) begin
            received_reg <= received_reg + 1;
            wrong_reg <= wrong_reg + 32'(!(cmp_ok_reg && beat_ok));
        end
    end
    if (s_axis_cpl.tvalid) cpl_reg <= cpl_reg + 1;

    if (rst) begin
        init_reg <= '0;
        next_seq_reg <= '0;
        rx_i_reg <= '0;
        cmp_valid_reg <= 1'b0;
        cmp_ok_reg <= 1'b1;
        received_reg <= '0;
        wrong_reg <= '0;
        cpl_reg <= '0;
    end
end

assign stat_sent = tx_seq_reg;
assign stat_received = received_reg;
assign stat_wrong = wrong_reg;
assign stat_cpl = cpl_reg;

endmodule

`resetall
