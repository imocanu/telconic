// SPDX-License-Identifier: CERN-OHL-S-2.0
/*
 * telconic: remove the Ethernet header from each frame
 *
 * Input: Ethernet frames, untagged (14-byte header) or with one 802.1Q tag
 * (18-byte header, TPID 0x8100 in bytes 12..13). Output: the IP packets.
 * tkeep must be contiguous from bit 0, and only the last beat of a frame
 * may be partial. Frames no longer than their header are dropped.
 */

`resetall
`timescale 1ns / 1ps
`default_nettype none

module telconic_eth_strip
(
    input  wire logic  clk,
    input  wire logic  rst,

    telconic_axis_if.snk   s_axis,
    telconic_axis_if.src   m_axis
);

import telconic_pkg::*;

localparam int DATA_W = s_axis.DATA_W;
localparam int B = s_axis.KEEP_W;
localparam int S0 = ETH_HDR_BYTES;       // untagged
localparam int S1 = ETH_VLAN_HDR_BYTES;  // 802.1Q tagged

if (S1 >= B)
    $fatal(0, "Error: the Ethernet header must fit in one beat (instance %m)");

logic [DATA_W-1:0] prev_data_reg = '0;
logic [B-1:0]      prev_keep_reg = '0;
logic              prev_valid_reg = 1'b0;
logic              flush_reg = 1'b0;
logic              tag_reg = 1'b0;

logic [DATA_W-1:0] out_data_reg = '0;
logic [B-1:0]      out_keep_reg = '0;
logic              out_last_reg = 1'b0;
logic              out_valid_reg = 1'b0;

wire out_can_load = !out_valid_reg || m_axis.tready;

assign s_axis.tready = out_can_load && !flush_reg;

assign m_axis.tdata  = out_data_reg;
assign m_axis.tkeep  = out_keep_reg;
assign m_axis.tstrb  = out_keep_reg;
assign m_axis.tid    = '0;
assign m_axis.tdest  = '0;
assign m_axis.tuser  = '0;
assign m_axis.tlast  = out_last_reg;
assign m_axis.tvalid = out_valid_reg;

// header type of the frame in progress (first beat: decide from the data)
wire first_tagged = {s_axis.tdata[12*8 +: 8], s_axis.tdata[13*8 +: 8]} == ETH_TYPE_VLAN;

// bytes S..B-1 of the previous beat, then bytes 0..S-1 of the current beat
wire [DATA_W-1:0] comb_data_0 = (prev_data_reg >> (S0*8)) | (s_axis.tdata << ((B-S0)*8));
wire [B-1:0]      comb_keep_0 = (prev_keep_reg >> S0) | (s_axis.tkeep << (B-S0));
wire [DATA_W-1:0] comb_data_1 = (prev_data_reg >> (S1*8)) | (s_axis.tdata << ((B-S1)*8));
wire [B-1:0]      comb_keep_1 = (prev_keep_reg >> S1) | (s_axis.tkeep << (B-S1));

// current beat has bytes beyond the part that fits in this output beat
wire cur_spill = tag_reg ? s_axis.tkeep[S1] : s_axis.tkeep[S0];

always_ff @(posedge clk) begin
    if (m_axis.tready) begin
        out_valid_reg <= 1'b0;
    end

    if (out_can_load) begin
        if (flush_reg) begin
            // emit the remainder of the last input beat
            out_data_reg <= tag_reg ? prev_data_reg >> (S1*8) : prev_data_reg >> (S0*8);
            out_keep_reg <= tag_reg ? prev_keep_reg >> S1 : prev_keep_reg >> S0;
            out_last_reg <= 1'b1;
            out_valid_reg <= 1'b1;
            prev_valid_reg <= 1'b0;
            flush_reg <= 1'b0;
        end else if (s_axis.tvalid) begin
            if (!prev_valid_reg) begin
                // first beat of a frame
                tag_reg <= first_tagged;
                if (s_axis.tlast) begin
                    if (first_tagged ? s_axis.tkeep[S1] : s_axis.tkeep[S0]) begin
                        out_data_reg <= first_tagged ? s_axis.tdata >> (S1*8) : s_axis.tdata >> (S0*8);
                        out_keep_reg <= first_tagged ? s_axis.tkeep >> S1 : s_axis.tkeep >> S0;
                        out_last_reg <= 1'b1;
                        out_valid_reg <= 1'b1;
                    end
                end else begin
                    prev_data_reg <= s_axis.tdata;
                    prev_keep_reg <= s_axis.tkeep;
                    prev_valid_reg <= 1'b1;
                end
            end else begin
                out_data_reg <= tag_reg ? comb_data_1 : comb_data_0;
                out_keep_reg <= tag_reg ? comb_keep_1 : comb_keep_0;
                out_valid_reg <= 1'b1;
                out_last_reg <= 1'b0;

                prev_data_reg <= s_axis.tdata;
                prev_keep_reg <= s_axis.tkeep;

                if (s_axis.tlast) begin
                    if (!cur_spill) begin
                        out_last_reg <= 1'b1;
                        prev_valid_reg <= 1'b0;
                    end else begin
                        flush_reg <= 1'b1;
                    end
                end
            end
        end
    end

    if (rst) begin
        prev_valid_reg <= 1'b0;
        flush_reg <= 1'b0;
        out_valid_reg <= 1'b0;
    end
end

endmodule

`resetall
