// SPDX-License-Identifier: CERN-OHL-S-2.0
// telconic: derived from taxi/src/cndm/rtl/cndm_micro_cpl_wr.sv (renamed). Original notices kept below.
/*

Copyright (c) 2026 FPGA Ninja, LLC

Authors:
- Alex Forencich

*/

`resetall
`timescale 1ns / 1ps
`default_nettype none

/*
 * telconic NIC completion write module
 *
 * Up to SLOT_CNT completions/events are in flight.  Queue entries are assigned
 * in input order; notifications are sent in the same order, after the entry has
 * been written to the host.
 */
module telconic_nic_cpl_wr #(
    parameter CQN_W = 5,
    parameter logic IS_CQ = 1'b1,
    parameter logic IS_EQ = 1'b0,
    parameter logic CQ_IRQ = IS_CQ,
    // Completion writes in flight (power of 2)
    parameter SLOT_CNT = 8
)
(
    input  wire logic         clk,
    input  wire logic         rst,

    /*
     * Control register interface
     */
    telconic_axil_if.wr_slv       s_axil_ctrl_wr,
    telconic_axil_if.rd_slv       s_axil_ctrl_rd,

    /*
     * Datapath control register interface
     */
    telconic_apb_if.slv           s_apb_dp_ctrl,

    /*
     * DMA
     */
    telconic_dma_desc_if.req_src  dma_wr_desc_req,
    telconic_dma_desc_if.sts_snk  dma_wr_desc_sts,
    telconic_dma_ram_if.rd_slv    dma_ram_rd,

    /*
     * Interrupts
     */
    telconic_axis_if.src          m_axis_irq,

    /*
     * Completion input
     */
    telconic_axis_if.snk          s_axis_cpl,

    /*
     * Event input
     */
    telconic_axis_if.snk          s_axis_event,

    /*
     * Event output
     */
    telconic_axis_if.src          m_axis_event,

    /*
     * Status, one-cycle pulses: entry lost, queue full or disabled
     */
    output wire logic         stat_cpl_drop,
    output wire logic         stat_event_drop
);

localparam DMA_ADDR_W = dma_wr_desc_req.DST_ADDR_W;

localparam IRQN_W = m_axis_irq.DATA_W;

localparam SLOT_AW = $clog2(SLOT_CNT);

if (SLOT_CNT < 2 || 2**SLOT_AW != SLOT_CNT)
    $fatal(0, "Error: SLOT_CNT must be a power of 2 (instance %m)");

if (dma_wr_desc_req.TAG_W < SLOT_AW)
    $fatal(0, "Error: DMA tag width not sufficient for completion slots (instance %m)");

typedef enum logic [2:0] {
    QTYPE_EQ,
    QTYPE_CQ,
    QTYPE_SQ,
    QTYPE_RQ
} qtype_t;

logic [CQN_W-1:0]       cq_req_cqn_reg = '0;
logic [2:0]             cq_req_qtype_reg = '0;
logic [SLOT_AW-1:0]     cq_req_tag_reg = '0;
logic                   cq_req_valid_reg = 1'b0;
logic                   cq_req_ready;
logic [DMA_ADDR_W-1:0]  cq_rsp_addr;
logic                   cq_rsp_phase_tag;
logic                   cq_rsp_error;
logic [SLOT_AW-1:0]     cq_rsp_tag;
logic                   cq_rsp_valid;
logic                   cq_rsp_ready_reg = 1'b0;

logic [CQN_W-1:0]       notify_req_qn_reg = '0;
logic                   notify_req_valid_reg = 1'b0;
logic                   notify_req_ready;

telconic_nic_queue_state #(
    .QN_W(CQN_W),
    .DQN_W(IRQN_W),
    .TAG_W(SLOT_AW),
    .IS_CQ(IS_CQ || !IS_EQ),
    .IS_EQ(IS_EQ),
    .CQ_IRQ(CQ_IRQ),
    .QTYPE_EN(IS_CQ && IS_EQ),
    .QE_SIZE(16),
    .DMA_ADDR_W(DMA_ADDR_W)
)
cq_mgr_inst (
    .clk(clk),
    .rst(rst),

    /*
     * Control register interface
     */
    .s_axil_ctrl_wr(s_axil_ctrl_wr),
    .s_axil_ctrl_rd(s_axil_ctrl_rd),

    /*
     * Datapath control register interface
     */
    .s_apb_dp_ctrl(s_apb_dp_ctrl),

    /*
     * Queue management interface
     */
    .req_qn(cq_req_cqn_reg),
    .req_qtype(cq_req_qtype_reg),
    .req_tag(cq_req_tag_reg),
    .req_valid(cq_req_valid_reg),
    .req_ready(cq_req_ready),
    .rsp_qn(),
    .rsp_dqn(),
    .rsp_addr(cq_rsp_addr),
    .rsp_phase_tag(cq_rsp_phase_tag),
    .rsp_error(cq_rsp_error),
    .rsp_tag(cq_rsp_tag),
    .rsp_valid(cq_rsp_valid),
    .rsp_ready(cq_rsp_ready_reg),

    /*
     * Notification interface
     */
    .notify_req_qn(notify_req_qn_reg),
    .notify_req_valid(notify_req_valid_reg),
    .notify_req_ready(notify_req_ready),

    /*
     * Interrupts
     */
    .m_axis_irq(m_axis_irq),

    /*
     * Event output
     */
    .m_axis_event(m_axis_event)
);

logic [SLOT_AW+1-1:0] slot_start_ptr_reg = '0;
logic [SLOT_AW+1-1:0] slot_finish_ptr_reg = '0;

wire [SLOT_AW-1:0] slot_start_idx = slot_start_ptr_reg[SLOT_AW-1:0];
wire [SLOT_AW-1:0] slot_finish_idx = slot_finish_ptr_reg[SLOT_AW-1:0];

logic [SLOT_CNT-1:0] slot_done_reg = '0;
logic [SLOT_CNT-1:0] slot_drop_reg = '0;
logic [SLOT_CNT-1:0] slot_event_reg = '0;
logic [SLOT_CNT-1:0] slot_phase_tag_reg = '0;
logic [126:0] slot_data_reg[SLOT_CNT] = '{default: '0};
logic [CQN_W-1:0] slot_qn_reg[SLOT_CNT] = '{default: '0};

logic stat_cpl_drop_reg = 1'b0;
logic stat_event_drop_reg = 1'b0;

assign stat_cpl_drop = stat_cpl_drop_reg;
assign stat_event_drop = stat_event_drop_reg;

wire slot_avail = (slot_start_ptr_reg ^ slot_finish_ptr_reg) != {1'b1, {SLOT_AW{1'b0}}};

// extract parameters
localparam SEGS = dma_ram_rd.SEGS;
localparam SEG_ADDR_W = dma_ram_rd.SEG_ADDR_W;
localparam SEG_DATA_W = dma_ram_rd.SEG_DATA_W;
localparam SEG_BE_W = dma_ram_rd.SEG_BE_W;

// one RAM row per slot
localparam CL_SLOT_SZ = $clog2(SEGS*SEG_BE_W);

if (SEGS*SEG_DATA_W < 128)
    $fatal(0, "Total segmented interface width must be at least 128 (instance %m)");

if (SEG_ADDR_W < SLOT_AW || dma_wr_desc_req.SRC_ADDR_W < SLOT_AW+CL_SLOT_SZ)
    $fatal(0, "Error: RAM address width not sufficient for completion slots (instance %m)");

always_ff @(posedge clk) begin
    s_axis_cpl.tready <= 1'b0;
    s_axis_event.tready <= 1'b0;

    dma_wr_desc_req.req_src_sel <= '0;
    dma_wr_desc_req.req_src_asid <= '0;
    dma_wr_desc_req.req_dst_sel <= '0;
    dma_wr_desc_req.req_dst_asid <= '0;
    dma_wr_desc_req.req_imm <= '0;
    dma_wr_desc_req.req_imm_en <= '0;
    dma_wr_desc_req.req_len <= 16;
    dma_wr_desc_req.req_id <= '0;
    dma_wr_desc_req.req_dest <= '0;
    dma_wr_desc_req.req_user <= '0;
    dma_wr_desc_req.req_valid <= dma_wr_desc_req.req_valid && !dma_wr_desc_req.req_ready;

    cq_req_valid_reg <= cq_req_valid_reg && !cq_req_ready;
    cq_rsp_ready_reg <= !dma_wr_desc_req.req_valid || dma_wr_desc_req.req_ready;

    notify_req_valid_reg <= notify_req_valid_reg && !notify_req_ready;

    // accept completions and events, request queue entry
    if (slot_avail && (!cq_req_valid_reg || cq_req_ready)) begin
        if (IS_EQ && s_axis_event.tvalid && !s_axis_event.tready) begin
            slot_data_reg[slot_start_idx] <= s_axis_event.tdata[126:0];
            slot_qn_reg[slot_start_idx] <= s_axis_event.tdest;
            cq_req_cqn_reg <= s_axis_event.tdest;
            cq_req_qtype_reg <= QTYPE_EQ;
            slot_event_reg[slot_start_idx] <= 1'b1;
            cq_req_valid_reg <= 1'b1;
            s_axis_event.tready <= 1'b1;
            slot_start_ptr_reg <= slot_start_ptr_reg + 1;
        end else if ((IS_CQ || !IS_EQ) && s_axis_cpl.tvalid && !s_axis_cpl.tready) begin
            slot_data_reg[slot_start_idx] <= s_axis_cpl.tdata[126:0];
            slot_qn_reg[slot_start_idx] <= s_axis_cpl.tdest;
            cq_req_cqn_reg <= s_axis_cpl.tdest;
            cq_req_qtype_reg <= QTYPE_CQ;
            slot_event_reg[slot_start_idx] <= 1'b0;
            cq_req_valid_reg <= 1'b1;
            s_axis_cpl.tready <= 1'b1;
            slot_start_ptr_reg <= slot_start_ptr_reg + 1;
        end

        cq_req_tag_reg <= slot_start_idx;
        slot_done_reg[slot_start_idx] <= 1'b0;
        slot_drop_reg[slot_start_idx] <= 1'b0;
    end

    stat_cpl_drop_reg <= 1'b0;
    stat_event_drop_reg <= 1'b0;

    // write entry to host
    if (cq_rsp_valid && cq_rsp_ready_reg) begin
        cq_rsp_ready_reg <= 1'b0;

        dma_wr_desc_req.req_src_addr <= {cq_rsp_tag, {CL_SLOT_SZ{1'b0}}};
        dma_wr_desc_req.req_dst_addr <= cq_rsp_addr;
        dma_wr_desc_req.req_tag <= cq_rsp_tag;
        dma_wr_desc_req.req_valid <= !cq_rsp_error;

        slot_phase_tag_reg[cq_rsp_tag] <= cq_rsp_phase_tag;
        // queue full or disabled, drop completion
        slot_drop_reg[cq_rsp_tag] <= cq_rsp_error;
        stat_cpl_drop_reg <= cq_rsp_error && !slot_event_reg[cq_rsp_tag];
        stat_event_drop_reg <= cq_rsp_error && slot_event_reg[cq_rsp_tag];
    end

    if (dma_wr_desc_sts.sts_valid) begin
        slot_done_reg[dma_wr_desc_sts.sts_tag[SLOT_AW-1:0]] <= 1'b1;
    end

    // notify in order
    if (slot_finish_ptr_reg != slot_start_ptr_reg) begin
        if (slot_drop_reg[slot_finish_idx]) begin
            slot_finish_ptr_reg <= slot_finish_ptr_reg + 1;
        end else if (slot_done_reg[slot_finish_idx] && (!notify_req_valid_reg || notify_req_ready)) begin
            notify_req_qn_reg <= slot_qn_reg[slot_finish_idx];
            notify_req_valid_reg <= 1'b1;
            slot_finish_ptr_reg <= slot_finish_ptr_reg + 1;
        end
    end

    if (rst) begin
        slot_start_ptr_reg <= '0;
        slot_finish_ptr_reg <= '0;
        slot_done_reg <= '0;
        slot_drop_reg <= '0;
        stat_cpl_drop_reg <= 1'b0;
        stat_event_drop_reg <= 1'b0;

        s_axis_cpl.tready <= 1'b0;
        s_axis_event.tready <= 1'b0;
        dma_wr_desc_req.req_valid <= 1'b0;
        cq_req_valid_reg <= 1'b0;
        cq_rsp_ready_reg <= 1'b0;
        notify_req_valid_reg <= 1'b0;
    end
end

for (genvar n = 0; n < SEGS; n = n + 1) begin

    wire [SLOT_AW-1:0] rd_slot_idx = dma_ram_rd.rd_cmd_addr[n][SLOT_AW-1:0];
    wire [SEGS-1:0][SEG_DATA_W-1:0] ram_data = (SEG_DATA_W*SEGS)'({slot_phase_tag_reg[rd_slot_idx], slot_data_reg[rd_slot_idx]});

    logic [0:0] rd_resp_valid_pipe_reg = '0;
    logic [SEG_DATA_W-1:0] rd_resp_data_pipe_reg[1];

    initial begin
        for (integer i = 0; i < 1; i = i + 1) begin
            rd_resp_data_pipe_reg[i] = '0;
        end
    end

    always_ff @(posedge clk) begin
        if (dma_ram_rd.rd_resp_ready[n]) begin
            rd_resp_valid_pipe_reg[0] <= 1'b0;
        end

        for (integer j = 0; j > 0; j = j - 1) begin
            if (dma_ram_rd.rd_resp_ready[n] || (1'(~rd_resp_valid_pipe_reg) >> j) != 0) begin
                rd_resp_valid_pipe_reg[j] <= rd_resp_valid_pipe_reg[j-1];
                rd_resp_data_pipe_reg[j] <= rd_resp_data_pipe_reg[j-1];
                rd_resp_valid_pipe_reg[j-1] <= 1'b0;
            end
        end

        if (dma_ram_rd.rd_cmd_valid[n] && dma_ram_rd.rd_cmd_ready[n]) begin
            rd_resp_valid_pipe_reg[0] <= 1'b1;
            rd_resp_data_pipe_reg[0] <= ram_data[n];
        end

        if (rst) begin
            rd_resp_valid_pipe_reg <= '0;
        end
    end

    assign dma_ram_rd.rd_cmd_ready[n] = dma_ram_rd.rd_resp_ready[n] || &rd_resp_valid_pipe_reg == 0;

    assign dma_ram_rd.rd_resp_valid[n] = rd_resp_valid_pipe_reg[0];
    assign dma_ram_rd.rd_resp_data[n] = rd_resp_data_pipe_reg[0];

end

endmodule

`resetall
