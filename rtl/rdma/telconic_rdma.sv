// SPDX-License-Identifier: CERN-OHL-S-2.0
/*
 * telconic: RDMA block (clk domain)
 *
 *   registers -> QP ctx / QP conn / SQ -> RoCE engine -> CQ -> registers
 *   registers -> receive buffers (RQ) -> RoCE engine
 *   telconic_wq_host: SQ and RQ entries from rings in host memory, next to the registers
 *   SQ WRITE/SEND -> payload fetch job -+
 *   engine READ-response request -------+-> DMA client read path -> engine
 *   engine incoming payload ---------------> DMA client write path -> host
 *   engine retransmission copies <--------> on-chip retransmission buffer
 *   net RX/TX <-> telconic_cc (DCQCN: CNP generation, rate pacing) <-> engine
 *   engine memory requests -> telconic_mr_xlate (memory region check) -> DMA client
 *
 * Network streams (IP packets) and the shim configuration connect to
 * telconic_net_shim.
 */

`resetall
`timescale 1ns / 1ps
`default_nettype none

module telconic_rdma #(
    parameter int NEIGH_N = 8,
    parameter int RT_SLOT_W = 6,
    // congestion control: 2**CC_W QPs
    parameter int CC_W = 4,
    // clk cycles per microsecond (timers)
    parameter int CLK_CYC_PER_US = 250,
    // memory region table entries
    parameter int N_MR = 16
)
(
    input  wire logic                 clk,
    input  wire logic                 rst,

    /*
     * Control registers
     */
    telconic_axil_if.wr_slv               s_axil_wr,
    telconic_axil_if.rd_slv               s_axil_rd,

    /*
     * DMA
     */
    telconic_dma_desc_if.req_src          dma_rd_desc_req,
    telconic_dma_desc_if.sts_snk          dma_rd_desc_sts,
    telconic_dma_desc_if.req_src          dma_wr_desc_req,
    telconic_dma_desc_if.sts_snk          dma_wr_desc_sts,
    telconic_dma_ram_if.wr_slv            dma_ram_wr,
    telconic_dma_ram_if.rd_slv            dma_ram_rd,

    /*
     * Network (to/from telconic_net_shim)
     */
    telconic_axis_if.snk                  s_axis_net_rx,
    telconic_axis_if.src                  m_axis_net_tx,

    output telconic_pkg::net_cfg_t    net_cfg,
    output telconic_pkg::neigh_t      neigh[NEIGH_N],

    input  wire logic                 stat_rx_roce_pkt,
    input  wire logic                 stat_rx_roce_overflow,
    input  wire logic                 stat_rx_roce_bad_frame,
    input  wire logic                 stat_tx_roce_pkt,
    input  wire logic                 stat_tx_neigh_miss,

    /*
     * Interrupt: one-cycle pulse per CQ notification
     */
    output wire logic                 cq_irq,

    /*
     * Interrupts of the completion queues in host memory
     */
    output wire logic [4:0]           host_irq_num,
    output wire logic                 host_irq_valid,
    input  wire logic                 host_irq_ready
);

import telconic_pkg::*;

localparam int NET_W = s_axis_net_rx.DATA_W;

if (2**CC_W * 4 > CLK_CYC_PER_US)
    $fatal(0, "Error: too many CC QPs for the timer walk (instance %m)");

// ---------------------------------------------------------------------------
// Microsecond tick
// ---------------------------------------------------------------------------

logic [$clog2(CLK_CYC_PER_US)-1:0] tick_cnt_reg = '0;
logic tick_us_reg = 1'b0;

always_ff @(posedge clk) begin
    tick_us_reg <= 1'b0;
    if (tick_cnt_reg == ($clog2(CLK_CYC_PER_US))'(CLK_CYC_PER_US-1)) begin
        tick_cnt_reg <= '0;
        tick_us_reg <= 1'b1;
    end else begin
        tick_cnt_reg <= tick_cnt_reg + 1;
    end
    if (rst) begin
        tick_cnt_reg <= '0;
        tick_us_reg <= 1'b0;
    end
end

// ---------------------------------------------------------------------------
// Registers
// ---------------------------------------------------------------------------

qp_ctx_t  qp_ctx;
logic     qp_ctx_valid, qp_ctx_ready;
qp_conn_t qp_conn;
logic     qp_conn_valid, qp_conn_ready;
sq_wqe_t  sq;
logic     sq_valid, sq_ready;
rq_wqe_t  rq;
logic     rq_valid, rq_ready;
// from the registers
sq_wqe_t  reg_sq;
logic     reg_sq_valid, reg_sq_ready;
rq_wqe_t  reg_rq;
logic     reg_rq_valid, reg_rq_ready;

// work queues in host memory: [0] SQ, [1] RQ
localparam int WQ_N = 2**WQ_QP_W;

logic [1:0]           wq_cfg_we;
logic [WQ_QP_W+2:0]   wq_cfg_addr;
logic [31:0]          wq_cfg_data;
wq_stat_t             wq_stat[2][WQ_N];
logic [1:0]           stat_wq_err;
logic [WQ_N-1:0]      rq_room;

wire [63:0]           wq_rd_addr[2];
wire [7:0]            wq_rd_len[2];
wire [WQ_SLOT_W-1:0]  wq_rd_slot[2];
wire [1:0]            wq_rd_valid, wq_rd_ready;
wire [1:0]            wq_sts_valid;
wire [WQ_SLOT_W-1:0]  wq_sts_slot;
wire                  wq_sts_error;
wire [WQ_SLOT_W-1:0]  wq_ram_slot[2];
wire [WQ_SLOT_BYTES*8-1:0] wq_ram_data[2];
cqe_t     cq;
logic     cq_valid, cq_ready;
cqe_t     eng_cq;
logic     eng_cq_valid, eng_cq_ready;
cqe_t     fence_cq;
logic     fence_cq_valid, fence_cq_ready;

logic             cq_cfg_we, cq_map_we;
logic [CQN_W+2:0] cq_cfg_addr;
logic [31:0]      cq_cfg_data;
cq_stat_t         cq_stat[2**CQN_W];
logic             stat_cq_lost;

logic [63:0]  cqe_addr;
logic [127:0] cqe_data;
logic         cqe_valid, cqe_ready, cqe_done;

logic [WR_CNT_W-1:0] wr_req_cnt, wr_done_cnt;

cc_cfg_t  cc_cfg;

logic        engine_present;
logic [31:0] stat_ibv_rx, stat_ibv_tx, stat_crc_drop, stat_psn_drop, stat_retrans;
logic        stat_dma_rd_err, stat_dma_wr_err, stat_dma_wr_trunc;
logic        stat_ce_rx, stat_cnp_tx, stat_cnp_rx, stat_cnp_suppressed, stat_pacer_stall;
logic        stat_mr_rd_violation, stat_mr_wr_violation;
logic        stat_rq_post_refused, stat_rq_no_buf, stat_rx_unsupported, stat_rq_len_err;
logic        stat_qp_failed;
logic        stat_rx_stall_drop;

retry_cfg_t  retry_cfg;
logic [2**CORE_QP_W-1:0] qp_err;

mr_t         mr[N_MR];
logic        mr_enforce;

logic [CC_W-1:0]    cc_stat_sel;
logic [RATE_W-1:0]  cc_stat_rc, cc_stat_rt;
logic [ALPHA_W-1:0] cc_stat_alpha;
logic               cc_stat_active;

telconic_rdma_regs #(
    .NEIGH_N(NEIGH_N),
    .RT_QPS(2**(RT_SLOT_W-4)),
    .CC_W(CC_W),
    .N_MR(N_MR)
)
regs_inst (
    .clk(clk),
    .rst(rst),

    .s_axil_wr(s_axil_wr),
    .s_axil_rd(s_axil_rd),

    .net_cfg(net_cfg),
    .cc_cfg(cc_cfg),
    .neigh(neigh),
    .mr(mr),
    .mr_enforce(mr_enforce),
    .retry_cfg(retry_cfg),
    .cq_irq(cq_irq),

    .m_qp_ctx(qp_ctx),
    .m_qp_ctx_valid(qp_ctx_valid),
    .m_qp_ctx_ready(qp_ctx_ready),
    .m_qp_conn(qp_conn),
    .m_qp_conn_valid(qp_conn_valid),
    .m_qp_conn_ready(qp_conn_ready),
    .m_sq(reg_sq),
    .m_sq_valid(reg_sq_valid),
    .m_sq_ready(reg_sq_ready),
    .m_rq(reg_rq),
    .m_rq_valid(reg_rq_valid),
    .m_rq_ready(reg_rq_ready),
    .s_cq(cq),
    .s_cq_valid(cq_valid),
    .s_cq_ready(cq_ready),
    .cq_cfg_we(cq_cfg_we),
    .cq_cfg_addr(cq_cfg_addr),
    .cq_map_we(cq_map_we),
    .cq_cfg_data(cq_cfg_data),
    .cq_stat(cq_stat),
    .wq_cfg_we(wq_cfg_we),
    .wq_cfg_addr(wq_cfg_addr),
    .wq_cfg_data(wq_cfg_data),
    .sq_stat(wq_stat[0]),
    .rq_stat(wq_stat[1]),

    .cc_stat_sel(cc_stat_sel),
    .cc_stat_rc(cc_stat_rc),
    .cc_stat_rt(cc_stat_rt),
    .cc_stat_alpha(cc_stat_alpha),
    .cc_stat_active(cc_stat_active),

    .engine_present(engine_present),
    .qp_err(qp_err),
    .stat_rx_roce_pkt(stat_rx_roce_pkt),
    .stat_rx_roce_overflow(stat_rx_roce_overflow),
    .stat_rx_roce_bad_frame(stat_rx_roce_bad_frame),
    .stat_tx_roce_pkt(stat_tx_roce_pkt),
    .stat_tx_neigh_miss(stat_tx_neigh_miss),
    .stat_ibv_rx(stat_ibv_rx),
    .stat_ibv_tx(stat_ibv_tx),
    .stat_crc_drop(stat_crc_drop),
    .stat_psn_drop(stat_psn_drop),
    .stat_retrans(stat_retrans),
    .stat_dma_rd_err(stat_dma_rd_err),
    .stat_dma_wr_err(stat_dma_wr_err),
    .stat_dma_wr_trunc(stat_dma_wr_trunc),
    .stat_ce_rx(stat_ce_rx),
    .stat_cnp_tx(stat_cnp_tx),
    .stat_cnp_rx(stat_cnp_rx),
    .stat_cnp_suppressed(stat_cnp_suppressed),
    .stat_pacer_stall(stat_pacer_stall),
    .stat_mr_rd_violation(stat_mr_rd_violation),
    .stat_mr_wr_violation(stat_mr_wr_violation),
    .stat_rq_post_refused(stat_rq_post_refused),
    .stat_rq_no_buf(stat_rq_no_buf),
    .stat_rx_unsupported(stat_rx_unsupported),
    .stat_rq_len_err(stat_rq_len_err),
    .stat_rx_stall_drop(stat_rx_stall_drop),
    .stat_qp_failed(stat_qp_failed),
    .stat_cq_lost(stat_cq_lost),
    .stat_wq_err(stat_wq_err)
);

// ---------------------------------------------------------------------------
// Work queues in host memory
// ---------------------------------------------------------------------------

wire [255:0]         host_sq_data;
wire [WQ_QP_W-1:0]   host_sq_q;
wire                 host_sq_valid, host_sq_ready;
wire [127:0]         host_rq_data;
wire [WQ_QP_W-1:0]   host_rq_q;
wire                 host_rq_valid, host_rq_ready;

telconic_wq_host #(
    .WQE_BYTES(32)
)
sq_host_inst (
    .clk(clk),
    .rst(rst),
    .cfg_we(wq_cfg_we[0]),
    .cfg_addr(wq_cfg_addr),
    .cfg_data(wq_cfg_data),
    .stat(wq_stat[0]),
    .room('1),
    .rd_addr(wq_rd_addr[0]),
    .rd_len(wq_rd_len[0]),
    .rd_slot(wq_rd_slot[0]),
    .rd_valid(wq_rd_valid[0]),
    .rd_ready(wq_rd_ready[0]),
    .sts_valid(wq_sts_valid[0]),
    .sts_slot(wq_sts_slot),
    .sts_error(wq_sts_error),
    .ram_slot(wq_ram_slot[0]),
    .ram_data(wq_ram_data[0]),
    .m_wqe(host_sq_data),
    .m_q(host_sq_q),
    .m_valid(host_sq_valid),
    .m_ready(host_sq_ready),
    .stat_err(stat_wq_err[0])
);

// The engine has room for a few buffers per QP and refuses more, so the entries
// are read when they fit
telconic_wq_host #(
    .WQE_BYTES(16),
    .ONE_SLOT(1'b1)
)
rq_host_inst (
    .clk(clk),
    .rst(rst),
    .cfg_we(wq_cfg_we[1]),
    .cfg_addr(wq_cfg_addr),
    .cfg_data(wq_cfg_data),
    .stat(wq_stat[1]),
    .room(rq_room),
    .rd_addr(wq_rd_addr[1]),
    .rd_len(wq_rd_len[1]),
    .rd_slot(wq_rd_slot[1]),
    .rd_valid(wq_rd_valid[1]),
    .rd_ready(wq_rd_ready[1]),
    .sts_valid(wq_sts_valid[1]),
    .sts_slot(wq_sts_slot),
    .sts_error(wq_sts_error),
    .ram_slot(wq_ram_slot[1]),
    .ram_data(wq_ram_data[1][WQ_BURST*128-1:0]),
    .m_wqe(host_rq_data),
    .m_q(host_rq_q),
    .m_valid(host_rq_valid),
    .m_ready(host_rq_ready),
    .stat_err(stat_wq_err[1])
);

// requests: the two sources take turns
sq_wqe_t host_sq;

always_comb begin
    host_sq.opcode = host_sq_data[4:0];
    host_sq.qpn = 16'(host_sq_q);
    host_sq.signal = host_sq_data[8];
    host_sq.imm = host_sq_data[63:32];
    host_sq.local_addr = host_sq_data[127:64];
    host_sq.remote_addr = host_sq_data[191:128];
    host_sq.len = host_sq_data[223:192];
end

sq_wqe_t sq_reg = '0;
logic    sq_valid_reg = 1'b0;
logic    sq_turn_reg = 1'b0;       // the host queues are next

wire sq_free = !sq_valid_reg || sq_ready;
wire sq_host = host_sq_valid && (sq_turn_reg || !reg_sq_valid);

assign sq = sq_reg;
assign sq_valid = sq_valid_reg;
assign reg_sq_ready = sq_free && !sq_host;
assign host_sq_ready = sq_free && sq_host;

always_ff @(posedge clk) begin
    if (sq_free) begin
        sq_reg <= sq_host ? host_sq : reg_sq;
        sq_valid_reg <= host_sq_valid || reg_sq_valid;
        sq_turn_reg <= !sq_host;
    end
    if (rst) begin
        sq_valid_reg <= 1'b0;
    end
end

// receive buffers: no register here, telconic_wq_host counts on rq_room after an
// entry is taken
always_comb begin
    rq = reg_rq;
    if (!reg_rq_valid) begin
        rq.qpn = 16'(host_rq_q);
        rq.addr = host_rq_data[63:0];
        rq.len = host_rq_data[95:64];
    end
end

assign rq_valid = reg_rq_valid || host_rq_valid;
assign reg_rq_ready = rq_ready;
assign host_rq_ready = rq_ready && !reg_rq_valid;

// ---------------------------------------------------------------------------
// SQ fork: engine + payload fetch job for WRITE/SEND
// ---------------------------------------------------------------------------

wire sq_needs_fetch = sq.len != 0 && (sq.opcode == SQ_OP_WRITE || sq.opcode == SQ_OP_SEND
        || sq.opcode == SQ_OP_WRITE_IMM || sq.opcode == SQ_OP_SEND_IMM);

logic eng_sq_ready;
wire  fetch_fifo_s_ready;

// a request is taken only when the engine and (if needed) the fetch FIFO both accept it
assign sq_ready = eng_sq_ready && (!sq_needs_fetch || fetch_fifo_s_ready);

mem_req_t fetch_job_in;

always_comb begin
    fetch_job_in.addr = sq.local_addr;
    fetch_job_in.len = sq.len;
    fetch_job_in.qpn = sq.qpn;
    fetch_job_in.last = 1'b1;
    fetch_job_in.no_buf = 1'b0;
    fetch_job_in.dma = 1'b1;
    fetch_job_in.rd_done = 1'b0;
    fetch_job_in.fence = '0;
end

wire [$bits(mem_req_t)-1:0] fetch_fifo_m_data;
wire fetch_fifo_m_valid;
logic fetch_fifo_m_ready;

telconic_sync_fifo #(
    .WIDTH($bits(mem_req_t)),
    .DEPTH(16)
)
fetch_fifo_inst (
    .clk(clk),
    .rst(rst),
    .s_data(fetch_job_in),
    .s_valid(sq_valid && eng_sq_ready && sq_needs_fetch),
    .s_ready(fetch_fifo_s_ready),
    .m_data(fetch_fifo_m_data),
    .m_valid(fetch_fifo_m_valid),
    .m_ready(fetch_fifo_m_ready),
    .count()
);

// ---------------------------------------------------------------------------
// Memory region check and translation of engine memory requests
// (remote READ payload reads and all engine writes; SQ payload addresses
// come from software and are DMA addresses)
// ---------------------------------------------------------------------------

mem_req_t eng_rd_req_raw;
logic     eng_rd_req_raw_valid;
logic     eng_rd_req_raw_ready;

mem_req_t eng_rd_req;
logic     eng_rd_req_discard;
logic     eng_rd_req_valid;
logic     eng_rd_req_ready;

telconic_mr_xlate #(
    .N_MR(N_MR),
    .IS_WRITE(1'b0)
)
mr_rd_inst (
    .clk(clk),
    .rst(rst),
    .enforce(mr_enforce),
    .mr(mr),
    .s_req(eng_rd_req_raw),
    .s_req_valid(eng_rd_req_raw_valid),
    .s_req_ready(eng_rd_req_raw_ready),
    .m_req(eng_rd_req),
    .m_req_discard(eng_rd_req_discard),
    .m_req_valid(eng_rd_req_valid),
    .m_req_ready(eng_rd_req_ready),
    .stat_violation(stat_mr_rd_violation)
);

mem_req_t wr_job_raw;
logic     wr_job_raw_valid;
logic     wr_job_raw_ready;

// Write requests from the engine so far, including one that is waiting. The
// data follows its request, so this is ahead of what the DMA client has seen.
logic [WR_CNT_W-1:0] wr_req_cnt_reg = '0;

assign wr_req_cnt = wr_req_cnt_reg + WR_CNT_W'(wr_job_raw_valid);

always_ff @(posedge clk) begin
    if (wr_job_raw_valid && wr_job_raw_ready) begin
        wr_req_cnt_reg <= wr_req_cnt_reg + 1;
    end
    if (rst) begin
        wr_req_cnt_reg <= '0;
    end
end

mem_req_t wr_job;
logic     wr_job_discard;
logic     wr_job_valid;
wire      wr_job_ready;

telconic_mr_xlate #(
    .N_MR(N_MR),
    .IS_WRITE(1'b1)
)
mr_wr_inst (
    .clk(clk),
    .rst(rst),
    .enforce(mr_enforce),
    .mr(mr),
    .s_req(wr_job_raw),
    .s_req_valid(wr_job_raw_valid),
    .s_req_ready(wr_job_raw_ready),
    .m_req(wr_job),
    .m_req_discard(wr_job_discard),
    .m_req_valid(wr_job_valid),
    .m_req_ready(wr_job_ready),
    .stat_violation(stat_mr_wr_violation)
);

// ---------------------------------------------------------------------------
// Read jobs: SQ payload [0] and READ responses [1]
// ---------------------------------------------------------------------------

mem_req_t   rd_job[2];
wire  [1:0] rd_job_ready;

assign rd_job[0] = mem_req_t'(fetch_fifo_m_data);
assign rd_job[1] = eng_rd_req;
assign fetch_fifo_m_ready = rd_job_ready[0];
assign eng_rd_req_ready = rd_job_ready[1];

// ---------------------------------------------------------------------------
// DMA client
// ---------------------------------------------------------------------------

telconic_axis_if #(.DATA_W(NET_W), .KEEP_EN(1), .LAST_EN(1)) axis_sq_data(), axis_rd_rsp(), axis_wr();

telconic_dma_client #(
    .CNT_W(WR_CNT_W)
)
dma_client_inst (
    .clk(clk),
    .rst(rst),

    .dma_rd_desc_req(dma_rd_desc_req),
    .dma_rd_desc_sts(dma_rd_desc_sts),
    .dma_wr_desc_req(dma_wr_desc_req),
    .dma_wr_desc_sts(dma_wr_desc_sts),
    .dma_ram_wr(dma_ram_wr),
    .dma_ram_rd(dma_ram_rd),

    .s_rd_job(rd_job),
    .s_rd_job_discard({eng_rd_req_discard, 1'b0}),
    .s_rd_job_valid({eng_rd_req_valid, fetch_fifo_m_valid}),
    .s_rd_job_ready(rd_job_ready),
    .m_axis_rd_sq(axis_sq_data),
    .m_axis_rd_rsp(axis_rd_rsp),

    .s_wr_job(wr_job),
    .s_wr_job_discard(wr_job_discard),
    .s_wr_job_valid(wr_job_valid),
    .s_wr_job_ready(wr_job_ready),
    .s_axis_wr(axis_wr),

    .s_wq_addr(wq_rd_addr),
    .s_wq_len(wq_rd_len),
    .s_wq_slot(wq_rd_slot),
    .s_wq_valid(wq_rd_valid),
    .s_wq_ready(wq_rd_ready),
    .wq_sts_valid(wq_sts_valid),
    .wq_sts_slot(wq_sts_slot),
    .wq_sts_error(wq_sts_error),
    .wq_ram_slot(wq_ram_slot),
    .wq_ram_data(wq_ram_data),

    .s_cqe_addr(cqe_addr),
    .s_cqe_data(cqe_data),
    .s_cqe_valid(cqe_valid),
    .s_cqe_ready(cqe_ready),
    .cqe_done(cqe_done),

    .wr_done_cnt(wr_done_cnt),

    .stat_rd_err(stat_dma_rd_err),
    .stat_wr_err(stat_dma_wr_err),
    .stat_wr_trunc(stat_dma_wr_trunc)
);

// ---------------------------------------------------------------------------
// Completions wait until the payload received before them is in host memory
// ---------------------------------------------------------------------------

telconic_cq_fence #(
    .CNT_W(WR_CNT_W)
)
cq_fence_inst (
    .clk(clk),
    .rst(rst),
    .wr_req_cnt(wr_req_cnt),
    .wr_done_cnt(wr_done_cnt),
    .rd_done(wr_job_raw_valid && wr_job_raw_ready && wr_job_raw.rd_done),
    .s_cq(eng_cq),
    .s_cq_valid(eng_cq_valid),
    .s_cq_ready(eng_cq_ready),
    .m_cq(fence_cq),
    .m_cq_valid(fence_cq_valid),
    .m_cq_ready(fence_cq_ready)
);

telconic_cq_host
cq_host_inst (
    .clk(clk),
    .rst(rst),
    .cfg_we(cq_cfg_we),
    .cfg_addr(cq_cfg_addr),
    .map_we(cq_map_we),
    .cfg_data(cq_cfg_data),
    .stat(cq_stat),
    .s_cq(fence_cq),
    .s_cq_valid(fence_cq_valid),
    .s_cq_ready(fence_cq_ready),
    .m_cq(cq),
    .m_cq_valid(cq_valid),
    .m_cq_ready(cq_ready),
    .m_wr_addr(cqe_addr),
    .m_wr_data(cqe_data),
    .m_wr_valid(cqe_valid),
    .m_wr_ready(cqe_ready),
    .wr_done(cqe_done),
    .irq_num(host_irq_num),
    .irq_valid(host_irq_valid),
    .irq_ready(host_irq_ready),
    .stat_lost(stat_cq_lost)
);

// ---------------------------------------------------------------------------
// Retransmission buffer
// ---------------------------------------------------------------------------

rt_cmd_t rt_wr_cmd, rt_rd_cmd;
logic    rt_wr_cmd_valid, rt_wr_cmd_ready, rt_rd_cmd_valid, rt_rd_cmd_ready;

telconic_axis_if #(.DATA_W(NET_W), .KEEP_EN(1), .LAST_EN(1)) axis_rt_wr(), axis_rt_rd();

telconic_retrans_mem #(
    .SLOT_W(RT_SLOT_W)
)
retrans_inst (
    .clk(clk),
    .rst(rst),
    .s_wr_cmd(rt_wr_cmd),
    .s_wr_cmd_valid(rt_wr_cmd_valid),
    .s_wr_cmd_ready(rt_wr_cmd_ready),
    .s_axis_wr(axis_rt_wr),
    .s_rd_cmd(rt_rd_cmd),
    .s_rd_cmd_valid(rt_rd_cmd_valid),
    .s_rd_cmd_ready(rt_rd_cmd_ready),
    .m_axis_rd(axis_rt_rd)
);

// ---------------------------------------------------------------------------
// Congestion control between the network and the engine
// ---------------------------------------------------------------------------

telconic_axis_if #(.DATA_W(NET_W), .KEEP_EN(1), .LAST_EN(1), .USER_EN(1), .USER_W(1)) eng_rx(), eng_tx();

telconic_cc #(
    .CC_W(CC_W)
)
cc_inst (
    .clk(clk),
    .rst(rst),

    .s_axis_net_rx(s_axis_net_rx),
    .m_axis_eng_rx(eng_rx),
    .s_axis_eng_tx(eng_tx),
    .m_axis_net_tx(m_axis_net_tx),

    .qp_conn(qp_conn),
    .qp_conn_fire(qp_conn_valid && qp_conn_ready),

    .tick_us(tick_us_reg),
    .cfg(cc_cfg),
    .net_cfg(net_cfg),

    .stat_sel(cc_stat_sel),
    .stat_rc(cc_stat_rc),
    .stat_rt(cc_stat_rt),
    .stat_alpha(cc_stat_alpha),
    .stat_active(cc_stat_active),

    .stat_ce_rx(stat_ce_rx),
    .stat_cnp_rx(stat_cnp_rx),
    .stat_cnp_tx(stat_cnp_tx),
    .stat_cnp_suppressed(stat_cnp_suppressed),
    .stat_pacer_stall(stat_pacer_stall)
);

// ---------------------------------------------------------------------------
// RoCE engine
// ---------------------------------------------------------------------------

telconic_roce_engine
engine_inst (
    .clk(clk),
    .rst(rst),

    .s_axis_rx(eng_rx),
    .m_axis_tx(eng_tx),

    .s_qp_ctx(qp_ctx),
    .s_qp_ctx_valid(qp_ctx_valid),
    .s_qp_ctx_ready(qp_ctx_ready),
    .s_qp_conn(qp_conn),
    .s_qp_conn_valid(qp_conn_valid),
    .s_qp_conn_ready(qp_conn_ready),
    .s_sq(sq),
    .s_sq_valid(sq_valid && (!sq_needs_fetch || fetch_fifo_s_ready)),
    .s_sq_ready(eng_sq_ready),
    .s_rq(rq),
    .s_rq_valid(rq_valid),
    .s_rq_ready(rq_ready),
    .rq_room(rq_room),
    .m_cq(eng_cq),
    .m_cq_valid(eng_cq_valid),
    .m_cq_ready(eng_cq_ready),

    .s_axis_sq_data(axis_sq_data),
    .m_rd_req(eng_rd_req_raw),
    .m_rd_req_valid(eng_rd_req_raw_valid),
    .m_rd_req_ready(eng_rd_req_raw_ready),
    .s_axis_rd_rsp(axis_rd_rsp),
    .m_wr_req(wr_job_raw),
    .m_wr_req_valid(wr_job_raw_valid),
    .m_wr_req_ready(wr_job_raw_ready),
    .m_axis_wr(axis_wr),

    .m_rt_wr_cmd(rt_wr_cmd),
    .m_rt_wr_cmd_valid(rt_wr_cmd_valid),
    .m_rt_wr_cmd_ready(rt_wr_cmd_ready),
    .m_axis_rt_wr(axis_rt_wr),
    .m_rt_rd_cmd(rt_rd_cmd),
    .m_rt_rd_cmd_valid(rt_rd_cmd_valid),
    .m_rt_rd_cmd_ready(rt_rd_cmd_ready),
    .s_axis_rt_rd(axis_rt_rd),

    .local_ip(net_cfg.local_ip),
    .local_ip6(net_cfg.local_ip6),
    .retry_cfg(retry_cfg),
    .qp_err(qp_err),
    .engine_present(engine_present),
    .stat_ibv_rx(stat_ibv_rx),
    .stat_ibv_tx(stat_ibv_tx),
    .stat_crc_drop(stat_crc_drop),
    .stat_psn_drop(stat_psn_drop),
    .stat_retrans(stat_retrans),
    .stat_rq_post_refused(stat_rq_post_refused),
    .stat_rq_no_buf(stat_rq_no_buf),
    .stat_rx_unsupported(stat_rx_unsupported),
    .stat_rq_len_err(stat_rq_len_err),
    .stat_rx_stall_drop(stat_rx_stall_drop),
    .stat_qp_failed(stat_qp_failed)
);

endmodule

`resetall
