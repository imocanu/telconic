// SPDX-License-Identifier: CERN-OHL-S-2.0
/*
 * telconic: synchronous AXI stream FIFO used by the RoCE stack
 *
 * Replaces the vendor axis_data_fifo IP instances of the original RoCE stack
 * with the same port names (single clock, active-low reset). tkeep/tlast are
 * optional: unconnected inputs default to all ones / one.
 *
 * FIFOs of BRAM_MIN_DEPTH entries or more use block RAM, smaller ones LUT RAM.
 * (The 512-entry x 577-bit retransmission data FIFOs would otherwise take
 * about 300 kbit of LUT RAM each.)
 */

`resetall
`timescale 1ns / 1ps
`default_nettype none

module telconic_roce_axis_fifo #(
    parameter int DATA_BYTES = 64,
    parameter int DEPTH = 32,
    parameter int BRAM_MIN_DEPTH = 128
)
(
    input  wire logic                    s_axis_aclk,
    input  wire logic                    s_axis_aresetn,

    input  wire logic                    s_axis_tvalid,
    output wire logic                    s_axis_tready,
    input  wire logic [DATA_BYTES*8-1:0] s_axis_tdata,
    input  wire logic [DATA_BYTES-1:0]   s_axis_tkeep = '1,
    input  wire logic                    s_axis_tlast = 1'b1,

    output wire logic                    m_axis_tvalid,
    input  wire logic                    m_axis_tready,
    output wire logic [DATA_BYTES*8-1:0] m_axis_tdata,
    output wire logic [DATA_BYTES-1:0]   m_axis_tkeep,
    output wire logic                    m_axis_tlast
);

localparam int W = DATA_BYTES*8 + DATA_BYTES + 1;

wire [W-1:0] m_data;

telconic_sync_fifo #(
    .WIDTH(W),
    .DEPTH(DEPTH),
    .RAM_STYLE(DEPTH >= BRAM_MIN_DEPTH ? "block" : "distributed")
)
fifo_inst (
    .clk(s_axis_aclk),
    .rst(!s_axis_aresetn),
    .s_data({s_axis_tlast, s_axis_tkeep, s_axis_tdata}),
    .s_valid(s_axis_tvalid),
    .s_ready(s_axis_tready),
    .m_data(m_data),
    .m_valid(m_axis_tvalid),
    .m_ready(m_axis_tready),
    .count()
);

assign m_axis_tdata = m_data[0 +: DATA_BYTES*8];
assign m_axis_tkeep = m_data[DATA_BYTES*8 +: DATA_BYTES];
assign m_axis_tlast = m_data[W-1];

endmodule

`resetall
