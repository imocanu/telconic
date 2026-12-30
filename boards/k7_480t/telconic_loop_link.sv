// SPDX-License-Identifier: CERN-OHL-S-2.0
/*
 * telconic: one direction of the link in the loop test
 *
 * Carries IP packets from one RDMA block to the other. Each packet is dropped or damaged
 * (one bit of its first beat) by chance: probability drop_p / 65536 and bad_p / 65536.
 * Short packets are made longer, as the Ethernet MAC does it.
 */

`resetall
`timescale 1ns / 1ps
`default_nettype none

module telconic_loop_link #(
    parameter logic [31:0] LFSR_INIT = 32'h1
)
(
    input  wire logic         clk,
    input  wire logic         rst,

    telconic_axis_if.snk      s_axis,
    telconic_axis_if.src      m_axis,

    input  wire logic [15:0]  drop_p,
    input  wire logic [15:0]  bad_p,

    input  wire logic         clear,
    output wire logic [31:0]  stat_pkts,
    output wire logic [31:0]  stat_beats,
    output wire logic [31:0]  stat_dropped,
    output wire logic [31:0]  stat_damaged,
    // cycles from the first beat after clear to the last one
    output wire logic [31:0]  stat_cycles
);

logic [31:0] lfsr_reg = LFSR_INIT;
logic        first_reg = 1'b1;
logic        drop_reg = 1'b0;

wire drop = first_reg ? lfsr_reg[15:0] < drop_p : drop_reg;
wire bad = first_reg && !drop && lfsr_reg[31:16] < bad_p;
wire [63:0] keep = s_axis.tkeep | (first_reg ? 64'h3FFF_FFFF_FFFF : 64'h0);
wire xfer = s_axis.tvalid && s_axis.tready;

wire         fifo_ready;
wire [576:0] fifo_data;
wire         fifo_valid;

assign s_axis.tready = fifo_ready || drop;

telconic_sync_fifo #(
    .WIDTH(577),
    .DEPTH(512),
    .RAM_STYLE("block")
)
fifo_inst (
    .clk(clk),
    .rst(rst),
    // a bit of the BTH: not one that the ICRC leaves out
    .s_data({s_axis.tlast, keep, s_axis.tdata ^ (512'(bad) << 270)}),
    .s_valid(s_axis.tvalid && !drop),
    .s_ready(fifo_ready),
    .m_data(fifo_data),
    .m_valid(fifo_valid),
    .m_ready(m_axis.tready),
    .count()
);

assign m_axis.tdata  = fifo_data[0 +: 512];
assign m_axis.tkeep  = fifo_data[512 +: 64];
assign m_axis.tstrb  = fifo_data[512 +: 64];
assign m_axis.tlast  = fifo_data[576];
assign m_axis.tvalid = fifo_valid;
assign m_axis.tid    = '0;
assign m_axis.tdest  = '0;
assign m_axis.tuser  = '0;

logic [31:0] pkts_reg = '0, beats_reg = '0, dropped_reg = '0, damaged_reg = '0;
logic [31:0] time_reg = '0, cycles_reg = '0;
logic        run_reg = 1'b0;

assign stat_pkts = pkts_reg;
assign stat_beats = beats_reg;
assign stat_dropped = dropped_reg;
assign stat_damaged = damaged_reg;
assign stat_cycles = cycles_reg;

always_ff @(posedge clk) begin
    if (run_reg) time_reg <= time_reg + 1;
    if (xfer) begin
        first_reg <= s_axis.tlast;
        drop_reg <= drop;
        run_reg <= 1'b1;
        cycles_reg <= time_reg + 1;
        beats_reg <= beats_reg + 1;
        if (first_reg) begin
            // the next packet gets new numbers
            lfsr_reg <= lfsr_next(lfsr_reg);
            pkts_reg <= pkts_reg + 1;
            dropped_reg <= dropped_reg + 32'(drop);
            damaged_reg <= damaged_reg + 32'(bad);
        end
    end
    if (rst || clear) begin
        pkts_reg <= '0;
        beats_reg <= '0;
        dropped_reg <= '0;
        damaged_reg <= '0;
        time_reg <= '0;
        cycles_reg <= '0;
        run_reg <= 1'b0;
    end
    if (rst) first_reg <= 1'b1;
end

// 32 steps of x^32 + x^22 + x^2 + x + 1
function automatic logic [31:0] lfsr_next(input logic [31:0] s);
    logic [31:0] x;
    x = s;
    for (int i = 0; i < 32; i++) x = {x[30:0], x[31] ^ x[21] ^ x[1] ^ x[0]};
    return x;
endfunction

endmodule

`resetall
