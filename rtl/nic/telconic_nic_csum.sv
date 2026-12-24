// SPDX-License-Identifier: CERN-OHL-S-2.0
/*
 * telconic: Internet checksum sum over a frame (passive, one beat per cycle)
 *
 * Adds up the 16-bit big-endian words from byte `start` to the end of the
 * frame in one's complement arithmetic (RFC 1071), without the final
 * inversion. An odd last byte is padded with zero. `start` must be stable
 * during the frame. The result follows the last beat by three cycles.
 */

`resetall
`timescale 1ns / 1ps
`default_nettype none

module telconic_nic_csum #(
    parameter int DATA_W = 128,
    parameter int START_W = 8,
    parameter int KEEP_W = DATA_W/8
)
(
    input  wire logic                clk,
    input  wire logic                rst,

    input  wire logic [START_W-1:0]  start,
    input  wire logic [DATA_W-1:0]   data,
    input  wire logic [KEEP_W-1:0]   keep,
    input  wire logic                last,
    input  wire logic                valid,

    output wire logic [15:0]         sum,
    output wire logic                sum_valid
);

localparam int WORDS = KEEP_W/2;
localparam int BEAT_SUM_W = 16+$clog2(WORDS+1);

if (KEEP_W < 2 || KEEP_W % 2 != 0)
    $fatal(0, "Error: data width must be a multiple of 16 (instance %m)");

if (BEAT_SUM_W > 30)
    $fatal(0, "Error: data width too large (instance %m)");

// bytes still to skip
logic               first_reg = 1'b1;
logic [START_W-1:0] skip_reg = '0;

wire [START_W-1:0] skip = first_reg ? start : skip_reg;

// words are taken at even frame offsets; for an odd start the result is byte
// swapped at the end, which is equivalent in one's complement arithmetic
logic [BEAT_SUM_W-1:0] beat_sum;

always_comb begin
    logic [KEEP_W-1:0] use_byte;
    for (int i = 0; i < KEEP_W; i++) begin
        use_byte[i] = keep[i] && 32'(skip) <= i;
    end
    beat_sum = '0;
    for (int w = 0; w < WORDS; w++) begin
        beat_sum = beat_sum + BEAT_SUM_W'({
            data[(2*w)*8 +: 8] & {8{use_byte[2*w]}},
            data[(2*w+1)*8 +: 8] & {8{use_byte[2*w+1]}}
        });
    end
end

// 1: beat sum
logic [BEAT_SUM_W-1:0] beat_sum_reg = '0;
logic                  beat_odd_reg = 1'b0;
logic                  beat_last_reg = 1'b0;
logic                  beat_valid_reg = 1'b0;

// 2: frame sum, carries folded back in with every beat
logic [31:0] acc_reg = '0;
logic        acc_start_reg = 1'b1;
logic        acc_odd_reg = 1'b0;
logic        acc_valid_reg = 1'b0;

// 3: result
logic [15:0] sum_reg = '0;
logic        sum_valid_reg = 1'b0;

assign sum = sum_reg;
assign sum_valid = sum_valid_reg;

logic [16:0] fold1;
logic [15:0] fold2;

always_comb begin
    fold1 = 17'(acc_reg[15:0]) + 17'(acc_reg[31:16]);
    fold2 = fold1[15:0] + 16'(fold1[16]);
end

always_ff @(posedge clk) begin
    if (valid) begin
        first_reg <= last;
        skip_reg <= 32'(skip) > KEEP_W ? START_W'(32'(skip) - KEEP_W) : '0;
    end

    beat_sum_reg <= beat_sum;
    beat_odd_reg <= start[0];
    beat_last_reg <= last;
    beat_valid_reg <= valid;

    if (beat_valid_reg) begin
        if (acc_start_reg) begin
            acc_reg <= 32'(beat_sum_reg);
        end else begin
            acc_reg <= 32'(acc_reg[15:0]) + 32'(acc_reg[31:16]) + 32'(beat_sum_reg);
        end
        acc_start_reg <= beat_last_reg;
        acc_odd_reg <= beat_odd_reg;
    end
    acc_valid_reg <= beat_valid_reg && beat_last_reg;

    sum_reg <= acc_odd_reg ? {fold2[7:0], fold2[15:8]} : fold2;
    sum_valid_reg <= acc_valid_reg;

    if (rst) begin
        first_reg <= 1'b1;
        beat_valid_reg <= 1'b0;
        acc_start_reg <= 1'b1;
        acc_valid_reg <= 1'b0;
        sum_valid_reg <= 1'b0;
    end
end

endmodule

`resetall
