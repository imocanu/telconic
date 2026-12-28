// SPDX-License-Identifier: CERN-OHL-S-2.0
/*
 * telconic: receive queues for incoming SENDs (clk)
 *
 * The RoCE core has no receive queue: it acknowledges every SEND and passes the
 * data on with address 0. This module adds the queues around it.
 *
 * In front of the core (s_axis_rx -> m_axis_rx, packets with a correct ICRC):
 *   - A SEND that starts a message needs a posted buffer. Without one the
 *     packet is dropped, so for the sender it is a lost packet, which it
 *     repeats after its timeout (there is no RNR NAK).
 *   - Requests that the core cannot handle are dropped: opcodes it does not
 *     know (they would stop it for good), QPs it does not have, SENDs without
 *     data.
 *   - Everything for a QP in the error state is dropped.
 *   A buffer is reserved when the packet is the next one the core expects, so
 *   the expected PSN of every QP is followed here. Repeated packets and packets
 *   after a gap reserve nothing; the core drops them.
 *
 * Behind the core (s_wr_req -> m_wr_req): a write request of a SEND gets the
 * address of its buffer. The last one also writes a completion with the length
 * of the message. A message longer than its buffer completes with an error, and
 * the packets that do not fit are discarded. Other requests pass unchanged.
 *
 * Buffers are used in the order they were posted. Writing a QP context empties
 * the receive queue of that QP. QPs 0 to 2**QP_W-1 have a queue.
 */

`resetall
`timescale 1ns / 1ps
`default_nettype none

module telconic_roce_rq #(
    // QPs with a receive queue: 2**QP_W
    parameter int QP_W = telconic_pkg::RQ_QP_W,
    // buffers per QP: 2**DEPTH_W
    parameter int DEPTH_W = telconic_pkg::RQ_DEPTH_W,
    // QPs of the core: 2**CORE_QP_W
    parameter int CORE_QP_W = telconic_pkg::CORE_QP_W,
    parameter int PMTU_BYTES = telconic_pkg::PMTU_BYTES
)
(
    input  wire logic               clk,
    input  wire logic               rst,

    // snooped
    input  telconic_pkg::qp_ctx_t   qp_ctx,
    input  wire logic               qp_ctx_valid,
    input  wire logic               qp_ctx_ready,
    // QPs in the error state
    input  wire logic [2**CORE_QP_W-1:0] qp_err,

    // buffers posted by software
    input  telconic_pkg::rq_wqe_t   s_rq,
    input  wire logic               s_rq_valid,
    output wire logic               s_rq_ready,

    telconic_axis_if.snk            s_axis_rx,
    telconic_axis_if.src            m_axis_rx,

    input  telconic_pkg::mem_req_t  s_wr_req,
    input  wire logic [4:0]         s_wr_req_opcode,
    input  wire logic               s_wr_req_valid,
    output wire logic               s_wr_req_ready,

    output telconic_pkg::mem_req_t  m_wr_req,
    output wire logic               m_wr_req_valid,
    input  wire logic               m_wr_req_ready,

    output telconic_pkg::cqe_t      m_cq,
    output wire logic               m_cq_valid,
    input  wire logic               m_cq_ready,

    output wire logic               stat_post_refused,  // queue full or QP without a queue
    output wire logic               stat_no_buf,        // SEND dropped, no buffer
    output wire logic               stat_unsupported,   // packet dropped, not supported
    output wire logic               stat_len_err        // message longer than its buffer
);

import telconic_pkg::*;

localparam int QPS = 2**QP_W;

localparam logic [4:0] RC_SEND_FIRST   = 5'h00;
localparam logic [4:0] RC_SEND_MIDDLE  = 5'h01;
localparam logic [4:0] RC_SEND_LAST    = 5'h02;
localparam logic [4:0] RC_SEND_ONLY    = 5'h04;
localparam logic [4:0] RC_READ_REQUEST = 5'h0C;

if (s_axis_rx.DATA_W != 512)
    $fatal(0, "Error: the data width must be 512 (instance %m)");

function automatic logic is_send(input logic [4:0] op);
    return op == RC_SEND_FIRST || op == RC_SEND_MIDDLE || op == RC_SEND_LAST || op == RC_SEND_ONLY;
endfunction

// ---------------------------------------------------------------------------
// Queues: posted by software, reserved in front of the core, freed behind it
// ---------------------------------------------------------------------------

logic [DEPTH_W:0] post_ptr_reg[QPS] = '{default: '0};
logic [DEPTH_W:0] resv_ptr_reg[QPS] = '{default: '0};
logic [DEPTH_W:0] free_ptr_reg[QPS] = '{default: '0};

(* ram_style = "block" *)
logic [95:0] buf_mem[2**(QP_W+DEPTH_W)];

wire            flush = qp_ctx_valid && qp_ctx_ready && qp_ctx.qp_num[23:QP_W] == 0;
wire [QP_W-1:0] flush_qp = qp_ctx.qp_num[QP_W-1:0];

// a buffer posted after the QP context must not be flushed by it
assign s_rq_ready = !qp_ctx_valid;

wire [QP_W-1:0]  post_qp = s_rq.qpn[QP_W-1:0];
wire [DEPTH_W:0] post_ptr = post_ptr_reg[post_qp];
wire             post_ok = s_rq.qpn[15:QP_W] == 0
        && (post_ptr ^ free_ptr_reg[post_qp]) != {1'b1, {DEPTH_W{1'b0}}};
wire             post = s_rq_valid && s_rq_ready && post_ok;

logic post_refused_reg = 1'b0;
assign stat_post_refused = post_refused_reg;

always_ff @(posedge clk) begin
    if (post) begin
        buf_mem[{post_qp, post_ptr[DEPTH_W-1:0]}] <= {s_rq.addr, s_rq.len};
    end
end

// ---------------------------------------------------------------------------
// In front of the core
// ---------------------------------------------------------------------------

typedef enum logic [1:0] {
    RX_HEAD,    // first beat: store the header fields
    RX_CHECK,
    RX_PASS,
    RX_DROP
} rx_state_t;

rx_state_t   rx_state_reg = RX_HEAD;

logic [7:0]  rx_op_reg = '0;
logic [23:0] rx_qpn_reg = '0;
logic [23:0] rx_psn_reg = '0;
logic [23:0] rx_epsn_reg = '0;
logic [23:0] rx_npkt_reg = '0;      // PSNs the request takes
logic        rx_empty_reg = 1'b0;
logic        rx_err_reg = 1'b0;       // QP in the error state

logic no_buf_reg = 1'b0;
logic unsupported_reg = 1'b0;

assign stat_no_buf = no_buf_reg;
assign stat_unsupported = unsupported_reg;

// next PSN the core expects
(* ram_style = "distributed" *)
logic [23:0] epsn_mem[QPS];

// IPv4 (20 bytes), UDP (8), BTH (12), RETH
function automatic logic [31:0] be32(input logic [31:0] v);
    return {v[7:0], v[15:8], v[23:16], v[31:24]};
endfunction

wire [7:0]  head_op   = s_axis_rx.tdata[28*8 +: 8];
wire [31:0] head_qpn  = be32(s_axis_rx.tdata[32*8 +: 32]);
wire [31:0] head_psn  = be32(s_axis_rx.tdata[36*8 +: 32]);
wire [31:0] head_len  = be32(s_axis_rx.tdata[52*8 +: 32]);
wire [15:0] head_ulen = {s_axis_rx.tdata[24*8 +: 8], s_axis_rx.tdata[25*8 +: 8]};

wire [QP_W-1:0] rx_qp = rx_qpn_reg[QP_W-1:0];
wire            rx_has_rq = rx_qpn_reg[23:QP_W] == 0;
wire            rx_send = is_send(rx_op_reg[4:0]);
wire            rx_start = rx_op_reg[4:0] == RC_SEND_FIRST || rx_op_reg[4:0] == RC_SEND_ONLY;
wire            rx_response = rx_op_reg[4:0] > RC_READ_REQUEST;

// SEND, WRITE (without immediate), READ request and response, ACK
logic rx_known;

always_comb begin
    case (rx_op_reg)
        8'h00, 8'h01, 8'h02, 8'h04,
        8'h06, 8'h07, 8'h08, 8'h0A,
        8'h0C, 8'h0D, 8'h0E, 8'h0F, 8'h10, 8'h11: rx_known = 1'b1;
        default: rx_known = 1'b0;
    endcase
end

wire rx_bad = !rx_known || rx_qpn_reg[23:CORE_QP_W] != 0
        || (rx_send && (rx_empty_reg || !rx_has_rq));
wire rx_next = !rx_response && rx_has_rq && rx_psn_reg == rx_epsn_reg;
wire rx_no_buf = rx_start && rx_next && resv_ptr_reg[rx_qp] == post_ptr_reg[rx_qp];
wire rx_accept = rx_state_reg == RX_CHECK && !rx_bad && !rx_err_reg && !rx_no_buf;

assign m_axis_rx.tdata  = s_axis_rx.tdata;
assign m_axis_rx.tkeep  = s_axis_rx.tkeep;
assign m_axis_rx.tstrb  = s_axis_rx.tkeep;
assign m_axis_rx.tid    = '0;
assign m_axis_rx.tdest  = '0;
assign m_axis_rx.tuser  = '0;
assign m_axis_rx.tlast  = s_axis_rx.tlast;
assign m_axis_rx.tvalid = s_axis_rx.tvalid && rx_state_reg == RX_PASS;
assign s_axis_rx.tready = rx_state_reg == RX_DROP || (rx_state_reg == RX_PASS && m_axis_rx.tready);

always_ff @(posedge clk) begin
    no_buf_reg <= 1'b0;
    unsupported_reg <= 1'b0;

    case (rx_state_reg)
        RX_HEAD: begin
            rx_op_reg <= head_op;
            rx_qpn_reg <= head_qpn[23:0];
            rx_psn_reg <= head_psn[23:0];
            rx_epsn_reg <= epsn_mem[head_qpn[QP_W-1:0]];
            rx_npkt_reg <= head_op[4:0] == RC_READ_REQUEST
                    ? 24'((33'(head_len) + 33'(PMTU_BYTES-1)) / PMTU_BYTES) : 24'd1;
            // UDP header, BTH and ICRC only
            rx_empty_reg <= head_ulen <= 16'd24;
            rx_err_reg <= qp_err[head_qpn[CORE_QP_W-1:0]];
            if (s_axis_rx.tvalid) begin
                rx_state_reg <= RX_CHECK;
            end
        end
        RX_CHECK: begin
            rx_state_reg <= rx_accept ? RX_PASS : RX_DROP;
            unsupported_reg <= rx_bad;
            no_buf_reg <= !rx_bad && !rx_err_reg && rx_no_buf;
        end
        default: begin
            if (s_axis_rx.tvalid && s_axis_rx.tready && s_axis_rx.tlast) begin
                rx_state_reg <= RX_HEAD;
            end
        end
    endcase

    if (rst) begin
        rx_state_reg <= RX_HEAD;
    end
end

always_ff @(posedge clk) begin
    if (flush) begin
        epsn_mem[flush_qp] <= qp_ctx.local_psn;
    end else if (rx_accept && rx_next) begin
        epsn_mem[rx_qp] <= rx_psn_reg + rx_npkt_reg;
    end
end

// ---------------------------------------------------------------------------
// Behind the core
// ---------------------------------------------------------------------------

typedef enum logic [2:0] {
    WR_IDLE,
    WR_READ,    // read the buffer and the state of the QP
    WR_CALC,
    WR_ADDR,
    WR_OUT
} wr_state_t;

wr_state_t   wr_state_reg = WR_IDLE;

mem_req_t    wr_req_reg = '0;
logic [4:0]  wr_op_reg = '0;
logic [95:0] wr_buf_reg = '0;
logic        wr_have_reg = 1'b0;
logic [31:0] wr_off_reg = '0;       // bytes of the message before this packet
logic        wr_open_reg = 1'b0;    // a message is being received
logic        wr_err_reg = 1'b0;     // the message does not fit
logic [31:0] wr_end_reg = '0;
logic        wr_cq_reg = 1'b0;      // this request ends a message
logic        len_err_reg = 1'b0;

assign stat_len_err = len_err_reg;

// state of a message between its packets
logic [QPS-1:0] open_reg = '0;
(* ram_style = "distributed" *)
logic [32:0] msg_mem[QPS];          // error, length so far

wire [QP_W-1:0] wr_qp = wr_req_reg.qpn[QP_W-1:0];
wire            wr_start = wr_op_reg == RC_SEND_FIRST || wr_op_reg == RC_SEND_ONLY;
wire            wr_last = wr_op_reg == RC_SEND_LAST || wr_op_reg == RC_SEND_ONLY;

wire cq_fifo_s_ready;
wire wr_out = wr_state_reg == WR_OUT && (!wr_cq_reg || cq_fifo_s_ready);
wire wr_fire = wr_out && m_wr_req_ready;

assign s_wr_req_ready = wr_state_reg == WR_IDLE;
assign m_wr_req = wr_req_reg;
assign m_wr_req_valid = wr_out;

always_ff @(posedge clk) begin
    len_err_reg <= 1'b0;

    // block RAM read
    wr_buf_reg <= buf_mem[{wr_qp, free_ptr_reg[wr_qp][DEPTH_W-1:0]}];

    case (wr_state_reg)
        WR_IDLE: begin
            wr_req_reg <= s_wr_req;
            wr_op_reg <= s_wr_req_opcode;
            wr_cq_reg <= 1'b0;
            if (s_wr_req_valid) begin
                wr_state_reg <= is_send(s_wr_req_opcode) ? WR_READ : WR_OUT;
            end
        end
        WR_READ: begin
            wr_have_reg <= free_ptr_reg[wr_qp] != post_ptr_reg[wr_qp] && wr_req_reg.qpn[15:QP_W] == 0;
            wr_open_reg <= wr_start || open_reg[wr_qp];
            {wr_err_reg, wr_off_reg} <= wr_start ? 33'd0 : msg_mem[wr_qp];
            wr_state_reg <= WR_CALC;
        end
        WR_CALC: begin
            wr_end_reg <= wr_off_reg + wr_req_reg.len;
            wr_req_reg.addr <= wr_buf_reg[95:32] + 64'(wr_off_reg);
            wr_state_reg <= WR_ADDR;
        end
        WR_ADDR: begin
            // the check in front of the core makes sure that there is a buffer
            wr_err_reg <= wr_err_reg || wr_end_reg > wr_buf_reg[31:0];
            wr_req_reg.dma <= 1'b1;
            wr_req_reg.no_buf <= !wr_have_reg || !wr_open_reg || wr_err_reg || wr_end_reg > wr_buf_reg[31:0];
            wr_cq_reg <= wr_last && wr_have_reg && wr_open_reg;
            wr_state_reg <= WR_OUT;
        end
        default: begin
            if (wr_fire) begin
                len_err_reg <= wr_cq_reg && wr_err_reg;
                wr_state_reg <= WR_IDLE;
            end
        end
    endcase

    if (rst) begin
        wr_state_reg <= WR_IDLE;
    end
end

always_ff @(posedge clk) begin
    if (wr_fire && is_send(wr_op_reg)) begin
        msg_mem[wr_qp] <= {wr_err_reg, wr_end_reg};
    end
end

always_ff @(posedge clk) begin
    post_refused_reg <= s_rq_valid && s_rq_ready && !post_ok;

    if (post) begin
        post_ptr_reg[post_qp] <= post_ptr + 1;
    end
    if (rx_accept && rx_start && rx_next) begin
        resv_ptr_reg[rx_qp] <= resv_ptr_reg[rx_qp] + 1;
    end
    if (wr_fire && is_send(wr_op_reg) && wr_have_reg) begin
        open_reg[wr_qp] <= wr_open_reg && !wr_last;
        if (wr_cq_reg) begin
            free_ptr_reg[wr_qp] <= free_ptr_reg[wr_qp] + 1;
        end
    end

    if (flush) begin
        post_ptr_reg[flush_qp] <= '0;
        resv_ptr_reg[flush_qp] <= '0;
        free_ptr_reg[flush_qp] <= '0;
        open_reg[flush_qp] <= 1'b0;
    end

    if (rst) begin
        post_ptr_reg <= '{default: '0};
        resv_ptr_reg <= '{default: '0};
        free_ptr_reg <= '{default: '0};
        open_reg <= '0;
    end
end

// ---------------------------------------------------------------------------
// Completions. One is written together with the last request of its message, so
// telconic_cq_fence holds it until the data is in host memory.
// ---------------------------------------------------------------------------

cqe_t cqe;

always_comb begin
    cqe = '0;
    cqe.len = wr_end_reg;
    cqe.opcode = wr_op_reg;
    cqe.qpn = wr_req_reg.qpn;
    cqe.error = wr_err_reg;
    cqe.status = wr_err_reg ? CQE_ST_LEN : CQE_ST_OK;
    cqe.recv = 1'b1;
    cqe.last = 1'b1;
end

wire [$bits(cqe_t)-1:0] cq_fifo_m_data;

telconic_sync_fifo #(
    .WIDTH($bits(cqe_t)),
    .DEPTH(16)
)
cq_fifo_inst (
    .clk(clk),
    .rst(rst),
    .s_data(cqe),
    .s_valid(wr_fire && wr_cq_reg),
    .s_ready(cq_fifo_s_ready),
    .m_data(cq_fifo_m_data),
    .m_valid(m_cq_valid),
    .m_ready(m_cq_ready),
    .count()
);

assign m_cq = cqe_t'(cq_fifo_m_data);

endmodule

`resetall
