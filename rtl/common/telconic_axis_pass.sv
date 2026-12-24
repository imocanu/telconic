// SPDX-License-Identifier: CERN-OHL-S-2.0
/*
 * telconic: AXI stream pass-through (connects two interface instances)
 */

`resetall
`timescale 1ns / 1ps
`default_nettype none

module telconic_axis_pass
(
    telconic_axis_if.snk  s_axis,
    telconic_axis_if.src  m_axis
);

assign m_axis.tdata  = s_axis.tdata;
assign m_axis.tkeep  = s_axis.tkeep;
assign m_axis.tstrb  = s_axis.tstrb;
assign m_axis.tid    = s_axis.tid;
assign m_axis.tdest  = s_axis.tdest;
assign m_axis.tuser  = s_axis.tuser;
assign m_axis.tlast  = s_axis.tlast;
assign m_axis.tvalid = s_axis.tvalid;
assign s_axis.tready = m_axis.tready;

endmodule

`resetall
