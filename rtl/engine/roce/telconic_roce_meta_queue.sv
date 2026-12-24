// SPDX-License-Identifier: MIT
// telconic: derived from Coyote/hw/hdl/common/queues/meta_queue.sv (renamed). Original notices kept below.
/**
 * This file is part of the Coyote <https://github.com/fpgasystems/Coyote>
 *
 * MIT Licence
 * Copyright (c) 2021-2026, Systems Group, ETH Zurich
 * All rights reserved.
 *
 * Permission is hereby granted, free of charge, to any person obtaining a copy
 * of this software and associated documentation files (the "Software"), to deal
 * in the Software without restriction, including without limitation the rights
 * to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
 * copies of the Software, and to permit persons to whom the Software is
 * furnished to do so, subject to the following conditions:

 * The above copyright notice and this permission notice shall be included in all
 * copies or substantial portions of the Software.

 * THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
 * IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
 * FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
 * AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
 * LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
 * OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
 * SOFTWARE.
 */


`timescale 1ns / 1ps

import telconic_roce_pkg::*;

module telconic_roce_meta_queue #(
    parameter integer       DATA_BITS = 32
) (
	input logic 			aclk,
	input logic 			aresetn,
	
	telconic_roce_metaintf.s			s_meta,
	telconic_roce_metaintf.m		    m_meta
);

// The vendor IPs exist in a few fixed widths only: the data travels zero-padded on the
// narrowest one that holds DATA_BITS. Selecting only on an exact width would instantiate nothing
// for any other width and leave the channel undriven, which synthesis merely warns about.
localparam integer IP_BITS = DATA_BITS <= 8 ? 8 :
                             DATA_BITS <= 16 ? 16 :
                             DATA_BITS <= 32 ? 32 :
                             DATA_BITS <= 64 ? 64 :
                             DATA_BITS <= 96 ? 96 :
                             DATA_BITS <= 128 ? 128 :
                             DATA_BITS <= 256 ? 256 :
                             DATA_BITS <= 512 ? 512 : 0;

// DATA_BITS wide when no IP fits, so that only the error below reports it
localparam integer PAD_BITS = IP_BITS == 0 ? DATA_BITS : IP_BITS;

logic [PAD_BITS-1:0] s_data;
logic [PAD_BITS-1:0] m_data;

always_comb begin
	s_data = '0;
	s_data[DATA_BITS-1:0] = s_meta.data;
end
assign m_meta.data = m_data[DATA_BITS-1:0];

if(IP_BITS == 8) begin
	telconic_roce_axis_fifo #(.DATA_BYTES(1), .DEPTH(32)) inst_meta (
        .s_axis_aresetn(aresetn),
        .s_axis_aclk(aclk),
        .s_axis_tvalid(s_meta.valid),
        .s_axis_tready(s_meta.ready),
        .s_axis_tdata(s_data),
        .m_axis_tvalid(m_meta.valid),
        .m_axis_tready(m_meta.ready),
        .m_axis_tdata(m_data)
    );
end
else if(IP_BITS == 16) begin
	telconic_roce_axis_fifo #(.DATA_BYTES(2), .DEPTH(32)) inst_meta (
        .s_axis_aresetn(aresetn),
        .s_axis_aclk(aclk),
        .s_axis_tvalid(s_meta.valid),
        .s_axis_tready(s_meta.ready),
        .s_axis_tdata(s_data),
        .m_axis_tvalid(m_meta.valid),
        .m_axis_tready(m_meta.ready),
        .m_axis_tdata(m_data)
    );
end
else if(IP_BITS == 32) begin
	telconic_roce_axis_fifo #(.DATA_BYTES(4), .DEPTH(32)) inst_meta (
        .s_axis_aresetn(aresetn),
        .s_axis_aclk(aclk),
        .s_axis_tvalid(s_meta.valid),
        .s_axis_tready(s_meta.ready),
        .s_axis_tdata(s_data),
        .m_axis_tvalid(m_meta.valid),
        .m_axis_tready(m_meta.ready),
        .m_axis_tdata(m_data)
    );
end
else if(IP_BITS == 64) begin
	telconic_roce_axis_fifo #(.DATA_BYTES(8), .DEPTH(32)) inst_meta (
        .s_axis_aresetn(aresetn),
        .s_axis_aclk(aclk),
        .s_axis_tvalid(s_meta.valid),
        .s_axis_tready(s_meta.ready),
        .s_axis_tdata(s_data),
        .m_axis_tvalid(m_meta.valid),
        .m_axis_tready(m_meta.ready),
        .m_axis_tdata(m_data)
    );
end
else if(IP_BITS == 96) begin
	telconic_roce_axis_fifo #(.DATA_BYTES(12), .DEPTH(32)) inst_meta (
        .s_axis_aresetn(aresetn),
        .s_axis_aclk(aclk),
        .s_axis_tvalid(s_meta.valid),
        .s_axis_tready(s_meta.ready),
        .s_axis_tdata(s_data),
        .m_axis_tvalid(m_meta.valid),
        .m_axis_tready(m_meta.ready),
        .m_axis_tdata(m_data)
    );
end
else if(IP_BITS == 128) begin
	telconic_roce_axis_fifo #(.DATA_BYTES(16), .DEPTH(32)) inst_meta (
        .s_axis_aresetn(aresetn),
        .s_axis_aclk(aclk),
        .s_axis_tvalid(s_meta.valid),
        .s_axis_tready(s_meta.ready),
        .s_axis_tdata(s_data),
        .m_axis_tvalid(m_meta.valid),
        .m_axis_tready(m_meta.ready),
        .m_axis_tdata(m_data)
    );
end
else if(IP_BITS == 256) begin
	telconic_roce_axis_fifo #(.DATA_BYTES(32), .DEPTH(32)) inst_meta (
        .s_axis_aresetn(aresetn),
        .s_axis_aclk(aclk),
        .s_axis_tvalid(s_meta.valid),
        .s_axis_tready(s_meta.ready),
        .s_axis_tdata(s_data),
        .m_axis_tvalid(m_meta.valid),
        .m_axis_tready(m_meta.ready),
        .m_axis_tdata(m_data)
    );
end
else if(IP_BITS == 512) begin
	telconic_roce_axis_fifo #(.DATA_BYTES(64), .DEPTH(32)) inst_meta (
        .s_axis_aresetn(aresetn),
        .s_axis_aclk(aclk),
        .s_axis_tvalid(s_meta.valid),
        .s_axis_tready(s_meta.ready),
        .s_axis_tdata(s_data),
        .m_axis_tvalid(m_meta.valid),
        .m_axis_tready(m_meta.ready),
        .m_axis_tdata(m_data)
    );
end
else begin
	$error("meta_queue: DATA_BITS = %0d is wider than the widest IP (512 bits)", DATA_BITS);
end

endmodule

