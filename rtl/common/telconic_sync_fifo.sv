// SPDX-License-Identifier: CERN-OHL-S-2.0
/*
 * telconic: small synchronous first-word-fall-through FIFO
 */

`resetall
`timescale 1ns / 1ps
`default_nettype none

module telconic_sync_fifo #(
    parameter int WIDTH = 32,
    // must be a power of two
    parameter int DEPTH = 16
)
(
    input  wire logic              clk,
    input  wire logic              rst,

    input  wire logic [WIDTH-1:0]  s_data,
    input  wire logic              s_valid,
    output wire logic              s_ready,

    output wire logic [WIDTH-1:0]  m_data,
    output wire logic              m_valid,
    input  wire logic              m_ready,

    output wire logic [$clog2(DEPTH):0] count
);

localparam int AW = $clog2(DEPTH);

if (2**AW != DEPTH)
    $fatal(0, "Error: DEPTH must be a power of two (instance %m)");

logic [WIDTH-1:0] mem[DEPTH];

logic [AW:0] wr_ptr_reg = '0;
logic [AW:0] rd_ptr_reg = '0;

wire full  = (wr_ptr_reg[AW] != rd_ptr_reg[AW]) && (wr_ptr_reg[AW-1:0] == rd_ptr_reg[AW-1:0]);
wire empty = wr_ptr_reg == rd_ptr_reg;

assign s_ready = !full;
assign m_valid = !empty;
assign m_data = mem[rd_ptr_reg[AW-1:0]];
assign count = wr_ptr_reg - rd_ptr_reg;

always_ff @(posedge clk) begin
    if (s_valid && s_ready) begin
        mem[wr_ptr_reg[AW-1:0]] <= s_data;
        wr_ptr_reg <= wr_ptr_reg + 1;
    end

    if (m_valid && m_ready) begin
        rd_ptr_reg <= rd_ptr_reg + 1;
    end

    if (rst) begin
        wr_ptr_reg <= '0;
        rd_ptr_reg <= '0;
    end
end

endmodule

`resetall
