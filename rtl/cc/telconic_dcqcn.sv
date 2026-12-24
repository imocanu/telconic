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
 * CNPs, byte counter events and timer walk steps share one update pipeline:
 *   s1 read state, s2 multiply and compare, s3 new rate, s4 write back.
 * The timer walk issues one index per cycle. A CNP or byte counter event is
 * issued only when no earlier update can still change the state it reads, so
 * they take four cycles each. The per-microsecond timer walk takes N_CC cycles
 * plus the pipeline length, so N_CC must be well below the clock cycles per
 * microsecond.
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
wire            cnp_fifo_m_ready;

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
wire            bev_fifo_m_ready;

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

// ---------------------------------------------------------------------------
// Event processing
// ---------------------------------------------------------------------------

typedef enum logic [1:0] {
    OP_CNP,     // CNP received
    OP_BYTES,   // byte counter crossed cfg.byte_b
    OP_TIMER    // timer walk step
} op_t;

logic            walk_pending_reg = 1'b0;
logic            walking_reg = 1'b0;
logic [CC_W-1:0] walk_idx_reg = '0;

// s1: selected operation
logic            s1_valid_reg = 1'b0;
op_t             s1_op_reg = OP_CNP;
logic [CC_W-1:0] s1_idx_reg = '0;

// s2: state of the index
logic               s2_valid_reg = 1'b0;
op_t                s2_op_reg = OP_CNP;
logic [CC_W-1:0]    s2_idx_reg = '0;
logic [RATE_W-1:0]  s2_rc_reg = '0;
logic [RATE_W-1:0]  s2_rt_reg = '0;
logic [ALPHA_W-1:0] s2_alpha_reg = '0;
logic [15:0]        s2_t_timer_reg = '0;
logic [15:0]        s2_k_timer_reg = '0;
logic [7:0]         s2_t_stage_reg = '0;
logic [7:0]         s2_b_stage_reg = '0;

// s3: products, sums and comparisons
logic                      s3_valid_reg = 1'b0;
op_t                       s3_op_reg = OP_CNP;
logic [CC_W-1:0]           s3_idx_reg = '0;
logic [RATE_W-1:0]         s3_rc_reg = '0;
logic [RATE_W+ALPHA_W-1:0] s3_rc_alpha_reg = '0;
logic [RATE_W-1:0]         s3_rt_reg = '0;
logic [RATE_W-1:0]         s3_rt_ai_reg = '0;
logic [RATE_W-1:0]         s3_rt_hai_reg = '0;
logic                      s3_fast_reg = 1'b0;
logic                      s3_hyper_reg = 1'b0;
logic [ALPHA_W-1:0]        s3_alpha_reg = '0;
logic                      s3_t_expired_reg = 1'b0;
logic [15:0]               s3_t_timer_reg = '0;
logic [15:0]               s3_k_timer_reg = '0;
logic [7:0]                s3_t_stage_reg = '0;
logic [7:0]                s3_b_stage_reg = '0;

// s4: new state
logic               s4_valid_reg = 1'b0;
op_t                s4_op_reg = OP_CNP;
logic [CC_W-1:0]    s4_idx_reg = '0;
logic               s4_rate_we_reg = 1'b0;
logic [RATE_W-1:0]  s4_rc_reg = '0;
logic [RATE_W-1:0]  s4_rt_reg = '0;
logic               s4_active_reg = 1'b0;
logic [ALPHA_W-1:0] s4_alpha_reg = '0;
logic [15:0]        s4_t_timer_reg = '0;
logic [15:0]        s4_k_timer_reg = '0;
logic [7:0]         s4_t_stage_reg = '0;
logic [7:0]         s4_b_stage_reg = '0;

// an operation in s4 writes back this cycle, before a new one reads in s1
wire pipe_free = !s1_valid_reg && !s2_valid_reg && !s3_valid_reg;

assign cnp_fifo_m_ready = !walking_reg && pipe_free;
assign bev_fifo_m_ready = !walking_reg && pipe_free && !cnp_fifo_m_valid;

// s2 logic
wire [ALPHA_W-1:0] s2_alpha_dn = s2_alpha_reg - (s2_alpha_reg >> cfg.g_shift);
wire [ALPHA_W-1:0] s2_alpha_up = s2_alpha_dn + (ALPHA_ONE >> cfg.g_shift);
wire               s2_k_expired = s2_k_timer_reg + 1 >= cfg.timer_k;
wire               s2_t_expired = s2_t_timer_reg + 1 >= cfg.timer_t;

logic [7:0] s2_t_stage_n;
logic [7:0] s2_b_stage_n;

always_comb begin
    s2_t_stage_n = s2_t_stage_reg;
    s2_b_stage_n = s2_b_stage_reg;
    if (s2_op_reg == OP_TIMER && s2_t_stage_reg != 8'hFF) s2_t_stage_n = s2_t_stage_reg + 1;
    if (s2_op_reg == OP_BYTES && s2_b_stage_reg != 8'hFF) s2_b_stage_n = s2_b_stage_reg + 1;
end

// s3 logic
// CNP: Rc * alpha / 2 (alpha is Q10 and at most 1.0, so the cut is at most Rc / 2)
wire [RATE_W-1:0] s3_rc_cut = RATE_W'(s3_rc_alpha_reg >> ALPHA_W);
wire [RATE_W-1:0] s3_rc_dec = s3_rc_reg - s3_rc_cut;
// increase: Rc = (Rt + Rc) / 2
wire [RATE_W-1:0] s3_rt_inc = s3_fast_reg ? s3_rt_reg : (s3_hyper_reg ? s3_rt_hai_reg : s3_rt_ai_reg);
wire [RATE_W:0]   s3_sum = {1'b0, s3_rt_inc} + {1'b0, s3_rc_reg};
wire [RATE_W-1:0] s3_rc_inc = s3_sum[RATE_W:1];
wire              s3_at_line = s3_rc_inc >= cfg.line_rate && s3_rt_inc >= cfg.line_rate;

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

    // select an operation
    s1_valid_reg <= 1'b0;

    if (walking_reg) begin
        // per-microsecond timers, one index per cycle
        s1_valid_reg <= 1'b1;
        s1_op_reg <= OP_TIMER;
        s1_idx_reg <= walk_idx_reg;
        walk_idx_reg <= walk_idx_reg + 1;
        if (walk_idx_reg == CC_W'(N_CC-1)) begin
            walking_reg <= 1'b0;
        end
    end else if (pipe_free) begin
        if (cnp_fifo_m_valid) begin
            s1_valid_reg <= 1'b1;
            s1_op_reg <= OP_CNP;
            s1_idx_reg <= cnp_fifo_m_data;
        end else if (bev_fifo_m_valid) begin
            s1_valid_reg <= 1'b1;
            s1_op_reg <= OP_BYTES;
            s1_idx_reg <= bev_fifo_m_data;
        end else if (walk_pending_reg) begin
            walk_pending_reg <= tick_us;
            walking_reg <= 1'b1;
            walk_idx_reg <= '0;
        end
    end

    // s1: read; timers and byte counter events only matter while rate limited
    s2_valid_reg <= s1_valid_reg && (s1_op_reg == OP_CNP || active_reg[s1_idx_reg]);
    s2_op_reg <= s1_op_reg;
    s2_idx_reg <= s1_idx_reg;
    s2_rc_reg <= rc_reg[s1_idx_reg];
    s2_rt_reg <= rt_reg[s1_idx_reg];
    s2_alpha_reg <= alpha_reg[s1_idx_reg];
    s2_t_timer_reg <= t_timer_reg[s1_idx_reg];
    s2_k_timer_reg <= k_timer_reg[s1_idx_reg];
    s2_t_stage_reg <= t_stage_reg[s1_idx_reg];
    s2_b_stage_reg <= b_stage_reg[s1_idx_reg];

    // s2: multiply, add and compare
    s3_valid_reg <= s2_valid_reg;
    s3_op_reg <= s2_op_reg;
    s3_idx_reg <= s2_idx_reg;
    s3_rc_reg <= s2_rc_reg;
    s3_rc_alpha_reg <= s2_rc_reg * s2_alpha_reg;
    s3_rt_reg <= s2_rt_reg;
    s3_rt_ai_reg <= rate_min({1'b0, s2_rt_reg} + {1'b0, cfg.rate_ai}, cfg.line_rate);
    s3_rt_hai_reg <= rate_min({1'b0, s2_rt_reg} + {1'b0, cfg.rate_hai}, cfg.line_rate);
    s3_fast_reg <= s2_t_stage_n < cfg.stage_f && s2_b_stage_n < cfg.stage_f;
    s3_hyper_reg <= s2_t_stage_n >= cfg.stage_f && s2_b_stage_n >= cfg.stage_f;
    if (s2_op_reg == OP_CNP) begin
        s3_alpha_reg <= s2_alpha_up > ALPHA_ONE ? ALPHA_ONE : s2_alpha_up;
    end else begin
        s3_alpha_reg <= s2_k_expired ? s2_alpha_dn : s2_alpha_reg;
    end
    s3_t_expired_reg <= s2_t_expired;
    s3_t_timer_reg <= s2_t_expired ? '0 : s2_t_timer_reg + 1;
    s3_k_timer_reg <= s2_k_expired ? '0 : s2_k_timer_reg + 1;
    s3_t_stage_reg <= s2_t_expired ? s2_t_stage_n : s2_t_stage_reg;
    s3_b_stage_reg <= s2_b_stage_n;

    // s3: new rates
    s4_valid_reg <= s3_valid_reg;
    s4_op_reg <= s3_op_reg;
    s4_idx_reg <= s3_idx_reg;
    s4_rate_we_reg <= s3_op_reg != OP_TIMER || s3_t_expired_reg;
    if (s3_op_reg == OP_CNP) begin
        s4_rt_reg <= s3_rc_reg;
        s4_rc_reg <= s3_rc_dec < cfg.min_rate ? cfg.min_rate : s3_rc_dec;
        s4_active_reg <= 1'b1;
    end else begin
        s4_rt_reg <= s3_rt_inc;
        s4_rc_reg <= s3_at_line ? cfg.line_rate : s3_rc_inc;
        s4_active_reg <= !s3_at_line;
    end
    s4_alpha_reg <= s3_alpha_reg;
    s4_t_timer_reg <= s3_t_timer_reg;
    s4_k_timer_reg <= s3_k_timer_reg;
    s4_t_stage_reg <= s3_t_stage_reg;
    s4_b_stage_reg <= s3_b_stage_reg;

    // s4: write back
    if (s4_valid_reg) begin
        if (s4_rate_we_reg) begin
            rc_reg[s4_idx_reg] <= s4_rc_reg;
            rt_reg[s4_idx_reg] <= s4_rt_reg;
            active_reg[s4_idx_reg] <= s4_active_reg;
        end
        case (s4_op_reg)
            OP_CNP: begin
                alpha_reg[s4_idx_reg] <= s4_alpha_reg;
                t_timer_reg[s4_idx_reg] <= '0;
                k_timer_reg[s4_idx_reg] <= '0;
                bytes_reg[s4_idx_reg] <= '0;
                t_stage_reg[s4_idx_reg] <= '0;
                b_stage_reg[s4_idx_reg] <= '0;
            end
            OP_BYTES: begin
                b_stage_reg[s4_idx_reg] <= s4_b_stage_reg;
            end
            default: begin
                alpha_reg[s4_idx_reg] <= s4_alpha_reg;
                t_timer_reg[s4_idx_reg] <= s4_t_timer_reg;
                k_timer_reg[s4_idx_reg] <= s4_k_timer_reg;
                t_stage_reg[s4_idx_reg] <= s4_t_stage_reg;
            end
        endcase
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

        // drop updates in flight for this index, they use its old state
        if (s1_idx_reg == qp_reset_idx) s2_valid_reg <= 1'b0;
        if (s2_idx_reg == qp_reset_idx) s3_valid_reg <= 1'b0;
        if (s3_idx_reg == qp_reset_idx) s4_valid_reg <= 1'b0;
    end

    if (rst || !cfg.rp_en) begin
        walk_pending_reg <= 1'b0;
        walking_reg <= 1'b0;
        s1_valid_reg <= 1'b0;
        s2_valid_reg <= 1'b0;
        s3_valid_reg <= 1'b0;
        s4_valid_reg <= 1'b0;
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
