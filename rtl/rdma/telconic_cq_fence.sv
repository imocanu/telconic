// SPDX-License-Identifier: CERN-OHL-S-2.0
/*
 * telconic: hold completions until earlier payload is in host memory (clk)
 *
 * telconic_dma_client keeps several host writes in flight, so a completion
 * from the engine could reach software before the data it reports. Every
 * completion is tagged with the number of payload packets received so far
 * (wr_recv_cnt) and leaves once that many host writes are done (wr_done_cnt).
 * Completions stay in order.
 *
 * Entries are released one after the other as soon as their writes are done,
 * also while the output is blocked. The compared counts therefore stay close
 * together and may wrap.
 */

`resetall
`timescale 1ns / 1ps
`default_nettype none

module telconic_cq_fence #(
    // must be a power of two
    parameter int DEPTH = 16,
    parameter int CNT_W = 16
)
(
    input  wire logic               clk,
    input  wire logic               rst,

    input  wire logic [CNT_W-1:0]   wr_recv_cnt,
    input  wire logic [CNT_W-1:0]   wr_done_cnt,

    input  telconic_pkg::cqe_t      s_cq,
    input  wire logic               s_cq_valid,
    output wire logic               s_cq_ready,

    output telconic_pkg::cqe_t      m_cq,
    output wire logic               m_cq_valid,
    input  wire logic               m_cq_ready
);

localparam int AW = $clog2(DEPTH);

if (2**AW != DEPTH)
    $fatal(0, "Error: DEPTH must be a power of two (instance %m)");

(* ram_style = "distributed" *)
logic [$bits(telconic_pkg::cqe_t)-1:0] cq_mem[DEPTH];
(* ram_style = "distributed" *)
logic [CNT_W-1:0] cnt_mem[DEPTH];

logic [AW:0] wr_ptr_reg = '0;
logic [AW:0] rel_ptr_reg = '0;
logic [AW:0] rd_ptr_reg = '0;

wire [CNT_W-1:0] rel_diff = wr_done_cnt - cnt_mem[rel_ptr_reg[AW-1:0]];

assign s_cq_ready = (wr_ptr_reg ^ rd_ptr_reg) != {1'b1, {AW{1'b0}}};
assign m_cq = telconic_pkg::cqe_t'(cq_mem[rd_ptr_reg[AW-1:0]]);
assign m_cq_valid = rd_ptr_reg != rel_ptr_reg;

always_ff @(posedge clk) begin
    if (s_cq_valid && s_cq_ready) begin
        cq_mem[wr_ptr_reg[AW-1:0]] <= s_cq;
        cnt_mem[wr_ptr_reg[AW-1:0]] <= wr_recv_cnt;
        wr_ptr_reg <= wr_ptr_reg + 1;
    end

    // MSB set: writes still pending
    if (rel_ptr_reg != wr_ptr_reg && !rel_diff[CNT_W-1]) begin
        rel_ptr_reg <= rel_ptr_reg + 1;
    end

    if (m_cq_valid && m_cq_ready) begin
        rd_ptr_reg <= rd_ptr_reg + 1;
    end

    if (rst) begin
        wr_ptr_reg <= '0;
        rel_ptr_reg <= '0;
        rd_ptr_reg <= '0;
    end
end

endmodule

`resetall
