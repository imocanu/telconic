// SPDX-License-Identifier: CERN-OHL-S-2.0
/*
 * telconic: DCQCN reaction point, per-QP rate control (clk)
 *
 * Algorithm (Zhu et al., "Congestion Control for Large-Scale RDMA
 * Deployments", SIGCOMM 2015), one state per cc index:
 *
 *   CNP received:     Rt = Rc
 *                     Rc = max(Rc * (1 - alpha/2), min_rate)
 *                     alpha = (1 - g) * alpha + g
 *                     reset timer T, byte counter B, stage counters, timer K
 *   timer K expires:  alpha = (1 - g) * alpha            (no CNP for K us)
 *   timer T expires   or B bytes sent: rate increase event
 *     both stages < F:   fast recovery  Rc = (Rt + Rc) / 2
 *     both stages >= F:  hyper increase Rt += R_HAI, Rc = (Rt + Rc) / 2
 *     otherwise:         additive       Rt += R_AI,  Rc = (Rt + Rc) / 2
 *   A QP is active (rate limited) from its first CNP until Rc and Rt are
 *   back at line rate.
 *
 * Fixed point: rates in Mbit/s, alpha in Q10 (1024 = 1.0), g = 2**-g_shift.
 * Events are handled one per cycle; the per-microsecond timer walk takes
 * N_CC cycles, so N_CC must be well below the clock cycles per microsecond.
 */

`resetall
`timescale 1ns / 1ps
`default_nettype none

module telconic_dcqcn #(
    parameter int CC_W = 4
)
(
    input  wire logic                               clk,
    input  wire logic                               rst,

    input  wire logic                               tick_us,
    input  telconic_pkg::cc_cfg_t                   cfg,

    // new connection on this index: reset its state
    input  wire logic                               qp_reset_valid,
    input  wire logic [CC_W-1:0]                    qp_reset_idx,

    // CNP received for this index
    input  wire logic                               cnp_valid,
    input  wire logic [CC_W-1:0]                    cnp_idx,

    // bytes sent on this index (from the pacer)
    input  wire logic                               sent_valid,
    input  wire logic [CC_W-1:0]                    sent_idx,
    input  wire logic [15:0]                        sent_len,

    // current rates
    output wire logic [telconic_pkg::RATE_W-1:0]    rate[2**CC_W],
    output wire logic                               active[2**CC_W],

    // status read-back
    input  wire logic [CC_W-1:0]                    stat_sel,
    output wire logic [telconic_pkg::RATE_W-1:0]    stat_rc,
    output wire logic [telconic_pkg::RATE_W-1:0]    stat_rt,
    output wire logic [telconic_pkg::ALPHA_W-1:0]   stat_alpha,
    output wire logic                               stat_active
);

import telconic_pkg::*;

localparam int N_CC = 2**CC_W;

logic [RATE_W-1:0]  rc_reg[N_CC];
logic [RATE_W-1:0]  rt_reg[N_CC];
logic [ALPHA_W-1:0] alpha_reg[N_CC];
logic [15:0]        t_timer_reg[N_CC];
logic [15:0]        k_timer_reg[N_CC];
logic [31:0]        bytes_reg[N_CC];
logic [7:0]         t_stage_reg[N_CC];
logic [7:0]         b_stage_reg[N_CC];
logic               active_reg[N_CC];

for (genvar n = 0; n < N_CC; n++) begin : out
    assign rate[n] = rc_reg[n];
    assign active[n] = active_reg[n];
end

assign stat_rc = rc_reg[stat_sel];
assign stat_rt = rt_reg[stat_sel];
assign stat_alpha = alpha_reg[stat_sel];
assign stat_active = active_reg[stat_sel];

// ---------------------------------------------------------------------------
// Event queues
// ---------------------------------------------------------------------------

wire            cnp_fifo_m_valid;
wire [CC_W-1:0] cnp_fifo_m_data;
logic           cnp_fifo_m_ready;

telconic_sync_fifo #(.WIDTH(CC_W), .DEPTH(16))
cnp_fifo_inst (
    .clk(clk), .rst(rst),
    .s_data(cnp_idx), .s_valid(cnp_valid && cfg.rp_en), .s_ready(),
    .m_data(cnp_fifo_m_data), .m_valid(cnp_fifo_m_valid), .m_ready(cnp_fifo_m_ready),
    .count()
);

// byte counter crossings are queued as increase events
logic           bev_push;
logic [CC_W-1:0] bev_idx;
wire            bev_fifo_m_valid;
wire [CC_W-1:0] bev_fifo_m_data;
logic           bev_fifo_m_ready;

telconic_sync_fifo #(.WIDTH(CC_W), .DEPTH(16))
bev_fifo_inst (
    .clk(clk), .rst(rst),
    .s_data(bev_idx), .s_valid(bev_push), .s_ready(),
    .m_data(bev_fifo_m_data), .m_valid(bev_fifo_m_valid), .m_ready(bev_fifo_m_ready),
    .count()
);

// ---------------------------------------------------------------------------
// Arithmetic helpers
// ---------------------------------------------------------------------------

function automatic logic [RATE_W-1:0] rate_min(input logic [RATE_W:0] a, input logic [RATE_W-1:0] b);
    return a > {1'b0, b} ? b : a[RATE_W-1:0];
endfunction

// rate increase for one index; returns {rc, rt}
function automatic logic [2*RATE_W-1:0] increase(
    input logic [RATE_W-1:0] rc,
    input logic [RATE_W-1:0] rt,
    input logic [7:0]        ts,
    input logic [7:0]        bs,
    input cc_cfg_t           c
);
    logic [RATE_W-1:0] rt_n;
    logic [RATE_W:0]   sum;
    if (ts < c.stage_f && bs < c.stage_f) begin
        rt_n = rt;
    end else if (ts >= c.stage_f && bs >= c.stage_f) begin
        rt_n = rate_min({1'b0, rt} + {1'b0, c.rate_hai}, c.line_rate);
    end else begin
        rt_n = rate_min({1'b0, rt} + {1'b0, c.rate_ai}, c.line_rate);
    end
    sum = {1'b0, rt_n} + {1'b0, rc};
    return {sum[RATE_W:1], rt_n};
endfunction

// ---------------------------------------------------------------------------
// Event processing
// ---------------------------------------------------------------------------

logic            walk_pending_reg = 1'b0;
logic            walking_reg = 1'b0;
logic [CC_W-1:0] walk_idx_reg = '0;

// CNP: Rc * alpha / 2
wire [CC_W-1:0]          ci = cnp_fifo_m_data;
wire [RATE_W+ALPHA_W-1:0] rc_alpha = rc_reg[ci] * alpha_reg[ci];
wire [RATE_W-1:0]         rc_cut = RATE_W'(rc_alpha >> (ALPHA_W));   // alpha/2 in Q10 = >> 11
wire [RATE_W-1:0]         rc_dec = rc_reg[ci] - rc_cut;
wire [ALPHA_W-1:0]        alpha_up = alpha_reg[ci] - (alpha_reg[ci] >> cfg.g_shift) + (ALPHA_ONE >> cfg.g_shift);

always_comb begin
    cnp_fifo_m_ready = 1'b0;
    bev_fifo_m_ready = 1'b0;
    if (!walking_reg) begin
        if (cnp_fifo_m_valid) begin
            cnp_fifo_m_ready = 1'b1;
        end else if (bev_fifo_m_valid) begin
            bev_fifo_m_ready = 1'b1;
        end
    end
end

always_ff @(posedge clk) begin
    bev_push <= 1'b0;

    if (tick_us) begin
        walk_pending_reg <= 1'b1;
    end

    // byte counter (only while rate limited)
    if (sent_valid && active_reg[sent_idx]) begin
        if (bytes_reg[sent_idx] + 32'(sent_len) >= cfg.byte_b) begin
            bytes_reg[sent_idx] <= '0;
            bev_push <= 1'b1;
            bev_idx <= sent_idx;
        end else begin
            bytes_reg[sent_idx] <= bytes_reg[sent_idx] + 32'(sent_len);
        end
    end

    if (walking_reg) begin
        // per-microsecond timers for one index per cycle
        automatic int w = int'(walk_idx_reg);
        if (active_reg[w]) begin
            if (k_timer_reg[w] + 1 >= cfg.timer_k) begin
                k_timer_reg[w] <= '0;
                alpha_reg[w] <= alpha_reg[w] - (alpha_reg[w] >> cfg.g_shift);
            end else begin
                k_timer_reg[w] <= k_timer_reg[w] + 1;
            end

            if (t_timer_reg[w] + 1 >= cfg.timer_t) begin
                logic [2*RATE_W-1:0] inc;
                logic [7:0] ts_n;
                ts_n = t_stage_reg[w] == 8'hFF ? 8'hFF : t_stage_reg[w] + 1;
                inc = increase(rc_reg[w], rt_reg[w], ts_n, b_stage_reg[w], cfg);
                t_timer_reg[w] <= '0;
                t_stage_reg[w] <= ts_n;
                rc_reg[w] <= inc[2*RATE_W-1:RATE_W];
                rt_reg[w] <= inc[RATE_W-1:0];
                if (inc[2*RATE_W-1:RATE_W] >= cfg.line_rate && inc[RATE_W-1:0] >= cfg.line_rate) begin
                    rc_reg[w] <= cfg.line_rate;
                    active_reg[w] <= 1'b0;
                end
            end else begin
                t_timer_reg[w] <= t_timer_reg[w] + 1;
            end
        end

        walk_idx_reg <= walk_idx_reg + 1;
        if (walk_idx_reg == CC_W'(N_CC-1)) begin
            walking_reg <= 1'b0;
        end
    end else if (cnp_fifo_m_valid) begin
        rt_reg[ci] <= rc_reg[ci];
        rc_reg[ci] <= (rc_dec < cfg.min_rate || rc_cut > rc_reg[ci]) ? cfg.min_rate : rc_dec;
        alpha_reg[ci] <= alpha_up > ALPHA_ONE ? ALPHA_ONE : alpha_up;
        t_timer_reg[ci] <= '0;
        k_timer_reg[ci] <= '0;
        bytes_reg[ci] <= '0;
        t_stage_reg[ci] <= '0;
        b_stage_reg[ci] <= '0;
        active_reg[ci] <= 1'b1;
    end else if (bev_fifo_m_valid) begin
        automatic int bi = int'(bev_fifo_m_data);
        if (active_reg[bi]) begin
            logic [2*RATE_W-1:0] inc;
            logic [7:0] bs_n;
            bs_n = b_stage_reg[bi] == 8'hFF ? 8'hFF : b_stage_reg[bi] + 1;
            inc = increase(rc_reg[bi], rt_reg[bi], t_stage_reg[bi], bs_n, cfg);
            b_stage_reg[bi] <= bs_n;
            rc_reg[bi] <= inc[2*RATE_W-1:RATE_W];
            rt_reg[bi] <= inc[RATE_W-1:0];
            if (inc[2*RATE_W-1:RATE_W] >= cfg.line_rate && inc[RATE_W-1:0] >= cfg.line_rate) begin
                rc_reg[bi] <= cfg.line_rate;
                active_reg[bi] <= 1'b0;
            end
        end
    end else if (walk_pending_reg) begin
        walk_pending_reg <= tick_us;
        walking_reg <= 1'b1;
        walk_idx_reg <= '0;
    end

    // new connection: start at line rate, not limited
    if (qp_reset_valid) begin
        rc_reg[qp_reset_idx] <= cfg.line_rate;
        rt_reg[qp_reset_idx] <= cfg.line_rate;
        alpha_reg[qp_reset_idx] <= ALPHA_ONE;
        t_timer_reg[qp_reset_idx] <= '0;
        k_timer_reg[qp_reset_idx] <= '0;
        bytes_reg[qp_reset_idx] <= '0;
        t_stage_reg[qp_reset_idx] <= '0;
        b_stage_reg[qp_reset_idx] <= '0;
        active_reg[qp_reset_idx] <= 1'b0;
    end

    if (rst || !cfg.rp_en) begin
        walk_pending_reg <= 1'b0;
        walking_reg <= 1'b0;
        for (int n = 0; n < N_CC; n++) begin
            rc_reg[n] <= cfg.line_rate;
            rt_reg[n] <= cfg.line_rate;
            alpha_reg[n] <= ALPHA_ONE;
            t_timer_reg[n] <= '0;
            k_timer_reg[n] <= '0;
            bytes_reg[n] <= '0;
            t_stage_reg[n] <= '0;
            b_stage_reg[n] <= '0;
            active_reg[n] <= 1'b0;
        end
    end
end

endmodule

`resetall
