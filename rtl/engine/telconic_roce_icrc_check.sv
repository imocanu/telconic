// SPDX-License-Identifier: CERN-OHL-S-2.0
/*
 * telconic: drop received RoCEv2 packets with a wrong ICRC (clk)
 *
 * The RoCE core does not check the ICRC. A packet is stored here until its
 * last byte was checked; a wrong one is dropped and counted, and the sender
 * repeats it like a lost packet. IPv4 without options or IPv6 without extension
 * headers; anything else fails the check. Packets longer than MAX_BEATS are
 * dropped as well.
 *
 * The shortest IPv4 packet, a SEND without data, is shorter than an Ethernet frame
 * may be. The bytes added to the frame are removed here.
 *
 * The core takes no packets while it cannot send. When it took nothing for
 * 2**STALL_W cycles, received packets are dropped until the ones stored here are
 * gone. Without this, two hosts on a network that keeps all packets (PFC) could wait
 * for each other for good.
 *
 * 16 bytes are checked per cycle (32 Gbit/s at 250 MHz), the last 0 to 12 bytes
 * of a packet 4 at a time.
 */

`resetall
`timescale 1ns / 1ps
`default_nettype none

module telconic_roce_icrc_check #(
    // RAM size; must hold more than MAX_BEATS
    parameter int ADDR_W = 8,
    // PMTU and headers
    parameter int MAX_BEATS = telconic_pkg::PMTU_BYTES/64 + 2,
    // 33 us at 250 MHz; must be shorter than the timeout for a repeated packet
    parameter int STALL_W = 13
)
(
    input  wire logic           clk,
    input  wire logic           rst,

    telconic_axis_if.snk        s_axis,
    telconic_axis_if.src        m_axis,

    output wire logic [31:0]    drop_cnt,
    output wire logic           stat_stall_drop
);

localparam int DATA_W = s_axis.DATA_W;
localparam int KEEP_W = DATA_W/8;
localparam int WORDS = DATA_W/32;

if (DATA_W != 512)
    $fatal(0, "Error: the data width must be 512 (instance %m)");

if (MAX_BEATS >= 2**ADDR_W)
    $fatal(0, "Error: the RAM does not hold the longest packet (instance %m)");

import telconic_icrc_pkg::*;

// ---------------------------------------------------------------------------
// Check
// ---------------------------------------------------------------------------

logic [DATA_W-1:0]  sh_data_reg = '0;
logic [4:0]         sh_cnt_reg = '0;    // words left
logic               first_reg = 1'b1;   // the next beat starts a packet
logic               last_reg = 1'b0;    // the last beat is being checked
logic               eval_reg = 1'b0;
logic               bad_reg = 1'b0;
logic [31:0]        crc_reg = ICRC_SEED;
logic [31:0]        drop_cnt_reg = '0;
logic               skip_reg = 1'b0;    // the rest of this packet is dropped
logic               stat_stall_drop_reg = 1'b0;

logic [STALL_W-1:0] stall_cnt_reg = '0;
logic               stalled_reg = 1'b0;

logic [ADDR_W:0]    wr_ptr_reg = '0;
logic [ADDR_W:0]    commit_ptr_reg = '0;
logic [ADDR_W:0]    rd_ptr_reg = '0;

wire full = (wr_ptr_reg ^ rd_ptr_reg) == {1'b1, {ADDR_W{1'b0}}};
wire skip = stalled_reg || (skip_reg && !first_reg);
wire too_long = (ADDR_W+1)'(wr_ptr_reg - commit_ptr_reg) == (ADDR_W+1)'(MAX_BEATS);

// a full beat takes four cycles, so the next one can load in the fourth
assign s_axis.tready = !last_reg && !eval_reg && (sh_cnt_reg == 0 || sh_cnt_reg == 4) && (!full || too_long || skip);

wire accept = s_axis.tvalid && s_axis.tready;

// IPv4, UDP, BTH and ICRC: 44 bytes, 46 with the padding. The others are longer, and
// so is IPv6, which has the flow label in the place of the length.
wire in_padded = first_reg && s_axis.tlast && s_axis.tdata[7:4] == 4'd4 && s_axis.tdata[2*8 +: 16] == {8'd44, 8'd0};
wire [KEEP_W-1:0] in_keep = in_padded ? s_axis.tkeep & KEEP_W'({44{1'b1}}) : s_axis.tkeep;

logic [4:0] in_words;
logic       in_keep_bad;

always_comb begin
    in_words = '0;
    in_keep_bad = 1'b0;
    for (int i = 0; i < WORDS; i++) begin
        in_words = in_words + 5'(in_keep[i*4]);
        in_keep_bad = in_keep_bad || (in_keep[i*4 +: 4] != {4{in_keep[i*4]}});
    end
end

assign drop_cnt = drop_cnt_reg;
assign stat_stall_drop = stat_stall_drop_reg;

always_ff @(posedge clk) begin
    eval_reg <= 1'b0;
    stat_stall_drop_reg <= 1'b0;

    if (sh_cnt_reg >= 4) begin
        crc_reg <= icrc_128(crc_reg, sh_data_reg[127:0]);
        sh_data_reg <= sh_data_reg >> 128;
        sh_cnt_reg <= sh_cnt_reg - 4;
    end else if (sh_cnt_reg != 0) begin
        crc_reg <= icrc_32(crc_reg, sh_data_reg[31:0]);
        sh_data_reg <= sh_data_reg >> 32;
        sh_cnt_reg <= sh_cnt_reg - 1;
    end else if (last_reg) begin
        last_reg <= 1'b0;
        eval_reg <= 1'b1;
        bad_reg <= bad_reg || crc_reg != ICRC_GOOD;
    end

    if (accept) begin
        sh_data_reg <= s_axis.tdata | (first_reg ? icrc_mask(s_axis.tdata) : '0);
        sh_cnt_reg <= in_words;
        last_reg <= s_axis.tlast;
        first_reg <= s_axis.tlast;
        bad_reg <= (bad_reg && !first_reg) || in_keep_bad || too_long;
        skip_reg <= skip;
        if (first_reg) begin
            crc_reg <= ICRC_SEED;
        end
        if (!too_long && !skip) begin
            wr_ptr_reg <= wr_ptr_reg + 1;
        end
    end

    if (eval_reg) begin
        if (skip_reg) begin
            wr_ptr_reg <= commit_ptr_reg;
            stat_stall_drop_reg <= 1'b1;
        end else if (bad_reg) begin
            wr_ptr_reg <= commit_ptr_reg;
            drop_cnt_reg <= drop_cnt_reg + 1;
        end else begin
            commit_ptr_reg <= wr_ptr_reg;
        end
    end

    if (rst) begin
        sh_cnt_reg <= '0;
        first_reg <= 1'b1;
        last_reg <= 1'b0;
        eval_reg <= 1'b0;
        wr_ptr_reg <= '0;
        commit_ptr_reg <= '0;
        drop_cnt_reg <= '0;
        skip_reg <= 1'b0;
        stat_stall_drop_reg <= 1'b0;
    end
end

// ---------------------------------------------------------------------------
// Packet buffer
// ---------------------------------------------------------------------------

(* ram_style = "block" *)
logic [DATA_W+KEEP_W:0] mem[2**ADDR_W];

logic [DATA_W+KEEP_W:0] out_reg = '0;
logic                   out_valid_reg = 1'b0;

always_ff @(posedge clk) begin
    if (accept && !too_long && !skip) begin
        mem[wr_ptr_reg[ADDR_W-1:0]] <= {s_axis.tlast, in_keep, s_axis.tdata};
    end
end

always_ff @(posedge clk) begin
    if (!out_valid_reg || m_axis.tready) begin
        out_reg <= mem[rd_ptr_reg[ADDR_W-1:0]];
        out_valid_reg <= rd_ptr_reg != commit_ptr_reg;
        if (rd_ptr_reg != commit_ptr_reg) begin
            rd_ptr_reg <= rd_ptr_reg + 1;
        end
    end

    if (rst) begin
        out_valid_reg <= 1'b0;
        rd_ptr_reg <= '0;
    end
end

// ---------------------------------------------------------------------------
// The core takes nothing
// ---------------------------------------------------------------------------

always_ff @(posedge clk) begin
    if (!out_valid_reg || m_axis.tready) begin
        stall_cnt_reg <= '0;
    end else if (!(&stall_cnt_reg)) begin
        stall_cnt_reg <= stall_cnt_reg + 1;
    end

    if (&stall_cnt_reg) begin
        stalled_reg <= 1'b1;
    end else if (!out_valid_reg && rd_ptr_reg == commit_ptr_reg) begin
        stalled_reg <= 1'b0;
    end

    if (rst) begin
        stall_cnt_reg <= '0;
        stalled_reg <= 1'b0;
    end
end

assign {m_axis.tlast, m_axis.tkeep, m_axis.tdata} = out_reg;
assign m_axis.tstrb  = m_axis.tkeep;
assign m_axis.tid    = '0;
assign m_axis.tdest  = '0;
assign m_axis.tuser  = '0;
assign m_axis.tvalid = out_valid_reg;

endmodule

`resetall
