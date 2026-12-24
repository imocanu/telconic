// SPDX-License-Identifier: CERN-OHL-S-2.0
/*
 * telconic: synchronous first-word-fall-through FIFO
 *
 * RAM_STYLE = "distributed": asynchronous read, maps to LUT RAM. Best for
 *   small FIFOs (up to ~64 entries).
 * RAM_STYLE = "block": synchronous read with an output register, maps to
 *   block/ultra RAM. Holds DEPTH entries in RAM plus one in the output
 *   register. Use it for deep or wide FIFOs.
 * Both styles show the first entry on m_data while m_valid is high.
 */

`resetall
`timescale 1ns / 1ps
`default_nettype none

module telconic_sync_fifo #(
    parameter int WIDTH = 32,
    // must be a power of two
    parameter int DEPTH = 16,
    // "distributed" or "block"
    parameter string RAM_STYLE = "distributed"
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

if (RAM_STYLE != "distributed" && RAM_STYLE != "block")
    $fatal(0, "Error: RAM_STYLE must be \"distributed\" or \"block\" (instance %m)");

logic [AW:0] wr_ptr_reg = '0;
logic [AW:0] rd_ptr_reg = '0;

wire full  = (wr_ptr_reg[AW] != rd_ptr_reg[AW]) && (wr_ptr_reg[AW-1:0] == rd_ptr_reg[AW-1:0]);
wire empty = wr_ptr_reg == rd_ptr_reg;

assign s_ready = !full;

if (RAM_STYLE == "block") begin : bram

    (* ram_style = "block" *)
    logic [WIDTH-1:0] mem[DEPTH];

    logic [WIDTH-1:0] out_data_reg = '0;
    logic             out_valid_reg = 1'b0;

    // move one entry from RAM to the output register when it is free
    wire load = !empty && (!out_valid_reg || m_ready);

    assign m_data = out_data_reg;
    assign m_valid = out_valid_reg;
    assign count = (AW+1)'(wr_ptr_reg - rd_ptr_reg) + (AW+1)'(out_valid_reg);

    always_ff @(posedge clk) begin
        if (s_valid && s_ready) begin
            mem[wr_ptr_reg[AW-1:0]] <= s_data;
            wr_ptr_reg <= wr_ptr_reg + 1;
        end

        if (load) begin
            out_data_reg <= mem[rd_ptr_reg[AW-1:0]];
            out_valid_reg <= 1'b1;
            rd_ptr_reg <= rd_ptr_reg + 1;
        end else if (m_ready) begin
            out_valid_reg <= 1'b0;
        end

        if (rst) begin
            wr_ptr_reg <= '0;
            rd_ptr_reg <= '0;
            out_valid_reg <= 1'b0;
        end
    end

end else begin : lutram

    (* ram_style = "distributed" *)
    logic [WIDTH-1:0] mem[DEPTH];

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

end

endmodule

`resetall
