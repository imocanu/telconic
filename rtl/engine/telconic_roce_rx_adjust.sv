// SPDX-License-Identifier: CERN-OHL-S-2.0
/*
 * telconic: change received packets to what the RoCE core takes (clk)
 *
 * s_axis.tuser, valid with the first beat of a packet:
 *   RX_KEEP    pass it on
 *   RX_CUT_40  remove 4 bytes (immediate data) at byte 40, behind the BTH
 *   RX_CUT_56  the same at byte 56, behind the RETH
 *   RX_ADD     add 4 bytes to a packet without data, which is one beat
 * The UDP length changes accordingly. The core does not read the IP length and
 * does not check the ICRC (telconic_roce_icrc_check does, in front of this).
 */

`resetall
`timescale 1ns / 1ps
`default_nettype none

package telconic_roce_rx_adjust_pkg;
    localparam logic [1:0] RX_KEEP   = 2'd0;
    localparam logic [1:0] RX_CUT_40 = 2'd1;
    localparam logic [1:0] RX_CUT_56 = 2'd2;
    localparam logic [1:0] RX_ADD    = 2'd3;
endpackage

module telconic_roce_rx_adjust
(
    input  wire logic   clk,
    input  wire logic   rst,

    telconic_axis_if.snk    s_axis,
    telconic_axis_if.src    m_axis
);

import telconic_roce_rx_adjust_pkg::*;

if (s_axis.DATA_W != 512)
    $fatal(0, "Error: the data width must be 512 (instance %m)");

// One beat is held here. While 4 bytes are being cut, it is complete only with
// the first 4 bytes of the next one.
logic [511:0] data_reg = '0;
logic [63:0]  keep_reg = '0;
logic         last_reg = 1'b0;
logic         valid_reg = 1'b0;
logic         cut_reg = 1'b0;       // bytes 60 to 63 come with the next beat
logic         first_reg = 1'b1;     // the next beat starts a packet

wire       cut_first = s_axis.tuser == RX_CUT_40 || s_axis.tuser == RX_CUT_56;
wire       cut = first_reg ? cut_first : cut_reg;

wire [15:0] ulen = {s_axis.tdata[24*8 +: 8], s_axis.tdata[25*8 +: 8]};
wire [15:0] ulen_new = cut_first ? ulen - 16'd4 : ulen + 16'd4;

// the held beat waits for the next one
wire wait_next = cut_reg && !last_reg;
// the next beat has nothing more than these 4 bytes
wire merge_last = wait_next && s_axis.tlast && !s_axis.tkeep[4];

assign s_axis.tready = !valid_reg || m_axis.tready;

assign m_axis.tvalid = valid_reg && (!wait_next || s_axis.tvalid);
assign m_axis.tdata  = wait_next ? {s_axis.tdata[31:0], data_reg[479:0]} : data_reg;
assign m_axis.tkeep  = wait_next ? {s_axis.tkeep[3:0], keep_reg[59:0]} : keep_reg;
assign m_axis.tlast  = last_reg || merge_last;
assign m_axis.tstrb  = m_axis.tkeep;
assign m_axis.tid    = '0;
assign m_axis.tdest  = '0;
assign m_axis.tuser  = '0;

always_ff @(posedge clk) begin
    if (m_axis.tready && m_axis.tvalid) begin
        valid_reg <= 1'b0;
    end

    if (s_axis.tvalid && s_axis.tready) begin
        valid_reg <= !merge_last;
        last_reg <= s_axis.tlast;
        cut_reg <= cut;
        first_reg <= s_axis.tlast;

        data_reg <= s_axis.tdata;
        keep_reg <= s_axis.tkeep;
        if (cut) begin
            data_reg <= s_axis.tdata >> 32;
            keep_reg <= s_axis.tkeep >> 4;
        end
        if (first_reg) begin
            if (cut) begin
                data_reg[40*8-1:0] <= s_axis.tdata[40*8-1:0];
                if (s_axis.tuser == RX_CUT_56) begin
                    data_reg[56*8-1:0] <= s_axis.tdata[56*8-1:0];
                end
            end else if (s_axis.tuser == RX_ADD) begin
                keep_reg <= (s_axis.tkeep << 4) | 64'hF;
            end
            if (s_axis.tuser != RX_KEEP) begin
                {data_reg[24*8 +: 8], data_reg[25*8 +: 8]} <= ulen_new;
            end
        end
    end

    if (rst) begin
        valid_reg <= 1'b0;
        cut_reg <= 1'b0;
        first_reg <= 1'b1;
    end
end

endmodule

`resetall
