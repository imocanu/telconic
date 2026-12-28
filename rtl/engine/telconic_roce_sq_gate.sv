// SPDX-License-Identifier: CERN-OHL-S-2.0
/*
 * telconic: discard the payload of refused requests (clk)
 *
 * The payload of a WRITE or SEND is fetched from the host before it is known if
 * the request goes to the RoCE core. For every packet, in order, s_pkt tells what
 * became of it: the payload of a refused one is dropped here, the rest passes.
 * The payload of a packet starts with a new beat.
 */

`resetall
`timescale 1ns / 1ps
`default_nettype none

module telconic_roce_sq_gate #(
    parameter int PMTU_BYTES = telconic_pkg::PMTU_BYTES,
    // packets whose payload is still on its way (power of two)
    parameter int DEPTH = 32
)
(
    input  wire logic               clk,
    input  wire logic               rst,

    input  wire logic               s_pkt_refused,
    input  wire logic [31:0]        s_pkt_len,      // bytes, 1 to PMTU_BYTES
    input  wire logic               s_pkt_valid,
    output wire logic               s_pkt_ready,

    telconic_axis_if.snk            s_axis,
    telconic_axis_if.src            m_axis
);

localparam int BYTES = s_axis.DATA_W/8;
localparam int BEAT_W = $clog2(PMTU_BYTES/BYTES);

wire [31:0]       last_beat = (s_pkt_len - 1) / BYTES;

wire              pkt_refused;
wire [BEAT_W-1:0] pkt_last;
wire              pkt_valid;

logic              active_reg = 1'b0;
logic              drop_reg = 1'b0;
logic [BEAT_W-1:0] left_reg = '0;

telconic_sync_fifo #(
    .WIDTH(1+BEAT_W),
    .DEPTH(DEPTH)
)
pkt_fifo_inst (
    .clk(clk),
    .rst(rst),
    .s_data({s_pkt_refused, last_beat[BEAT_W-1:0]}),
    .s_valid(s_pkt_valid),
    .s_ready(s_pkt_ready),
    .m_data({pkt_refused, pkt_last}),
    .m_valid(pkt_valid),
    .m_ready(!active_reg),
    .count()
);

assign m_axis.tdata  = s_axis.tdata;
assign m_axis.tkeep  = s_axis.tkeep;
assign m_axis.tstrb  = s_axis.tkeep;
assign m_axis.tid    = '0;
assign m_axis.tdest  = '0;
assign m_axis.tuser  = '0;
assign m_axis.tlast  = s_axis.tlast;
assign m_axis.tvalid = s_axis.tvalid && active_reg && !drop_reg;
assign s_axis.tready = active_reg && (drop_reg || m_axis.tready);

always_ff @(posedge clk) begin
    if (!active_reg) begin
        active_reg <= pkt_valid;
        drop_reg <= pkt_refused;
        left_reg <= pkt_last;
    end else if (s_axis.tvalid && s_axis.tready) begin
        active_reg <= left_reg != 0;
        left_reg <= left_reg - 1;
    end

    if (rst) begin
        active_reg <= 1'b0;
    end
end

endmodule

`resetall
