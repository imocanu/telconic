// SPDX-License-Identifier: CERN-OHL-S-2.0
/*
 * telconic: memory region check and address translation (clk)
 *
 * Every memory request from the RoCE engine is checked against the memory
 * region table before it reaches the DMA client:
 *   - the whole range [addr, addr+len) must lie inside one valid region
 *   - the region must allow the access (IS_WRITE: wr flag, else rd flag)
 * A matching request leaves with addr translated to dma + (addr - va).
 * A failing request leaves with discard = 1 and stat_violation pulses; the
 * DMA client then consumes (writes) or zero-fills (reads) the data without
 * touching host memory, so the engine's data streams stay aligned.
 *
 * With enforce = 0 requests pass unchanged (address = DMA address), which is
 * the behavior before memory regions existed.
 *
 * One register stage; the lowest-numbered matching region wins.
 */

`resetall
`timescale 1ns / 1ps
`default_nettype none

module telconic_mr_xlate #(
    parameter int N_MR = 16,
    parameter logic IS_WRITE = 1'b1
)
(
    input  wire logic               clk,
    input  wire logic               rst,

    input  wire logic               enforce,
    input  telconic_pkg::mr_t       mr[N_MR],

    input  telconic_pkg::mem_req_t  s_req,
    input  wire logic               s_req_valid,
    output wire logic               s_req_ready,

    output telconic_pkg::mem_req_t  m_req,
    output wire logic               m_req_discard,
    output wire logic               m_req_valid,
    input  wire logic               m_req_ready,

    output wire logic               stat_violation
);

import telconic_pkg::*;

mem_req_t req_reg = '0;
logic     valid_reg = 1'b0;

assign s_req_ready = !valid_reg || m_req_ready;

always_ff @(posedge clk) begin
    if (s_req_ready) begin
        valid_reg <= s_req_valid;
        if (s_req_valid) begin
            req_reg <= s_req;
        end
    end

    if (rst) begin
        valid_reg <= 1'b0;
    end
end

// lookup on the registered request
wire [64:0] req_end = {1'b0, req_reg.addr} + {33'd0, req_reg.len};

logic        hit;
logic [63:0] xlate_addr;

always_comb begin
    hit = 1'b0;
    xlate_addr = '0;
    for (int n = N_MR-1; n >= 0; n--) begin
        if (mr[n].valid && (IS_WRITE ? mr[n].wr : mr[n].rd)
                && req_reg.addr >= mr[n].va
                && req_end <= {1'b0, mr[n].va} + {1'b0, mr[n].len}) begin
            hit = 1'b1;
            xlate_addr = mr[n].dma + (req_reg.addr - mr[n].va);
        end
    end
end

always_comb begin
    m_req = req_reg;
    if (enforce) begin
        m_req.addr = xlate_addr;
    end
end

assign m_req_discard = enforce && !hit;
assign m_req_valid = valid_reg;

assign stat_violation = valid_reg && m_req_ready && enforce && !hit;

endmodule

`resetall
