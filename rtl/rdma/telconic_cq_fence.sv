// SPDX-License-Identifier: CERN-OHL-S-2.0
/*
 * telconic: hold completions until earlier payload is in host memory (clk)
 *
 * telconic_dma_client keeps several host writes in flight, so a completion
 * from the engine could reach software before the data it reports. Every
 * completion is tagged with the number of write requests so far (wr_req_cnt)
 * and leaves once that many host writes are done (wr_done_cnt). Completions
 * stay in order.
 *
 * The engine can also complete a READ before it requests the write of the last
 * data (rd_done). Such a completion is not accepted until that request came.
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

    input  wire logic [CNT_W-1:0]   wr_req_cnt,
    input  wire logic [CNT_W-1:0]   wr_done_cnt,
    input  wire logic               rd_done,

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

// READs whose last write was requested, but which are not completed yet
logic [CNT_W-1:0] rd_done_cnt_reg = '0;

// RoCE opcodes 0x0D to 0x10: READ response
wire s_cq_read = !s_cq.error && s_cq.opcode >= 5'h0D && s_cq.opcode <= 5'h10;

assign s_cq_ready = (wr_ptr_reg ^ rd_ptr_reg) != {1'b1, {AW{1'b0}}}
        && (!s_cq_read || rd_done_cnt_reg != 0);
assign m_cq = telconic_pkg::cqe_t'(cq_mem[rd_ptr_reg[AW-1:0]]);
assign m_cq_valid = rd_ptr_reg != rel_ptr_reg;

always_ff @(posedge clk) begin
    if (s_cq_valid && s_cq_ready) begin
        cq_mem[wr_ptr_reg[AW-1:0]] <= s_cq;
        cnt_mem[wr_ptr_reg[AW-1:0]] <= wr_req_cnt;
        wr_ptr_reg <= wr_ptr_reg + 1;
    end

    rd_done_cnt_reg <= rd_done_cnt_reg + CNT_W'(rd_done)
            - CNT_W'(s_cq_valid && s_cq_ready && s_cq_read);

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
        rd_done_cnt_reg <= '0;
    end
end

endmodule

`resetall
