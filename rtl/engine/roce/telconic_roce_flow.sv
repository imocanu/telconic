// SPDX-License-Identifier: MIT
// telconic: derived from Coyote/hw/hdl/network/rdma/rdma_flow.sv (renamed). Original notices kept below.
// Changed: the pointers are registered behind the table (one cycle more per
// request and ACK) to shorten the paths. A reset clears the table.
/**
 * This file is part of the Coyote <https://github.com/fpgasystems/Coyote>
 *
 * MIT Licence
 * Copyright (c) 2025-2026, Systems Group, ETH Zurich
 * All rights reserved.
 *
 * Permission is hereby granted, free of charge, to any person obtaining a copy
 * of this software and associated documentation files (the "Software"), to deal
 * in the Software without restriction, including without limitation the rights
 * to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
 * copies of the Software, and to permit persons to whom the Software is
 * furnished to do so, subject to the following conditions:

 * The above copyright notice and this permission notice shall be included in all
 * copies or substantial portions of the Software.

 * THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
 * IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
 * FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
 * AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
 * LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
 * OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
 * SOFTWARE.
 */

import telconic_roce_pkg::*;

/*
 * telconic: this module also keeps the error state of the QPs.
 *
 * The core reports a QP that failed (s_ack.ctl) and then every request that it
 * drops, as an ACK with s_ack.err. From then on requests for the QP are refused
 * here: they are taken from s_req without going to the core (req_refused in that
 * cycle). This starts once the QP has nothing in the core any more, so all
 * completions of a QP stay in order. Every request that is signaled gives one
 * completion; its status is in m_ack.rsrvd: the reason for the first one after a
 * failure, CQE_ST_FLUSH for the others.
 *
 * Writing the QP context (s_ctx_start) ends the error state. Until the core
 * confirms it (ctx_busy), requests for this QP wait here.
 */
module telconic_roce_flow (
    telconic_roce_metaintf.s                  s_req,
    telconic_roce_metaintf.m                  m_req,

    telconic_roce_metaintf.s                  s_ack,
    telconic_roce_metaintf.m                  m_ack,

    input  logic                s_ctx_start,
    input  logic [7:0]          s_ctx_qpn,
    output logic                ctx_busy,
    output logic [255:0]        qp_err,
    output logic                qp_failed,      // pulse
    output logic                req_refused,

    input  logic                aclk,
    input  logic                aresetn
);

localparam integer RDMA_N_OST = RDMA_N_WR_OUTSTANDING;
localparam integer RDMA_OST_BITS = $clog2(RDMA_N_OST);
localparam integer QP_BITS = 8;
localparam logic [2:0] ST_FLUSH = 3'(telconic_pkg::CQE_ST_FLUSH);

// -- FSM
// ST_INIT: clear the pointer table after a reset, one entry per cycle. Otherwise
// requests that were in flight would take a part of the window for good.
// ST_OTH_*: look up the other direction (READ or WRITE/SEND) of a failed QP
typedef enum logic[3:0]  {ST_IDLE, ST_ACK_LUP_WAIT, ST_REQ_LUP_WAIT, ST_ACK_LUP_REG, ST_REQ_LUP_REG, ST_ACK_LUP, ST_REQ_LUP,
        ST_OTH_LUP_WAIT, ST_OTH_LUP_REG, ST_OTH_LUP, ST_INIT} state_t;
state_t state_C, state_N;
logic [1+QP_BITS-1:0] addr_C, addr_N;

logic [1:0] ssn_wr;
logic [1+QP_BITS-1:0] ssn_addr;
logic [15:0] ssn_in;
logic [15:0] ssn_out;
logic [15:0] ssn_out_reg;

telconic_roce_metaintf #(.STYPE(ack_t)) ack_que_in (.*);
telconic_roce_metaintf #(.STYPE(dreq_t)) req_out (.*);

logic [RDMA_OST_BITS-1:0] tail, tail_next;
logic [RDMA_OST_BITS-1:0] head, head_next;
logic issued, issued_next;

wire [QP_BITS-1:0] ack_qp = QP_BITS'({s_ack.data.ack.vfid, s_ack.data.ack.pid});
wire [QP_BITS-1:0] req_qp = QP_BITS'({s_req.data.req_1.vfid, s_req.data.req_1.pid});

// Error state
logic [2**QP_BITS-1:0] err_reg = '0;
logic err_C = 1'b0;                     // of the QP at addr_C
logic ctx_busy_reg = 1'b0;
logic [QP_BITS-1:0] ctx_qp_reg = '0;
logic failed_reg = 1'b0;
(* ram_style = "distributed" *)
logic [2:0] reason_mem[2**QP_BITS];     // status of the next failed request

logic err_cpl;                          // a failed request completes
logic [QP_BITS-1:0] err_qp;
logic [2:0] err_status;

wire ctl_fire = s_ack.valid && s_ack.ready && s_ack.data.ctl;

assign ctx_busy = ctx_busy_reg;
assign qp_err = err_reg;
assign qp_failed = failed_reg;

assign err_qp = s_ack.valid && s_ack.ready ? ack_qp : addr_C[QP_BITS-1:0];
assign err_status = reason_mem[err_qp];

always_ff @(posedge aclk) begin
    failed_reg <= 1'b0;
    err_C <= err_reg[addr_C[QP_BITS-1:0]];

    if (ctl_fire) begin
        if (s_ack.data.last) begin
            // the QP context is in place
            err_reg[ack_qp] <= s_ack.data.status != 0;
            ctx_busy_reg <= 1'b0;
        end else begin
            err_reg[ack_qp] <= 1'b1;
            // the core failed the QP, rather than software
            failed_reg <= !err_reg[ack_qp] && s_ack.data.status != ST_FLUSH;
        end
    end

    // a second report for the same failure changes nothing
    if (ctl_fire && (s_ack.data.last || !err_reg[ack_qp])) begin
        reason_mem[ack_qp] <= s_ack.data.status;
    end else if (err_cpl) begin
        reason_mem[err_qp] <= ST_FLUSH;
    end

    if (s_ctx_start) begin
        ctx_busy_reg <= 1'b1;
        ctx_qp_reg <= s_ctx_qpn;
    end

    if (aresetn == 1'b0) begin
        err_reg <= '0;
        ctx_busy_reg <= 1'b0;
        failed_reg <= 1'b0;
    end
end

// Pointer table
ram_sp_nc #(
    .ADDR_BITS(1+QP_BITS),
    .DATA_BITS(16)
) inst_pntr_table (
    .clk(aclk),
    .a_en(1'b1),
    .a_we(ssn_wr),
    .a_addr(ssn_addr),
    .a_data_in(ssn_in),
    .a_data_out(ssn_out)
);

always_ff @(posedge aclk) begin
    ssn_out_reg <= ssn_out;
end

// REG
always_ff @(posedge aclk) begin: PROC_REG
    if (aresetn == 1'b0) begin
        state_C <= ST_INIT;
        addr_C <= '0;
    end
    else begin
        state_C <= state_N;
        addr_C <= addr_N;
    end
end

// a completion must fit into the queue before its ACK or request is taken
wire ack_go = s_ack.valid && ack_que_in.ready;
wire req_go = s_req.valid && req_out.ready && ack_que_in.ready && !(ctx_busy_reg && ctx_qp_reg == req_qp);

// NSL
always_comb begin: NSL
	state_N = state_C;

	case(state_C)
		ST_INIT:
			state_N = &addr_C ? ST_IDLE : ST_INIT;

		ST_IDLE: 
			state_N = ack_go ? (s_ack.data.ctl ? ST_IDLE : ST_ACK_LUP_WAIT) : (req_go ? ST_REQ_LUP_WAIT : ST_IDLE);

        ST_ACK_LUP_WAIT:
            state_N = ST_ACK_LUP_REG;

        ST_ACK_LUP_REG:
            state_N = ST_ACK_LUP;

        ST_REQ_LUP_WAIT:
            state_N = ST_REQ_LUP_REG;

        ST_REQ_LUP_REG:
            state_N = ST_REQ_LUP;

        ST_REQ_LUP:
            state_N = err_C && !issued ? ST_OTH_LUP_WAIT : ST_IDLE;

        ST_OTH_LUP_WAIT:
            state_N = ST_OTH_LUP_REG;

        ST_OTH_LUP_REG:
            state_N = ST_OTH_LUP;

        ST_OTH_LUP:
            state_N = ST_IDLE;

        ST_ACK_LUP:
            state_N = ST_IDLE;

        default:
            state_N = ST_IDLE;

	endcase // state_C
end

// DP
assign ssn_in = {7'h00, issued_next, head_next, tail_next};
assign issued = ssn_out_reg[2*RDMA_OST_BITS];
assign head = ssn_out_reg[RDMA_OST_BITS+:RDMA_OST_BITS];
assign tail = ssn_out_reg[0+:RDMA_OST_BITS];

always_comb begin: DP
    addr_N = addr_C;

    // ACKs
    s_ack.ready = 1'b0;

    ack_que_in.valid = 1'b0;
    ack_que_in.data = s_ack.data.ack;
    ack_que_in.data.rsrvd = '0;
    err_cpl = 1'b0;

    // Req
    s_req.ready = 1'b0;
    req_refused = 1'b0;
    req_out.valid = 1'b0;
    req_out.data = s_req.data;
    req_out.data.req_1.offs = head;

    // Table
    ssn_wr = 0;
    ssn_addr = addr_C;
    
    // Pointers
    head_next = 0;
    tail_next = 0;
    issued_next = 0;

    case(state_C)
        ST_INIT: begin
            ssn_wr = ~0;
            addr_N = addr_C + 1;
        end

        ST_IDLE: begin
            if(ack_go) begin
                s_ack.ready = 1'b1;
                ack_que_in.valid = s_ack.data.last && !s_ack.data.ctl;
                if (s_ack.data.err) begin
                    ack_que_in.data.rsrvd = err_status;
                    err_cpl = ack_que_in.valid;
                end

                ssn_addr = {is_opcode_rd_resp(s_ack.data.ack.opcode), ack_qp};
                addr_N = ssn_addr;
            end
            else if(req_go) begin
                ssn_addr = {is_opcode_rd_req(s_req.data.req_1.opcode), req_qp};
                addr_N = ssn_addr;
            end
        end

        ST_ACK_LUP: begin
            head_next = head;
            tail_next = tail + 1;
            if(head == tail_next) 
                issued_next = 1'b0;
            else
                issued_next = issued;

            ssn_wr = ~0;
            ssn_addr = addr_C;
        end

        ST_REQ_LUP: begin
            if (err_C) begin
                ssn_addr = {!addr_C[QP_BITS], addr_C[QP_BITS-1:0]};
                addr_N = ssn_addr;
            end
            else if(!issued || (head != tail)) begin
                req_out.valid = 1'b1;
                s_req.ready = 1'b1;       

                head_next = head + 1;
                tail_next = tail;
                issued_next = 1'b1;

                ssn_wr = ~0;
                ssn_addr = addr_C;
            end
        end

        ST_OTH_LUP: begin
            if (!issued) begin
                s_req.ready = 1'b1;
                req_refused = 1'b1;

                ack_que_in.valid = s_req.data.req_1.last;
                ack_que_in.data = '0;
                ack_que_in.data.opcode = is_opcode_rd_req(s_req.data.req_1.opcode) ? RC_RDMA_READ_RESP_ONLY : RC_ACK;
                ack_que_in.data.pid = s_req.data.req_1.pid;
                ack_que_in.data.vfid = s_req.data.req_1.vfid;
                ack_que_in.data.rsrvd = err_status;
                err_cpl = ack_que_in.valid;
            end
        end

        default: ;

    endcase

end

// ACK queue
telconic_roce_queue_meta #(
    .QDEPTH(RDMA_N_OST)
) inst_cq (
    .aclk(aclk),
    .aresetn(aresetn),
    .s_meta(ack_que_in),
    .m_meta(m_ack)
);

// REQ queue
telconic_roce_queue_meta #(
    .QDEPTH(RDMA_N_OST)
) inst_sq (
    .aclk(aclk),
    .aresetn(aresetn),
    .s_meta(req_out),
    .m_meta(m_req)
);

endmodule