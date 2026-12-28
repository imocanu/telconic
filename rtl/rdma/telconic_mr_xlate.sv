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
 * A request without a host buffer (no_buf) is always discarded, but is no
 * violation. A request with a DMA address from software (dma) is not checked.
 *
 * The lowest-numbered matching region wins. A request takes three cycles:
 * register it, check the range against every region, select the region. One
 * request is handled at a time (at most one every three cycles; the shortest
 * packet takes longer on the wire), and the region is always read in the cycle
 * after its range check. Software must clear a region's valid bit before it
 * changes the region; a request then cannot use a half-changed one.
 * A request that already passed the check still completes afterwards.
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

mem_req_t        req_reg = '0;

// one-hot, zero when idle
logic            check_reg = 1'b0;
logic            select_reg = 1'b0;
logic            valid_reg = 1'b0;

logic [N_MR-1:0] match_reg = '0;
logic            hit_reg = 1'b0;
logic [63:0]     va_reg = '0;
logic [63:0]     dma_reg = '0;

assign s_req_ready = !check_reg && !select_reg && (!valid_reg || m_req_ready);

// range check on the registered request
wire [64:0] req_end = {1'b0, req_reg.addr} + {33'd0, req_reg.len};

logic [N_MR-1:0] match;

always_comb begin
    for (int n = 0; n < N_MR; n++) begin
        match[n] = mr[n].valid && (IS_WRITE ? mr[n].wr : mr[n].rd)
                && req_reg.addr >= mr[n].va
                && req_end <= {1'b0, mr[n].va} + {1'b0, mr[n].len};
    end
end

// select the region
logic [63:0] sel_va;
logic [63:0] sel_dma;

always_comb begin
    sel_va = '0;
    sel_dma = '0;
    for (int n = N_MR-1; n >= 0; n--) begin
        if (match_reg[n]) begin
            sel_va = mr[n].va;
            sel_dma = mr[n].dma;
        end
    end
end

always_ff @(posedge clk) begin
    check_reg <= s_req_valid && s_req_ready;
    select_reg <= check_reg;
    valid_reg <= select_reg || (valid_reg && !m_req_ready);

    if (s_req_ready) begin
        req_reg <= s_req;
    end

    match_reg <= match;

    if (select_reg) begin
        hit_reg <= |match_reg;
        va_reg <= sel_va;
        dma_reg <= sel_dma;
    end

    if (rst) begin
        check_reg <= 1'b0;
        select_reg <= 1'b0;
        valid_reg <= 1'b0;
    end
end

always_comb begin
    m_req = req_reg;
    if (enforce && !req_reg.dma) begin
        m_req.addr = dma_reg + (req_reg.addr - va_reg);
    end
end

wire violation = enforce && !req_reg.dma && !hit_reg;

assign m_req_discard = req_reg.no_buf || violation;
assign m_req_valid = valid_reg;

assign stat_violation = valid_reg && m_req_ready && violation;

endmodule

`resetall
