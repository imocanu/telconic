// SPDX-License-Identifier: CERN-OHL-S-2.0
/*
 * telconic: give packets of the RoCE core their IPv6 header (clk)
 *
 * The core only knows IPv4. For a connection over IPv6 it gets the address
 * 240.6.0.<local QP> (ip6_tag), which no real host can have. Here packets to
 * such an address get an IPv6 header, with the destination that was stored for
 * the QP, and the rest of the packet moves down by 20 bytes. Other packets pass
 * unchanged, so IPv4 and IPv6 connections work at the same time.
 *
 * This sits in front of the ICRC, which covers the new header. The UDP checksum
 * is 0, the flow label too.
 *
 * tkeep must be contiguous, and only the last beat may be partial.
 */

`resetall
`timescale 1ns / 1ps
`default_nettype none

package telconic_roce_ip6_pkg;
    localparam logic [23:0] IP6_TAG = {8'd240, 8'd6, 8'd0};

    // a.b.c.d as 32'haabbccdd
    function automatic logic [31:0] ip6_tag(input logic [7:0] qpn);
        return {IP6_TAG, qpn};
    endfunction
endpackage

module telconic_roce_ip6_tx #(
    // QPs of the core: 2**QP_W
    parameter int QP_W = telconic_pkg::CORE_QP_W
)
(
    input  wire logic           clk,
    input  wire logic           rst,

    // destination of a QP
    input  wire logic           conn_we,
    input  wire logic [QP_W-1:0] conn_qpn,
    input  wire logic [127:0]   conn_ip6,       // first address byte in [127:120]
    input  wire logic [127:0]   local_ip6,

    telconic_axis_if.snk        s_axis,
    telconic_axis_if.src        m_axis
);

import telconic_roce_ip6_pkg::*;

if (s_axis.DATA_W != 512)
    $fatal(0, "Error: the data width must be 512 (instance %m)");

if (QP_W > 8)
    $fatal(0, "Error: the QP number must fit in 8 bits (instance %m)");

localparam int IP4_B = telconic_pkg::IPV4_HDR_BYTES;
localparam int IP6_B = telconic_pkg::IPV6_HDR_BYTES;
// bytes added, which is also what every beat leaves for the next one
localparam int ADD_B = IP6_B - IP4_B;
localparam int PASS_B = 64 - ADD_B;

function automatic logic [127:0] bswap128(input logic [127:0] v);
    logic [127:0] r;
    for (int i = 0; i < 16; i++) r[i*8 +: 8] = v[(15-i)*8 +: 8];
    return r;
endfunction

// ---------------------------------------------------------------------------
// Stage 1: read the address
// ---------------------------------------------------------------------------

(* ram_style = "distributed" *)
logic [127:0] ip6_mem[2**QP_W];

always_ff @(posedge clk) begin
    if (conn_we) begin
        ip6_mem[conn_qpn] <= conn_ip6;
    end
end

logic [511:0] in_data_reg = '0;
logic [63:0]  in_keep_reg = '0;
logic         in_last_reg = 1'b0;
logic         in_valid_reg = 1'b0;
logic         in_first_reg = 1'b0;
logic         in_v6_reg = 1'b0;
logic [127:0] in_ip6_reg = '0;
logic         first_reg = 1'b1;     // the next beat starts a packet

wire in_ready;

assign s_axis.tready = !in_valid_reg || in_ready;

always_ff @(posedge clk) begin
    if (s_axis.tready) begin
        in_valid_reg <= s_axis.tvalid;
        in_data_reg <= s_axis.tdata;
        in_keep_reg <= s_axis.tkeep;
        in_last_reg <= s_axis.tlast;
        in_first_reg <= first_reg;
        if (first_reg) begin
            in_v6_reg <= {s_axis.tdata[16*8 +: 8], s_axis.tdata[17*8 +: 8], s_axis.tdata[18*8 +: 8]} == IP6_TAG;
            in_ip6_reg <= ip6_mem[s_axis.tdata[19*8 +: QP_W]];
        end
        if (s_axis.tvalid) begin
            first_reg <= s_axis.tlast;
        end
    end

    if (rst) begin
        in_valid_reg <= 1'b0;
        first_reg <= 1'b1;
    end
end

// ---------------------------------------------------------------------------
// Stage 2: change the header, move the data
// ---------------------------------------------------------------------------

logic [511:0]         out_data_reg = '0;
logic [63:0]          out_keep_reg = '0;
logic                 out_last_reg = 1'b0;
logic                 out_valid_reg = 1'b0;

logic [ADD_B*8-1:0]   hold_data_reg = '0;
logic [ADD_B-1:0]     hold_keep_reg = '0;
logic                 flush_reg = 1'b0;     // the held bytes are the last ones

wire out_free = !out_valid_reg || m_axis.tready;

assign in_ready = out_free && !flush_reg;

// traffic class with the ECN bits, and hop limit, from the IPv4 header; the
// payload length is the UDP length
logic [IP6_B*8-1:0] hdr;

always_comb begin
    hdr = '0;
    hdr[0*8 +: 8] = {4'd6, in_data_reg[1*8+4 +: 4]};
    hdr[1*8 +: 8] = {in_data_reg[1*8 +: 4], 4'd0};
    hdr[4*8 +: 16] = in_data_reg[24*8 +: 16];
    hdr[6*8 +: 8] = in_data_reg[9*8 +: 8];
    hdr[7*8 +: 8] = in_data_reg[8*8 +: 8];
    hdr[8*8 +: 128] = bswap128(local_ip6);
    hdr[24*8 +: 128] = bswap128(in_ip6_reg);
end

assign m_axis.tdata  = out_data_reg;
assign m_axis.tkeep  = out_keep_reg;
assign m_axis.tstrb  = out_keep_reg;
assign m_axis.tid    = '0;
assign m_axis.tdest  = '0;
assign m_axis.tuser  = '0;
assign m_axis.tlast  = out_last_reg;
assign m_axis.tvalid = out_valid_reg;

always_ff @(posedge clk) begin
    if (m_axis.tready) begin
        out_valid_reg <= 1'b0;
    end

    if (flush_reg) begin
        if (out_free) begin
            out_data_reg <= 512'(hold_data_reg);
            out_keep_reg <= 64'(hold_keep_reg);
            out_last_reg <= 1'b1;
            out_valid_reg <= 1'b1;
            flush_reg <= 1'b0;
        end
    end else if (in_valid_reg && in_ready) begin
        out_valid_reg <= 1'b1;
        hold_data_reg <= in_data_reg[511:PASS_B*8];
        hold_keep_reg <= in_keep_reg[63:PASS_B];

        if (!in_v6_reg) begin
            out_data_reg <= in_data_reg;
            out_keep_reg <= in_keep_reg;
            out_last_reg <= in_last_reg;
        end else begin
            if (in_first_reg) begin
                out_data_reg <= {in_data_reg[PASS_B*8-1:IP4_B*8], hdr};
                out_data_reg[(IP6_B+6)*8 +: 16] <= '0;      // UDP checksum
                out_keep_reg <= {in_keep_reg[PASS_B-1:IP4_B], {IP6_B{1'b1}}};
            end else begin
                out_data_reg <= {in_data_reg[PASS_B*8-1:0], hold_data_reg};
                out_keep_reg <= {in_keep_reg[PASS_B-1:0], hold_keep_reg};
            end
            out_last_reg <= in_last_reg && !in_keep_reg[PASS_B];
            flush_reg <= in_last_reg && in_keep_reg[PASS_B];
        end
    end

    if (rst) begin
        out_valid_reg <= 1'b0;
        flush_reg <= 1'b0;
    end
end

endmodule

`resetall
