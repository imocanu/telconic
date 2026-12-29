// SPDX-License-Identifier: CERN-OHL-S-2.0
/*
 * telconic: completion queues in host memory
 *
 * Sorts the completions of telconic_cq_fence into queues. A table, written by
 * software (CQ_MAP), has two queue numbers for each QP: one for its own requests and
 * one for received messages. Queue 0 is the FIFO behind the registers (CQ_POP) and
 * the default. The others are rings in host memory, 2**log2 entries of 16 bytes:
 *
 *   word 0   as CQ_POP
 *   word 1   bytes received
 *   word 2   immediate data
 *   word 3   [31] phase: 1 in the first pass through the ring, 0 in the second, and
 *            so on. Software clears the ring first and knows a new entry by it.
 *            [15:0] number of the entry
 *
 * Software reports how far it has read (consumer index, 16 bits, counts entries).
 * An entry that is not read yet is never overwritten: when a ring is full, the
 * completion is lost, the queue is marked (overflow) and takes no more entries until
 * software sets it up again. Completions for a queue that is not enabled are lost
 * the same way. Other queues continue.
 *
 * An armed queue raises one interrupt as soon as host memory has an entry that
 * software has not read, then it is no longer armed.
 *
 * After a reset the QP table is cleared, which takes 2**CORE_QP_W cycles. Software
 * must not write it in that time (about 1 us).
 */

`resetall
`timescale 1ns / 1ps
`default_nettype none

module telconic_cq_host
(
    input  wire logic               clk,
    input  wire logic               rst,

    /*
     * Register writes: cfg_addr = {queue, word}, see CQ[n] in telconic_rdma_regs
     */
    input  wire logic               cfg_we,
    input  wire logic [telconic_pkg::CQN_W+2:0] cfg_addr,
    input  wire logic               map_we,
    input  wire logic [31:0]        cfg_data,
    output telconic_pkg::cq_stat_t  stat[2**telconic_pkg::CQN_W],

    input  telconic_pkg::cqe_t      s_cq,
    input  wire logic               s_cq_valid,
    output wire logic               s_cq_ready,

    /*
     * Queue 0
     */
    output telconic_pkg::cqe_t      m_cq,
    output wire logic               m_cq_valid,
    input  wire logic               m_cq_ready,

    /*
     * Entries for host memory; wr_done: one more is written, in the same order
     */
    output wire logic [63:0]        m_wr_addr,
    output wire logic [127:0]       m_wr_data,
    output wire logic               m_wr_valid,
    input  wire logic               m_wr_ready,
    input  wire logic               wr_done,

    /*
     * Interrupts of the queues 1 and up
     */
    output wire logic [4:0]         irq_num,
    output wire logic               irq_valid,
    input  wire logic               irq_ready,

    output wire logic               stat_lost
);

import telconic_pkg::*;

localparam int N = 2**CQN_W;

// ---------------------------------------------------------------------------
// Queue state
// ---------------------------------------------------------------------------

(* ram_style = "distributed" *)
logic [31:0] base_lo_mem[N];
(* ram_style = "distributed" *)
logic [31:0] base_hi_mem[N];
(* ram_style = "distributed" *)
logic [8:0]  ctrl_mem[N];           // {interrupt number, log2 of the size}

logic [N-1:0] en_reg = '0;
logic [N-1:0] ovf_reg = '0;
logic [N-1:0] armed_reg = '0;
logic [N-1:0] irq_pend_reg = '0;
logic [15:0]  prod_reg[N] = '{default: '0};  // entries given to the DMA
logic [15:0]  done_reg[N] = '{default: '0};  // entries in host memory
logic [15:0]  cons_reg[N] = '{default: '0};  // entries read by software

wire [CQN_W-1:0] cfg_n = cfg_addr[3 +: CQN_W];
wire [2:0]       cfg_w = cfg_addr[2:0];

always_ff @(posedge clk) begin
    if (cfg_we && cfg_w == 3'd0) base_lo_mem[cfg_n] <= cfg_data;
    if (cfg_we && cfg_w == 3'd1) base_hi_mem[cfg_n] <= cfg_data;
    if (cfg_we && cfg_w == 3'd2) ctrl_mem[cfg_n] <= {cfg_data[12:8], cfg_data[3:0]};
end

// ---------------------------------------------------------------------------
// Completions
// ---------------------------------------------------------------------------

typedef enum logic [2:0] {
    ST_INIT,    // clear the QP table
    ST_IDLE,
    ST_QUEUE,   // queue number
    ST_INDEX,   // state of the queue
    ST_CHECK,   // full? address
    ST_REG,     // to queue 0
    ST_WRITE    // to host memory
} state_t;

state_t state_reg = ST_INIT;

(* ram_style = "distributed" *)
logic [2*CQN_W-1:0] map_mem[2**CORE_QP_W];     // {received messages, own requests}
logic [CORE_QP_W-1:0] init_reg = '0;

cqe_t             cq_reg = '0;
logic [CQN_W-1:0] n_reg = '0;
logic [63:0]      base_reg = '0;
logic [3:0]       size_reg = '0;
logic [15:0]      idx_reg = '0;
logic [15:0]      fill_reg = '0;
logic             ok_reg = 1'b0;
logic [63:0]      addr_reg = '0;
logic             phase_reg = 1'b0;
logic             lost_reg = 1'b0;

wire [2*CQN_W-1:0] map_rd = map_mem[cq_reg.qpn[CORE_QP_W-1:0]];
wire [15:0]        idx_mask = (16'd1 << size_reg) - 16'd1;
wire               take = state_reg == ST_WRITE && m_wr_ready;

always_ff @(posedge clk) begin
    if (state_reg == ST_INIT) begin
        map_mem[init_reg] <= '0;
    end else if (map_we) begin
        map_mem[cfg_data[CORE_QP_W-1:0]] <= cfg_data[8 +: 2*CQN_W];
    end
end

assign s_cq_ready = state_reg == ST_IDLE;
assign m_cq = cq_reg;
assign m_cq_valid = state_reg == ST_REG;
assign m_wr_addr = addr_reg;
assign m_wr_data = {phase_reg, 15'd0, idx_reg, cq_reg.imm, cq_reg.len, 32'(cq_reg)};
assign m_wr_valid = state_reg == ST_WRITE;
assign stat_lost = lost_reg;

// queues of the entries on their way to host memory
logic             fl_ready;
wire [CQN_W-1:0]  done_n;

telconic_sync_fifo #(
    .WIDTH(CQN_W),
    .DEPTH(16)
)
flight_fifo_inst (
    .clk(clk),
    .rst(rst),
    .s_data(n_reg),
    .s_valid(take),
    .s_ready(fl_ready),     // the DMA client takes fewer entries than this
    .m_data(done_n),
    .m_valid(),
    .m_ready(wr_done),
    .count()
);

always_ff @(posedge clk) begin
    lost_reg <= 1'b0;

    case (state_reg)
        ST_INIT: begin
            init_reg <= init_reg + 1;
            if (&init_reg) begin
                state_reg <= ST_IDLE;
            end
        end
        ST_IDLE: begin
            cq_reg <= s_cq;
            if (s_cq_valid) begin
                state_reg <= ST_QUEUE;
            end
        end
        ST_QUEUE: begin
            n_reg <= cq_reg.recv ? map_rd[CQN_W +: CQN_W] : map_rd[0 +: CQN_W];
            // a refused request can have any QP number
            if (cq_reg.qpn[15:CORE_QP_W] != 0) begin
                n_reg <= '0;
            end
            state_reg <= ST_INDEX;
        end
        ST_INDEX: begin
            base_reg <= {base_hi_mem[n_reg], base_lo_mem[n_reg]};
            size_reg <= ctrl_mem[n_reg][3:0];
            idx_reg <= prod_reg[n_reg];
            fill_reg <= prod_reg[n_reg] - cons_reg[n_reg];
            ok_reg <= en_reg[n_reg] && !ovf_reg[n_reg];
            state_reg <= n_reg == 0 ? ST_REG : ST_CHECK;
        end
        ST_CHECK: begin
            addr_reg <= base_reg + 64'({idx_reg & idx_mask, 4'd0});
            phase_reg <= !idx_reg[size_reg];
            if (ok_reg && fill_reg <= idx_mask) begin
                state_reg <= ST_WRITE;
            end else begin
                lost_reg <= 1'b1;
                state_reg <= ST_IDLE;
            end
        end
        ST_REG: begin
            if (m_cq_ready) begin
                state_reg <= ST_IDLE;
            end
        end
        ST_WRITE: begin
            if (m_wr_ready) begin
                state_reg <= ST_IDLE;
            end
        end
        default: state_reg <= ST_IDLE;
    endcase

    if (rst) begin
        state_reg <= ST_INIT;
        init_reg <= '0;
        lost_reg <= 1'b0;
    end
end

// ---------------------------------------------------------------------------
// Indices, interrupts
// ---------------------------------------------------------------------------

logic [CQN_W-1:0] scan_reg = '0;
logic [4:0]       irq_num_reg = '0;
logic             irq_valid_reg = 1'b0;

assign irq_num = irq_num_reg;
assign irq_valid = irq_valid_reg;

always_ff @(posedge clk) begin
    // the queues with an interrupt take turns
    scan_reg <= scan_reg + 1;
    if (!irq_valid_reg || irq_ready) begin
        irq_valid_reg <= irq_pend_reg[scan_reg];
        irq_num_reg <= ctrl_mem[scan_reg][8:4];
        irq_pend_reg[scan_reg] <= 1'b0;
    end

    for (int n = 1; n < N; n++) begin
        if (armed_reg[n] && done_reg[n] != cons_reg[n]) begin
            irq_pend_reg[n] <= 1'b1;
            armed_reg[n] <= 1'b0;
        end
        if (take && n_reg == CQN_W'(n)) begin
            prod_reg[n] <= prod_reg[n] + 1;
        end
        if (wr_done && done_n == CQN_W'(n)) begin
            done_reg[n] <= done_reg[n] + 1;
        end
        if (lost_reg && n_reg == CQN_W'(n)) begin
            ovf_reg[n] <= 1'b1;
        end

        if (cfg_we && cfg_n == CQN_W'(n)) begin
            if (cfg_w == 3'd2) begin
                en_reg[n] <= cfg_data[31];
                ovf_reg[n] <= 1'b0;
                armed_reg[n] <= 1'b0;
                irq_pend_reg[n] <= 1'b0;
                prod_reg[n] <= '0;
                done_reg[n] <= '0;
                cons_reg[n] <= '0;
            end
            if (cfg_w == 3'd3) begin
                cons_reg[n] <= cfg_data[15:0];
                if (cfg_data[31]) armed_reg[n] <= en_reg[n];
            end
        end
    end

    if (rst) begin
        en_reg <= '0;
        ovf_reg <= '0;
        armed_reg <= '0;
        irq_pend_reg <= '0;
        irq_valid_reg <= 1'b0;
        prod_reg <= '{default: '0};
        done_reg <= '{default: '0};
        cons_reg <= '{default: '0};
    end
end

always_ff @(posedge clk) begin
    for (int n = 0; n < N; n++) begin
        stat[n].overflow <= ovf_reg[n];
        stat[n].armed <= armed_reg[n];
        // an entry may still be written to the ring
        stat[n].busy <= prod_reg[n] != done_reg[n]
                || (state_reg != ST_IDLE && state_reg != ST_INIT);
        stat[n].enabled <= en_reg[n];
        stat[n].done <= done_reg[n];
    end
end

endmodule

`resetall
