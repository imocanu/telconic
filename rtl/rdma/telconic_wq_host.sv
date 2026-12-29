// SPDX-License-Identifier: CERN-OHL-S-2.0
/*
 * telconic: work queues in host memory
 *
 * One ring per QP for the QPs 0 to 2**Q_W-1. Software writes entries to the ring and
 * then the number of entries written so far (doorbell, 16 bits, it wraps). This module
 * reads them, up to BURST at once, and hands them on in order. It is used twice, for
 * requests (SQ) and for receive buffers (RQ). The two share nothing but the DMA port:
 * requests that have to wait must never hold up receive buffers.
 *
 * SQ entry, 32 bytes:                       RQ entry, 16 bytes:
 *   word 0     [4:0] opcode, [8] signal       word 0, 1  DMA address
 *   word 1     immediate data                 word 2     bytes
 *   word 2, 3  local DMA address              word 3     0
 *   word 4, 5  remote address
 *   word 6     bytes
 *   word 7     0
 *
 * With ONE_SLOT a queue has only one read at a time, and only while 'room' is set.
 * It is checked again after the entries of the last read were taken.
 *
 * A queue stops with an error when a read fails, or when the doorbell is more than a
 * full ring ahead. Entries read before that are dropped, never used.
 */

`resetall
`timescale 1ns / 1ps
`default_nettype none

module telconic_wq_host #(
    parameter int Q_W = telconic_pkg::WQ_QP_W,
    parameter int WQE_BYTES = 32,
    parameter int BURST = telconic_pkg::WQ_BURST,
    // reads in flight: 2**SLOT_W
    parameter int SLOT_W = telconic_pkg::WQ_SLOT_W,
    parameter bit ONE_SLOT = 1'b0
)
(
    input  wire logic               clk,
    input  wire logic               rst,

    /*
     * Register writes: cfg_addr = {queue, word}, see SQ_RING[n] in telconic_rdma_regs
     */
    input  wire logic               cfg_we,
    input  wire logic [Q_W+2:0]     cfg_addr,
    input  wire logic [31:0]        cfg_data,
    output telconic_pkg::wq_stat_t  stat[2**Q_W],

    input  wire logic [2**Q_W-1:0]  room,           // for BURST entries

    /*
     * Reads: the data goes to slot rd_slot of the DMA client, sts when it is there
     */
    output wire logic [63:0]        rd_addr,
    output wire logic [7:0]         rd_len,
    output wire logic [SLOT_W-1:0]  rd_slot,
    output wire logic               rd_valid,
    input  wire logic               rd_ready,
    input  wire logic               sts_valid,
    input  wire logic [SLOT_W-1:0]  sts_slot,
    input  wire logic               sts_error,
    output wire logic [SLOT_W-1:0]  ram_slot,
    input  wire logic [BURST*WQE_BYTES*8-1:0] ram_data,

    output wire logic [WQE_BYTES*8-1:0] m_wqe,
    output wire logic [Q_W-1:0]     m_q,
    output wire logic               m_valid,
    input  wire logic               m_ready,

    output wire logic               stat_err
);

import telconic_pkg::*;

localparam int N = 2**Q_W;
localparam int SLOTS = 2**SLOT_W;
localparam int CL_WQE = $clog2(WQE_BYTES);
localparam int CL_BURST = $clog2(BURST);

if (2**CL_WQE != WQE_BYTES || 2**CL_BURST != BURST || BURST*WQE_BYTES > 128)
    $fatal(0, "Error: unsupported entry size or burst (instance %m)");

// ---------------------------------------------------------------------------
// Queue state
// ---------------------------------------------------------------------------

(* ram_style = "distributed" *)
logic [31:0] base_lo_mem[N];
(* ram_style = "distributed" *)
logic [31:0] base_hi_mem[N];
(* ram_style = "distributed" *)
logic [3:0]  size_mem[N];

logic [N-1:0]    en_reg = '0;
logic [N-1:0]    err_reg = '0;
logic [15:0]     prod_reg[N] = '{default: '0};   // entries written by software
logic [15:0]     fetch_reg[N] = '{default: '0};  // entries read, or being read
logic [15:0]     done_reg[N] = '{default: '0};   // entries handed on
logic [SLOT_W:0] flight_reg[N] = '{default: '0}; // reads whose entries are not all handed on

wire [Q_W-1:0] cfg_n = cfg_addr[3 +: Q_W];
wire [2:0]     cfg_w = cfg_addr[2:0];
wire           cfg_ctrl = cfg_we && cfg_w == 3'd2;

always_ff @(posedge clk) begin
    if (cfg_we && cfg_w == 3'd0) base_lo_mem[cfg_n] <= cfg_data;
    if (cfg_we && cfg_w == 3'd1) base_hi_mem[cfg_n] <= cfg_data;
    if (cfg_ctrl) size_mem[cfg_n] <= cfg_data[3:0];
end

// ---------------------------------------------------------------------------
// Reads: the queues with new entries take turns
// ---------------------------------------------------------------------------

typedef enum logic [2:0] {
    ST_PICK,
    ST_LOAD,
    ST_CHECK,
    ST_CALC,
    ST_ISSUE
} state_t;

state_t state_reg = ST_PICK;

logic [N-1:0]      pend_reg = '0;
logic [Q_W-1:0]    q_reg = '0;
logic [63:0]       base_reg = '0;
logic [3:0]        size_reg = '0;
logic [15:0]       idx_reg = '0;
logic [15:0]       fill_reg = '0;
logic              ok_reg = 1'b0;
logic [15:0]       left_reg = '0;       // entries up to the end of the ring
logic [CL_BURST:0] n_reg = '0;
logic [63:0]       addr_reg = '0;
logic              over_reg = 1'b0;     // doorbell too far ahead

wire [16:0] size = 17'd1 << size_reg;
wire [15:0] idx = idx_reg & (size[15:0] - 16'd1);

logic [SLOT_W:0]   start_ptr_reg = '0;  // read issued
logic [SLOT_W:0]   out_ptr_reg = '0;    // entries taken out of the RAM, slot free
logic [SLOTS-1:0]  slot_valid_reg = '0;
logic [SLOTS-1:0]  slot_err_reg = '0;
logic [Q_W-1:0]    slot_q_reg[SLOTS] = '{default: '0};
logic [CL_BURST:0] slot_n_reg[SLOTS] = '{default: '0};

wire slot_avail = (start_ptr_reg ^ out_ptr_reg) != {1'b1, {SLOT_W{1'b0}}};
wire issue = state_reg == ST_ISSUE && rd_ready;

assign rd_addr = addr_reg;
assign rd_len = 8'(n_reg) << CL_WQE;
assign rd_slot = start_ptr_reg[SLOT_W-1:0];
assign rd_valid = state_reg == ST_ISSUE;

// next queue after q_reg
logic [Q_W-1:0] pick;

always_comb begin
    pick = q_reg;
    for (int k = N; k > 0; k--) begin
        if (pend_reg[Q_W'(32'(q_reg) + k)]) pick = Q_W'(32'(q_reg) + k);
    end
end

always_ff @(posedge clk) begin
    over_reg <= 1'b0;

    for (int n = 0; n < N; n++) begin
        pend_reg[n] <= en_reg[n] && !err_reg[n] && prod_reg[n] != fetch_reg[n]
                && (!ONE_SLOT || (room[n] && flight_reg[n] == 0));
    end

    case (state_reg)
        ST_PICK: begin
            if (pend_reg != 0 && slot_avail) begin
                q_reg <= pick;
                state_reg <= ST_LOAD;
            end
        end
        ST_LOAD: begin
            // pend_reg can be old, so everything is checked again
            base_reg <= {base_hi_mem[q_reg], base_lo_mem[q_reg]};
            size_reg <= size_mem[q_reg];
            idx_reg <= fetch_reg[q_reg];
            fill_reg <= prod_reg[q_reg] - fetch_reg[q_reg];
            ok_reg <= en_reg[q_reg] && !err_reg[q_reg]
                    && (!ONE_SLOT || (room[q_reg] && flight_reg[q_reg] == 0));
            state_reg <= ST_CHECK;
        end
        ST_CHECK: begin
            left_reg <= 16'(size - 17'(idx));
            over_reg <= ok_reg && 17'(fill_reg) > size;
            state_reg <= ok_reg && fill_reg != 0 && 17'(fill_reg) <= size ? ST_CALC : ST_PICK;
        end
        ST_CALC: begin
            n_reg <= (CL_BURST+1)'(BURST);
            if (fill_reg < 16'(BURST) || left_reg < 16'(BURST)) begin
                n_reg <= fill_reg < left_reg ? (CL_BURST+1)'(fill_reg) : (CL_BURST+1)'(left_reg);
            end
            addr_reg <= base_reg + (64'(idx) << CL_WQE);
            state_reg <= ST_ISSUE;
        end
        default: begin
            if (rd_ready) begin
                state_reg <= ST_PICK;
            end
        end
    endcase

    if (rst) begin
        state_reg <= ST_PICK;
        pend_reg <= '0;
        over_reg <= 1'b0;
    end
end

// ---------------------------------------------------------------------------
// Entries, in the order they were read
// ---------------------------------------------------------------------------

logic [CL_BURST-1:0]    k_reg = '0;
logic [WQE_BYTES*8-1:0] wqe_reg = '0;
logic [Q_W-1:0]         o_q_reg = '0;
logic                   o_busy_reg = 1'b0;
logic                   o_drop_reg = 1'b0;
logic                   o_last_reg = 1'b0;     // last entry of its read

wire [SLOT_W-1:0] out_slot = out_ptr_reg[SLOT_W-1:0];
wire [Q_W-1:0]    out_q = slot_q_reg[out_slot];
wire              out_last = (CL_BURST+1)'(k_reg) + 1 == slot_n_reg[out_slot];

wire advance = !o_busy_reg || o_drop_reg || m_ready;
wire load = advance && slot_valid_reg[out_slot];
wire release_slot = o_busy_reg && advance && o_last_reg;
wire taken = m_valid && m_ready;

assign ram_slot = out_slot;
assign m_wqe = wqe_reg;
assign m_q = o_q_reg;
assign m_valid = o_busy_reg && !o_drop_reg;

always_ff @(posedge clk) begin
    if (issue) begin
        slot_q_reg[rd_slot] <= q_reg;
        slot_n_reg[rd_slot] <= n_reg;
        start_ptr_reg <= start_ptr_reg + 1;
    end
    if (sts_valid) begin
        slot_valid_reg[sts_slot] <= 1'b1;
        slot_err_reg[sts_slot] <= sts_error;
    end

    if (advance) begin
        o_busy_reg <= 1'b0;
    end
    if (load) begin
        wqe_reg <= ram_data[32'(k_reg)*WQE_BYTES*8 +: WQE_BYTES*8];
        o_q_reg <= out_q;
        o_busy_reg <= 1'b1;
        o_drop_reg <= !en_reg[out_q] || err_reg[out_q] || slot_err_reg[out_slot];
        o_last_reg <= out_last;
        k_reg <= k_reg + 1;
        if (out_last) begin
            k_reg <= '0;
            slot_valid_reg[out_slot] <= 1'b0;
            out_ptr_reg <= out_ptr_reg + 1;
        end
    end

    if (rst) begin
        start_ptr_reg <= '0;
        out_ptr_reg <= '0;
        slot_valid_reg <= '0;
        k_reg <= '0;
        o_busy_reg <= 1'b0;
    end
end

// ---------------------------------------------------------------------------
// Indices, errors
// ---------------------------------------------------------------------------

logic stat_err_reg = 1'b0;
assign stat_err = stat_err_reg;

wire rd_failed = load && slot_err_reg[out_slot] && en_reg[out_q] && !err_reg[out_q];

always_ff @(posedge clk) begin
    stat_err_reg <= over_reg || rd_failed;

    for (int n = 0; n < N; n++) begin
        if (issue && q_reg == Q_W'(n)) begin
            fetch_reg[n] <= fetch_reg[n] + 16'(n_reg);
        end
        if (taken && o_q_reg == Q_W'(n)) begin
            done_reg[n] <= done_reg[n] + 1;
        end
        flight_reg[n] <= flight_reg[n] + (SLOT_W+1)'(issue && q_reg == Q_W'(n))
                - (SLOT_W+1)'(release_slot && o_q_reg == Q_W'(n));
        if ((over_reg && q_reg == Q_W'(n)) || (rd_failed && out_q == Q_W'(n))) begin
            err_reg[n] <= 1'b1;
        end

        if (cfg_we && cfg_n == Q_W'(n)) begin
            if (cfg_w == 3'd2) begin
                en_reg[n] <= cfg_data[31];
                err_reg[n] <= 1'b0;
                prod_reg[n] <= '0;
                fetch_reg[n] <= '0;
                done_reg[n] <= '0;
            end
            if (cfg_w == 3'd3) prod_reg[n] <= cfg_data[15:0];
        end
    end

    if (rst) begin
        en_reg <= '0;
        err_reg <= '0;
        prod_reg <= '{default: '0};
        fetch_reg <= '{default: '0};
        done_reg <= '{default: '0};
        flight_reg <= '{default: '0};
        stat_err_reg <= 1'b0;
    end
end

always_ff @(posedge clk) begin
    for (int n = 0; n < N; n++) begin
        stat[n].error <= err_reg[n];
        stat[n].busy <= flight_reg[n] != 0 || (state_reg != ST_PICK && q_reg == Q_W'(n));
        stat[n].enabled <= en_reg[n];
        stat[n].done <= done_reg[n];
    end
end

endmodule

`resetall
