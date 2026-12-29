// SPDX-License-Identifier: CERN-OHL-S-2.0
/*
 * telconic: split work requests into RoCE packets (clk)
 *
 * The RoCE stack takes one request per packet, with the opcode that goes on
 * the wire. This module cuts a work request accordingly:
 *   WRITE  RC_RDMA_WRITE_ONLY, or FIRST / MIDDLE.. / LAST of PMTU_BYTES each
 *   SEND   RC_SEND_ONLY, or FIRST / MIDDLE.. / LAST
 *   READ   RC_RDMA_READ_REQUEST, at most READ_BYTES each (the responder
 *          splits the response into packets)
 * The last packet of a WRITE or SEND with immediate has an opcode of its own; the
 * core adds the immediate value to it. A request without data is one packet.
 * Only the last packet keeps the signal flag, so a request completes once.
 *
 * Requests the stack cannot execute (an unknown opcode) never
 * reach it: a signaled one leaves on m_err instead.
 */

`resetall
`timescale 1ns / 1ps
`default_nettype none

module telconic_roce_req_split #(
    parameter int PMTU_BYTES = telconic_pkg::PMTU_BYTES,
    parameter int READ_BYTES = 32768
)
(
    input  wire logic               clk,
    input  wire logic               rst,

    input  telconic_pkg::sq_wqe_t   s_sq,       // opcode: SQ_OP_*
    input  wire logic               s_sq_valid,
    output wire logic               s_sq_ready,

    output telconic_pkg::sq_wqe_t   m_sq,       // opcode: BTH opcode
    output wire logic               m_sq_valid,
    input  wire logic               m_sq_ready,

    output telconic_pkg::cqe_t      m_err,
    output wire logic               m_err_valid,
    input  wire logic               m_err_ready
);

import telconic_pkg::*;

localparam logic [4:0] RC_SEND_FIRST   = 5'h00;
localparam logic [4:0] RC_SEND_MIDDLE  = 5'h01;
localparam logic [4:0] RC_SEND_LAST    = 5'h02;
localparam logic [4:0] RC_SEND_LAST_IMM  = 5'h03;
localparam logic [4:0] RC_SEND_ONLY    = 5'h04;
localparam logic [4:0] RC_SEND_ONLY_IMM  = 5'h05;
localparam logic [4:0] RC_WRITE_FIRST  = 5'h06;
localparam logic [4:0] RC_WRITE_MIDDLE = 5'h07;
localparam logic [4:0] RC_WRITE_LAST   = 5'h08;
localparam logic [4:0] RC_WRITE_LAST_IMM = 5'h09;
localparam logic [4:0] RC_WRITE_ONLY   = 5'h0A;
localparam logic [4:0] RC_WRITE_ONLY_IMM = 5'h0B;
localparam logic [4:0] RC_READ_REQUEST = 5'h0C;

sq_wqe_t req_reg = '0;          // addresses and length of what is left
logic    busy_reg = 1'b0;
logic    first_reg = 1'b0;
logic    err_reg = 1'b0;

wire s_ok = s_sq.opcode == SQ_OP_READ
        || s_sq.opcode == SQ_OP_WRITE || s_sq.opcode == SQ_OP_SEND
        || s_sq.opcode == SQ_OP_WRITE_IMM || s_sq.opcode == SQ_OP_SEND_IMM;

wire        is_read = req_reg.opcode == SQ_OP_READ;
wire        is_send = req_reg.opcode == SQ_OP_SEND || req_reg.opcode == SQ_OP_SEND_IMM;
wire        is_imm = req_reg.opcode == SQ_OP_WRITE_IMM || req_reg.opcode == SQ_OP_SEND_IMM;
wire [31:0] max_len = is_read ? 32'(READ_BYTES) : 32'(PMTU_BYTES);
wire        last = req_reg.len <= max_len;

always_comb begin
    m_sq = req_reg;
    m_sq.len = last ? req_reg.len : max_len;
    m_sq.signal = req_reg.signal && last;
    if (is_read) begin
        m_sq.opcode = RC_READ_REQUEST;
    end else begin
        case ({first_reg, last})
            2'b11:   m_sq.opcode = is_imm ? (is_send ? RC_SEND_ONLY_IMM : RC_WRITE_ONLY_IMM)
                    : (is_send ? RC_SEND_ONLY : RC_WRITE_ONLY);
            2'b10:   m_sq.opcode = is_send ? RC_SEND_FIRST  : RC_WRITE_FIRST;
            2'b00:   m_sq.opcode = is_send ? RC_SEND_MIDDLE : RC_WRITE_MIDDLE;
            default: m_sq.opcode = is_imm ? (is_send ? RC_SEND_LAST_IMM : RC_WRITE_LAST_IMM)
                    : (is_send ? RC_SEND_LAST : RC_WRITE_LAST);
        endcase
    end
end

always_comb begin
    m_err = '0;
    m_err.opcode = req_reg.opcode;
    m_err.qpn = req_reg.qpn;
    m_err.error = 1'b1;
    m_err.status = CQE_ST_INVALID;
    m_err.last = 1'b1;
end

assign s_sq_ready  = !busy_reg && !err_reg;
assign m_sq_valid  = busy_reg;
assign m_err_valid = err_reg;

always_ff @(posedge clk) begin
    if (s_sq_valid && s_sq_ready) begin
        req_reg <= s_sq;
        first_reg <= 1'b1;
        busy_reg <= s_ok;
        err_reg <= !s_ok && s_sq.signal;
    end

    if (m_sq_valid && m_sq_ready) begin
        req_reg.local_addr <= req_reg.local_addr + 64'(max_len);
        req_reg.remote_addr <= req_reg.remote_addr + 64'(max_len);
        req_reg.len <= req_reg.len - max_len;
        first_reg <= 1'b0;
        busy_reg <= !last;
    end

    if (m_err_valid && m_err_ready) begin
        err_reg <= 1'b0;
    end

    if (rst) begin
        busy_reg <= 1'b0;
        err_reg <= 1'b0;
    end
end

endmodule

`resetall
