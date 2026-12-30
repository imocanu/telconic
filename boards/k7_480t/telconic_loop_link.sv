// SPDX-License-Identifier: CERN-OHL-S-2.0
/*
 * telconic: one direction of the link in the loop test
 *
 * Carries IP packets from one RDMA block to the other. Each packet is dropped or damaged
 * (one bit of its first beat) by chance: probability drop_p / 65536 and bad_p / 65536.
 * Short packets are made longer, as the Ethernet MAC does it.
 *
 * In the same way (hold_p, dup_p, mark_p):
 *   - a packet is held back and sent later, so others overtake it
 *   - a packet is sent, and a copy of it later
 *   - a packet is marked like in a congested switch (ECN = CE); CNPs are not
 * Packets to send later wait in a second FIFO. The first one there leaves after a random
 * time of up to 2**delay_log2 - 1 cycles, between two other packets. While that FIFO has
 * no room for a whole packet, nothing is held back or copied.
 *
 * When the receiver is slow and the link is full, the sender waits (like Ethernet with
 * flow control), or with drop_full = 1 the packet is lost (like Ethernet without it, where
 * the receive FIFO of telconic_net_shim drops it).
 */

`resetall
`timescale 1ns / 1ps
`default_nettype none

module telconic_loop_link #(
    parameter logic [31:0] LFSR_INIT = 32'h1,
    // beats the link holds
    parameter int DEPTH = 512
)
(
    input  wire logic         clk,
    input  wire logic         rst,

    telconic_axis_if.snk      s_axis,
    telconic_axis_if.src      m_axis,

    input  wire logic [15:0]  drop_p,
    input  wire logic [15:0]  bad_p,
    input  wire logic [15:0]  hold_p,
    input  wire logic [15:0]  dup_p,
    input  wire logic [15:0]  mark_p,
    input  wire logic [3:0]   delay_log2,
    input  wire logic         drop_full,

    input  wire logic         clear,
    output wire logic [31:0]  stat_pkts,
    output wire logic [31:0]  stat_beats,
    output wire logic [31:0]  stat_dropped,
    output wire logic [31:0]  stat_damaged,
    // cycles from the first beat after clear to the last one
    output wire logic [31:0]  stat_cycles,
    output wire logic [31:0]  stat_held,
    output wire logic [31:0]  stat_copied,
    output wire logic [31:0]  stat_marked,
    output wire logic [31:0]  stat_full
);

// the longest packet: 4096 bytes and all headers
localparam int MAX_BEATS = 68;

logic [31:0] lfsr_reg = LFSR_INIT;
logic        first_reg = 1'b1;
logic        drop_reg = 1'b0;
// more random numbers; the others stay the same for a given LFSR_INIT
logic [31:0] lfsr2_reg = ~LFSR_INIT;
logic [31:0] lfsr3_reg = {LFSR_INIT[15:0], ~LFSR_INIT[31:16]};
logic        hold_reg = 1'b0;
logic        dup_reg = 1'b0;

wire [$clog2(DEPTH):0] late_count;
wire room = late_count <= ($clog2(DEPTH)+1)'(DEPTH - MAX_BEATS);

wire [$clog2(DEPTH):0] fifo_count;
wire by_chance = lfsr_reg[15:0] < drop_p;
wire full = drop_full && fifo_count > ($clog2(DEPTH)+1)'(DEPTH - MAX_BEATS);
wire drop = first_reg ? by_chance || full : drop_reg;
wire bad = first_reg && !drop && lfsr_reg[31:16] < bad_p;
wire [63:0] keep = s_axis.tkeep | (first_reg ? 64'h3FFF_FFFF_FFFF : 64'h0);
wire hold = first_reg ? !drop && room && lfsr2_reg[15:0] < hold_p : hold_reg;
wire dup = first_reg ? !drop && !hold && room && lfsr2_reg[31:16] < dup_p : dup_reg;
wire v6 = s_axis.tdata[7:4] == 4'd6;
wire cnp = (v6 ? s_axis.tdata[48*8 +: 8] : s_axis.tdata[28*8 +: 8]) == telconic_pkg::BTH_OP_CNP;
wire mark = first_reg && !drop && !cnp && lfsr3_reg[15:0] < mark_p;
wire xfer = s_axis.tvalid && s_axis.tready;

// ECN: the lowest bits of TOS or traffic class. The damaged bit is one of the BTH, not one
// that the ICRC leaves out.
wire [576:0] in_data = {s_axis.tlast, keep,
    (s_axis.tdata ^ (512'(bad) << 270)) | (mark ? 512'd3 << (v6 ? 12 : 8) : 512'd0)};

wire         fifo_ready;
wire [576:0] fifo_data;
wire         fifo_valid;
wire         late;              // the output comes from late_fifo_inst

assign s_axis.tready = fifo_ready || drop || hold;

telconic_sync_fifo #(
    .WIDTH(577),
    .DEPTH(DEPTH),
    .RAM_STYLE("block")
)
fifo_inst (
    .clk(clk),
    .rst(rst),
    .s_data(in_data),
    .s_valid(s_axis.tvalid && !drop && !hold),
    .s_ready(fifo_ready),
    .m_data(fifo_data),
    .m_valid(fifo_valid),
    .m_ready(m_axis.tready && !late),
    .count(fifo_count)
);

// packets to send later. There is room for the whole packet, so this one never waits.
wire [576:0] late_data;
wire         late_valid;

telconic_sync_fifo #(
    .WIDTH(577),
    .DEPTH(DEPTH),
    .RAM_STYLE("block")
)
late_fifo_inst (
    .clk(clk),
    .rst(rst),
    .s_data(in_data),
    .s_valid(xfer && (hold || dup)),
    .s_ready(),
    .m_data(late_data),
    .m_valid(late_valid),
    .m_ready(m_axis.tready && late),
    .count(late_count)
);

// The source changes only between packets, and not while a beat waits to be taken. A packet
// leaves late_fifo_inst when all of it is there: the rest of a copy comes only as long as
// the other FIFO has room, and that one waits for the end of the copy.
logic [$clog2(DEPTH):0] late_pkts_reg = '0;
wire late_in = xfer && (hold || dup) && s_axis.tlast;
wire late_out = late && m_axis.tvalid && m_axis.tready && m_axis.tlast;

logic        busy_reg = 1'b0;
logic        late_reg = 1'b0;
logic        armed_reg = 1'b0;
logic [15:0] delay_reg = '0;

assign late = busy_reg ? late_reg : late_valid && armed_reg && delay_reg == 0;
wire [576:0] out_data = late ? late_data : fifo_data;

always_ff @(posedge clk) begin
    if (delay_reg != 0) delay_reg <= delay_reg - 1;
    late_pkts_reg <= late_pkts_reg + ($clog2(DEPTH)+1)'(late_in) - ($clog2(DEPTH)+1)'(late_out);
    if (late_valid && late_pkts_reg != 0 && !armed_reg) begin
        armed_reg <= 1'b1;
        delay_reg <= lfsr3_reg[31:16] & ((16'd1 << delay_log2) - 16'd1);
    end
    if (m_axis.tvalid) begin
        busy_reg <= !(m_axis.tready && m_axis.tlast);
        late_reg <= late;
        if (late_out) armed_reg <= 1'b0;
    end
    if (rst) begin
        busy_reg <= 1'b0;
        armed_reg <= 1'b0;
        late_pkts_reg <= '0;
        delay_reg <= '0;
    end
end

assign m_axis.tdata  = out_data[0 +: 512];
assign m_axis.tkeep  = out_data[512 +: 64];
assign m_axis.tstrb  = out_data[512 +: 64];
assign m_axis.tlast  = out_data[576];
assign m_axis.tvalid = late ? late_valid : fifo_valid;
assign m_axis.tid    = '0;
assign m_axis.tdest  = '0;
assign m_axis.tuser  = '0;

logic [31:0] pkts_reg = '0, beats_reg = '0, dropped_reg = '0, damaged_reg = '0;
logic [31:0] time_reg = '0, cycles_reg = '0;
logic [31:0] held_reg = '0, copied_reg = '0, marked_reg = '0, full_reg = '0;
logic        run_reg = 1'b0;

assign stat_pkts = pkts_reg;
assign stat_beats = beats_reg;
assign stat_dropped = dropped_reg;
assign stat_damaged = damaged_reg;
assign stat_cycles = cycles_reg;
assign stat_held = held_reg;
assign stat_copied = copied_reg;
assign stat_marked = marked_reg;
assign stat_full = full_reg;

always_ff @(posedge clk) begin
    if (run_reg) time_reg <= time_reg + 1;
    if (xfer) begin
        first_reg <= s_axis.tlast;
        drop_reg <= drop;
        hold_reg <= hold;
        dup_reg <= dup;
        run_reg <= 1'b1;
        cycles_reg <= time_reg + 1;
        beats_reg <= beats_reg + 1;
        if (first_reg) begin
            // the next packet gets new numbers
            lfsr_reg <= lfsr_next(lfsr_reg);
            lfsr2_reg <= lfsr_next(lfsr2_reg);
            lfsr3_reg <= lfsr_next(lfsr3_reg);
            pkts_reg <= pkts_reg + 1;
            dropped_reg <= dropped_reg + 32'(by_chance);
            full_reg <= full_reg + 32'(full && !by_chance);
            damaged_reg <= damaged_reg + 32'(bad);
            held_reg <= held_reg + 32'(hold);
            copied_reg <= copied_reg + 32'(dup);
            marked_reg <= marked_reg + 32'(mark);
        end
    end
    if (rst || clear) begin
        pkts_reg <= '0;
        beats_reg <= '0;
        dropped_reg <= '0;
        damaged_reg <= '0;
        held_reg <= '0;
        copied_reg <= '0;
        marked_reg <= '0;
        full_reg <= '0;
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
