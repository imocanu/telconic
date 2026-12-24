// SPDX-License-Identifier: CERN-OHL-S-2.0
/*
 * telconic: TX completion filter (MAC TX clock domain)
 *
 * The telconic MAC returns one completion per transmitted frame and copies the
 * frame's tid into the completion. telconic marks RoCE frames by setting the
 * tid MSB. NIC core waits for exactly one completion per frame it sent, so
 * completions for RoCE frames are dropped here.
 */

`resetall
`timescale 1ns / 1ps
`default_nettype none

module telconic_tx_cpl_filter
(
    telconic_axis_if.snk  s_axis_cpl,
    telconic_axis_if.src  m_axis_cpl,

    output wire logic stat_roce_cpl
);

localparam int ID_W = s_axis_cpl.ID_W;

wire drop = s_axis_cpl.tid[ID_W-1];

assign m_axis_cpl.tdata  = s_axis_cpl.tdata;
assign m_axis_cpl.tkeep  = s_axis_cpl.tkeep;
assign m_axis_cpl.tstrb  = s_axis_cpl.tstrb;
assign m_axis_cpl.tid    = s_axis_cpl.tid;
assign m_axis_cpl.tdest  = s_axis_cpl.tdest;
assign m_axis_cpl.tuser  = s_axis_cpl.tuser;
assign m_axis_cpl.tlast  = s_axis_cpl.tlast;
assign m_axis_cpl.tvalid = s_axis_cpl.tvalid && !drop;

assign s_axis_cpl.tready = drop ? 1'b1 : m_axis_cpl.tready;

assign stat_roce_cpl = s_axis_cpl.tvalid && drop;

endmodule

`resetall
