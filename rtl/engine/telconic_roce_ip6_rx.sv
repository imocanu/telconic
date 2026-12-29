// SPDX-License-Identifier: CERN-OHL-S-2.0
/*
 * telconic: change received IPv6 packets to IPv4 for the RoCE core (clk)
 *
 * The core only knows IPv4. The IPv6 header (40 bytes, no extension headers) is
 * replaced by an IPv4 header of 20 bytes, and the rest of the packet moves up.
 * The core finds the connection by the QP number and does not look at the
 * addresses, the IP length or the checksum, so the addresses are 0 here. The
 * ICRC was checked before this and does not match any more. IPv4 packets pass
 * unchanged.
 *
 * tkeep must be contiguous, and only the last beat may be partial.
 */

`resetall
`timescale 1ns / 1ps
`default_nettype none

module telconic_roce_ip6_rx
(
    input  wire logic       clk,
    input  wire logic       rst,

    telconic_axis_if.snk    s_axis,
    telconic_axis_if.src    m_axis
);

if (s_axis.DATA_W != 512)
    $fatal(0, "Error: the data width must be 512 (instance %m)");

// bytes removed, and bytes of a beat that wait for the next one
localparam int CUT_B = telconic_pkg::IPV6_HDR_BYTES - telconic_pkg::IPV4_HDR_BYTES;
localparam int HOLD_B = 64 - CUT_B;

logic [511:0]          out_data_reg = '0;
logic [63:0]           out_keep_reg = '0;
logic                  out_last_reg = 1'b0;
logic                  out_valid_reg = 1'b0;

logic [HOLD_B*8-1:0]   hold_data_reg = '0;
logic [HOLD_B-1:0]     hold_keep_reg = '0;
logic                  flush_reg = 1'b0;    // the held bytes are the last ones
logic                  first_reg = 1'b1;    // the next beat starts a packet
logic                  v6_reg = 1'b0;

wire out_free = !out_valid_reg || m_axis.tready;
wire v6 = first_reg ? s_axis.tdata[7:4] == 4'd6 : v6_reg;

// IPv4 header: total length = UDP length + 20, DF, UDP; the traffic class with
// the ECN bits and the hop limit are kept
wire [15:0] ip_len = {s_axis.tdata[4*8 +: 8], s_axis.tdata[5*8 +: 8]} + 16'(telconic_pkg::IPV4_HDR_BYTES);

logic [HOLD_B*8-1:0] first_data;

always_comb begin
    first_data = s_axis.tdata[511:CUT_B*8];
    first_data[telconic_pkg::IPV4_HDR_BYTES*8-1:0] = '0;
    first_data[0*8 +: 8] = 8'h45;
    first_data[1*8 +: 8] = {s_axis.tdata[3:0], s_axis.tdata[15:12]};
    first_data[2*8 +: 8] = ip_len[15:8];
    first_data[3*8 +: 8] = ip_len[7:0];
    first_data[6*8 +: 8] = 8'h40;
    first_data[8*8 +: 8] = s_axis.tdata[7*8 +: 8];
    first_data[9*8 +: 8] = s_axis.tdata[6*8 +: 8];
end

assign s_axis.tready = out_free && !flush_reg;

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
    end else if (s_axis.tvalid && s_axis.tready) begin
        first_reg <= s_axis.tlast;
        v6_reg <= v6;

        hold_data_reg <= first_reg ? first_data : s_axis.tdata[511:CUT_B*8];
        hold_keep_reg <= s_axis.tkeep[63:CUT_B];

        if (!v6) begin
            out_data_reg <= s_axis.tdata;
            out_keep_reg <= s_axis.tkeep;
            out_last_reg <= s_axis.tlast;
            out_valid_reg <= 1'b1;
        end else if (first_reg) begin
            // nothing to send yet, unless the packet ends here
            flush_reg <= s_axis.tlast;
        end else begin
            out_data_reg <= {s_axis.tdata[CUT_B*8-1:0], hold_data_reg};
            out_keep_reg <= {s_axis.tkeep[CUT_B-1:0], hold_keep_reg};
            out_last_reg <= s_axis.tlast && !s_axis.tkeep[CUT_B];
            out_valid_reg <= 1'b1;
            flush_reg <= s_axis.tlast && s_axis.tkeep[CUT_B];
        end
    end

    if (rst) begin
        out_valid_reg <= 1'b0;
        flush_reg <= 1'b0;
        first_reg <= 1'b1;
    end
end

endmodule

`resetall
