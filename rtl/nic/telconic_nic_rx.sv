// SPDX-License-Identifier: CERN-OHL-S-2.0
// telconic: derived from taxi/src/cndm/rtl/cndm_micro_rx.sv (renamed). Original notices kept below.
/*

Copyright (c) 2025 FPGA Ninja, LLC

Authors:
- Alex Forencich

*/

`resetall
`timescale 1ns / 1ps
`default_nettype none

/*
 * telconic NIC receive datapath
 *
 * Packets move through a ring of SLOT_CNT slots, each with its own SLOT_SIZE
 * bytes of buffer RAM.  Host writes may finish in any order; descriptors are
 * used, and completions are returned, in receive order.
 *
 * Packets are truncated to SLOT_SIZE, and dropped if no descriptor is available.
 *
 * Completions carry a checksum for software to verify TCP, UDP and others:
 *
 *   [0]      checksum valid, clear if the packet was truncated to SLOT_SIZE
 *   [31:16]  one's complement sum of the 16-bit big-endian words after the
 *            14 byte Ethernet header, not inverted, including any padding
 */
module telconic_nic_rx #(
    parameter WQN_W = 5,

    // Packets in flight (power of 2)
    parameter SLOT_CNT = 8,
    // Buffer size per packet (power of 2)
    parameter SLOT_SIZE = 4096,

    parameter logic PTP_TS_EN = 1'b1,
    parameter logic PTP_TS_FMT_TOD = 1'b0
)
(
    input  wire logic              clk,
    input  wire logic              rst,

    /*
     * PTP
     */
    input  wire logic              ptp_clk = 1'b0,
    input  wire logic              ptp_rst = 1'b0,
    input  wire logic              ptp_td_sdi = 1'b0,

    /*
     * DMA
     */
    telconic_dma_desc_if.req_src       dma_wr_desc_req,
    telconic_dma_desc_if.sts_snk       dma_wr_desc_sts,
    telconic_dma_ram_if.rd_slv         dma_ram_rd,

    telconic_axis_if.snk               rx_data,
    input  wire logic [WQN_W-1:0]  rx_queue,
    telconic_axis_if.src               m_axis_desc_req,
    telconic_axis_if.snk               s_axis_desc,
    telconic_axis_if.src               m_axis_cpl,

    /*
     * Status, one-cycle pulses
     */
    output wire logic              stat_no_desc,
    output wire logic              stat_oversize,
    output wire logic              stat_buf_short
);

localparam RAM_ADDR_W = 16;

localparam SLOT_AW = $clog2(SLOT_CNT);
localparam CL_SLOT_SIZE = $clog2(SLOT_SIZE);

// check configuration
if (SLOT_CNT < 2 || 2**SLOT_AW != SLOT_CNT || 2**CL_SLOT_SIZE != SLOT_SIZE)
    $fatal(0, "Error: SLOT_CNT and SLOT_SIZE must be powers of 2 (instance %m)");

if (SLOT_AW+CL_SLOT_SIZE > RAM_ADDR_W || SLOT_AW+CL_SLOT_SIZE > dma_wr_desc_req.SRC_ADDR_W)
    $fatal(0, "Error: RAM address width not sufficient for packet slots (instance %m)");

if (dma_wr_desc_req.TAG_W < SLOT_AW)
    $fatal(0, "Error: DMA tag width not sufficient for packet slots (instance %m)");

typedef enum logic [2:0] {
    QTYPE_EQ,
    QTYPE_CQ,
    QTYPE_SQ,
    QTYPE_RQ
} qtype_t;

telconic_dma_desc_if #(
    .SRC_ADDR_W(RAM_ADDR_W),
    .SRC_SEL_EN(1'b0),
    .SRC_ASID_EN(1'b0),
    .DST_ADDR_W(RAM_ADDR_W),
    .DST_SEL_EN(1'b0),
    .DST_ASID_EN(1'b0),
    .IMM_EN(1'b0),
    .LEN_W(16),
    .TAG_W(SLOT_AW),
    .ID_EN(0),
    .DEST_EN(0),
    .USER_EN(1),
    .USER_W(rx_data.USER_W)
) dma_desc();

// slot ring pointers, in the order a packet passes them
logic [SLOT_AW+1-1:0] slot_start_ptr_reg = '0;  // buffer given to stream sink
logic [SLOT_AW+1-1:0] slot_frame_ptr_reg = '0;  // frame received
logic [SLOT_AW+1-1:0] slot_req_ptr_reg = '0;    // descriptor requested
logic [SLOT_AW+1-1:0] slot_desc_ptr_reg = '0;   // descriptor stored
logic [SLOT_AW+1-1:0] slot_write_ptr_reg = '0;  // host write issued (or frame dropped)
logic [SLOT_AW+1-1:0] slot_finish_ptr_reg = '0; // completion sent, slot free

// timestamps arrive in receive order, one or more cycles after the frame
logic [SLOT_AW-1:0] slot_ts_idx_reg = '0;

wire [SLOT_AW-1:0] slot_start_idx = slot_start_ptr_reg[SLOT_AW-1:0];
wire [SLOT_AW-1:0] slot_desc_idx = slot_desc_ptr_reg[SLOT_AW-1:0];
wire [SLOT_AW-1:0] slot_write_idx = slot_write_ptr_reg[SLOT_AW-1:0];
wire [SLOT_AW-1:0] slot_finish_idx = slot_finish_ptr_reg[SLOT_AW-1:0];

logic [SLOT_CNT-1:0] slot_done_reg = '0;
logic [SLOT_CNT-1:0] slot_drop_reg = '0;
logic [15:0] slot_len_reg[SLOT_CNT] = '{default: '0};
logic [63:0] slot_addr_reg[SLOT_CNT] = '{default: '0};
logic [15:0] slot_buf_len_reg[SLOT_CNT] = '{default: '0};
logic [m_axis_cpl.DEST_W-1:0] slot_cqn_reg[SLOT_CNT] = '{default: '0};
logic [95:0] slot_ts_reg[SLOT_CNT] = '{default: '0};
logic [15:0] slot_csum_reg[SLOT_CNT] = '{default: '0};
logic [SLOT_CNT-1:0] slot_csum_ok_reg = '0;

// sums are ready a few cycles after the end of the frame, long before the
// descriptor for it has been read; the first index is one frame ahead or equal
logic [SLOT_AW-1:0] slot_last_idx_reg = '0;
logic [SLOT_AW-1:0] slot_csum_idx_reg = '0;

// frames longer than SLOT_BEATS beats do not fit in a slot
localparam SLOT_BEATS = SLOT_SIZE/rx_data.KEEP_W;

logic [$clog2(SLOT_BEATS+1)-1:0] beat_cnt_reg = '0;

logic stat_no_desc_reg = 1'b0;
logic stat_oversize_reg = 1'b0;
logic stat_buf_short_reg = 1'b0;

assign stat_no_desc = stat_no_desc_reg;
assign stat_oversize = stat_oversize_reg;
assign stat_buf_short = stat_buf_short_reg;

logic m_axis_desc_req_tvalid_reg = 1'b0;
logic [WQN_W-1:0] m_axis_desc_req_tdest_reg = '0;
logic [2:0] m_axis_desc_req_tuser_reg = '0;

assign m_axis_desc_req.tdata = '0;
assign m_axis_desc_req.tkeep = '0;
assign m_axis_desc_req.tstrb = '0;
assign m_axis_desc_req.tlast = 1'b1;
assign m_axis_desc_req.tvalid = m_axis_desc_req_tvalid_reg;
assign m_axis_desc_req.tid = '0;
assign m_axis_desc_req.tdest = m_axis_desc_req_tdest_reg;
assign m_axis_desc_req.tuser = m_axis_desc_req_tuser_reg;

wire [95:0] rx_ptp_ts;
wire rx_ptp_ts_valid;

if (PTP_TS_EN) begin

    if (PTP_TS_FMT_TOD) begin

        assign rx_ptp_ts = dma_desc.sts_user[dma_desc.USER_W-1:1];
        assign rx_ptp_ts_valid = dma_desc.sts_valid;

    end else begin

        telconic_axis_if #(
            .DATA_W(48),
            .KEEP_EN(0),
            .KEEP_W(1),
            .STRB_EN(0),
            .LAST_EN(0),
            .ID_EN(0),
            .DEST_EN(0),
            .USER_EN(1),
            .USER_W(1)
        ) ptp_ts_rel();

        assign ptp_ts_rel.tdata = dma_desc.sts_user[dma_desc.USER_W-1:1];
        assign ptp_ts_rel.tuser = dma_desc.sts_user[0];
        assign ptp_ts_rel.tvalid = dma_desc.sts_valid;

        telconic_axis_if #(
            .DATA_W(96),
            .KEEP_EN(0),
            .KEEP_W(1),
            .STRB_EN(0),
            .LAST_EN(0),
            .ID_EN(0),
            .DEST_EN(0),
            .USER_EN(1),
            .USER_W(1)
        ) ptp_ts_tod();

        assign rx_ptp_ts = ptp_ts_tod.tdata;
        assign rx_ptp_ts_valid = ptp_ts_tod.tvalid;

        telconic_ptp_td_rel2tod #(
            .TS_FNS_W(16),
            // widths of ptp_ts_rel as numbers: xelab 2026.1 crashes on
            // ptp_ts_rel.DATA_W here
            .TS_REL_NS_W(48-16),
            .TS_TOD_S_W(48),
            .TS_REL_W(48),
            .TS_TOD_W(96),
            .TD_SDI_PIPELINE(2)
        )
        rel2tod_inst (
            .clk(clk),
            .rst(rst),

            /*
            * PTP clock interface
            */
            .ptp_clk(ptp_clk),
            .ptp_rst(ptp_rst),
            .ptp_td_sdi(ptp_td_sdi),

            /*
            * Timestamp conversion
            */
            .s_axis_ts_rel(ptp_ts_rel),
            .m_axis_ts_tod(ptp_ts_tod)
        );

    end

end else begin

    assign rx_ptp_ts = '0;
    assign rx_ptp_ts_valid = 1'b0;

end

localparam ETH_HDR_LEN = 14;

wire [15:0] rx_csum;
wire rx_csum_valid;

telconic_nic_csum #(
    .DATA_W(rx_data.DATA_W),
    .START_W(8)
)
rx_csum_inst (
    .clk(clk),
    .rst(rst),
    .start(8'(ETH_HDR_LEN)),
    .data(rx_data.tdata),
    .keep(rx_data.tkeep),
    .last(rx_data.tlast),
    .valid(rx_data.tvalid && rx_data.tready),
    .sum(rx_csum),
    .sum_valid(rx_csum_valid)
);

always_ff @(posedge clk) begin
    m_axis_desc_req_tvalid_reg <= m_axis_desc_req_tvalid_reg && !m_axis_desc_req.tready;

    // a slot is waiting for every requested descriptor
    s_axis_desc.tready <= 1'b1;

    dma_wr_desc_req.req_src_sel <= '0;
    dma_wr_desc_req.req_src_asid <= '0;
    dma_wr_desc_req.req_dst_sel <= '0;
    dma_wr_desc_req.req_dst_asid <= '0;
    dma_wr_desc_req.req_imm <= '0;
    dma_wr_desc_req.req_imm_en <= '0;
    dma_wr_desc_req.req_id <= '0;
    dma_wr_desc_req.req_dest <= '0;
    dma_wr_desc_req.req_user <= '0;
    dma_wr_desc_req.req_valid <= dma_wr_desc_req.req_valid && !dma_wr_desc_req.req_ready;

    dma_desc.req_src_addr <= '0;
    dma_desc.req_src_sel <= '0;
    dma_desc.req_src_asid <= '0;
    dma_desc.req_dst_sel <= '0;
    dma_desc.req_dst_asid <= '0;
    dma_desc.req_imm <= '0;
    dma_desc.req_imm_en <= '0;
    dma_desc.req_len <= 16'(SLOT_SIZE);
    dma_desc.req_id <= '0;
    dma_desc.req_dest <= '0;
    dma_desc.req_user <= '0;
    dma_desc.req_valid <= dma_desc.req_valid && !dma_desc.req_ready;

    m_axis_cpl.tkeep <= '0;
    m_axis_cpl.tid <= '0;
    m_axis_cpl.tuser <= '0;
    m_axis_cpl.tlast <= 1'b1;
    m_axis_cpl.tvalid <= m_axis_cpl.tvalid && !m_axis_cpl.tready;

    stat_no_desc_reg <= 1'b0;
    stat_oversize_reg <= 1'b0;
    stat_buf_short_reg <= 1'b0;

    // detect frames that the stream sink truncates
    if (rx_data.tvalid && rx_data.tready) begin
        if (rx_data.tlast) begin
            beat_cnt_reg <= '0;
            stat_oversize_reg <= beat_cnt_reg == SLOT_BEATS;
            slot_csum_ok_reg[slot_last_idx_reg] <= beat_cnt_reg != SLOT_BEATS;
            slot_last_idx_reg <= slot_last_idx_reg + 1;
        end else if (beat_cnt_reg != SLOT_BEATS) begin
            beat_cnt_reg <= beat_cnt_reg + 1;
        end
    end

    // hand free buffers to the stream sink
    if ((slot_start_ptr_reg ^ slot_finish_ptr_reg) != {1'b1, {SLOT_AW{1'b0}}} && (!dma_desc.req_valid || dma_desc.req_ready)) begin
        dma_desc.req_dst_addr <= RAM_ADDR_W'({slot_start_idx, {CL_SLOT_SIZE{1'b0}}});
        dma_desc.req_tag <= slot_start_idx;
        dma_desc.req_valid <= 1'b1;

        slot_done_reg[slot_start_idx] <= 1'b0;
        slot_drop_reg[slot_start_idx] <= 1'b0;

        slot_start_ptr_reg <= slot_start_ptr_reg + 1;
    end

    // store frame length and timestamp; the sink finishes frames in order
    if (dma_desc.sts_valid) begin
        slot_len_reg[dma_desc.sts_tag] <= dma_desc.sts_len;
        slot_frame_ptr_reg <= slot_frame_ptr_reg + 1;
    end

    if (rx_csum_valid) begin
        slot_csum_reg[slot_csum_idx_reg] <= rx_csum;
        slot_csum_idx_reg <= slot_csum_idx_reg + 1;
    end

    if (rx_ptp_ts_valid) begin
        slot_ts_reg[slot_ts_idx_reg] <= rx_ptp_ts;
        slot_ts_idx_reg <= slot_ts_idx_reg + 1;
    end

    // request one descriptor per received frame
    if (slot_req_ptr_reg != slot_frame_ptr_reg && (!m_axis_desc_req_tvalid_reg || m_axis_desc_req.tready)) begin
        m_axis_desc_req_tvalid_reg <= 1'b1;
        m_axis_desc_req_tdest_reg <= rx_queue;
        m_axis_desc_req_tuser_reg <= QTYPE_RQ;

        slot_req_ptr_reg <= slot_req_ptr_reg + 1;
    end

    // store descriptors, which arrive in request order
    if (s_axis_desc.tvalid && s_axis_desc.tready) begin
        slot_addr_reg[slot_desc_idx] <= s_axis_desc.tdata[127:64];
        slot_buf_len_reg[slot_desc_idx] <= s_axis_desc.tdata[47:32];
        slot_cqn_reg[slot_desc_idx] <= s_axis_desc.tdest; // CQN
        slot_drop_reg[slot_desc_idx] <= s_axis_desc.tuser[0]; // failed to read desc
        stat_no_desc_reg <= s_axis_desc.tuser[0];

        slot_desc_ptr_reg <= slot_desc_ptr_reg + 1;
    end

    // write packet data to host
    if (slot_write_ptr_reg != slot_desc_ptr_reg && (!dma_wr_desc_req.req_valid || dma_wr_desc_req.req_ready)) begin
        dma_wr_desc_req.req_src_addr <= RAM_ADDR_W'({slot_write_idx, {CL_SLOT_SIZE{1'b0}}});
        dma_wr_desc_req.req_dst_addr <= slot_addr_reg[slot_write_idx];
        if (slot_len_reg[slot_write_idx] > slot_buf_len_reg[slot_write_idx]) begin
            dma_wr_desc_req.req_len <= 20'(slot_buf_len_reg[slot_write_idx]);
            stat_buf_short_reg <= !slot_drop_reg[slot_write_idx];
        end else begin
            dma_wr_desc_req.req_len <= 20'(slot_len_reg[slot_write_idx]);
        end
        dma_wr_desc_req.req_tag <= slot_write_idx;
        dma_wr_desc_req.req_valid <= !slot_drop_reg[slot_write_idx];

        slot_write_ptr_reg <= slot_write_ptr_reg + 1;
    end

    if (dma_wr_desc_sts.sts_valid) begin
        slot_done_reg[dma_wr_desc_sts.sts_tag[SLOT_AW-1:0]] <= 1'b1;
    end

    // return completions in order
    if (slot_finish_ptr_reg != slot_write_ptr_reg) begin
        if (slot_drop_reg[slot_finish_idx]) begin
            // no descriptor, drop frame
            slot_finish_ptr_reg <= slot_finish_ptr_reg + 1;
        end else if (slot_done_reg[slot_finish_idx] && (!m_axis_cpl.tvalid || m_axis_cpl.tready)) begin
            m_axis_cpl.tdata <= '0;
            m_axis_cpl.tdata[0]       <= slot_csum_ok_reg[slot_finish_idx];
            m_axis_cpl.tdata[31:16]   <= slot_csum_reg[slot_finish_idx];
            m_axis_cpl.tdata[47:32]   <= slot_len_reg[slot_finish_idx];
            m_axis_cpl.tdata[127:112] <= slot_ts_reg[slot_finish_idx][63:48]; // sec
            m_axis_cpl.tdata[95:64]   <= slot_ts_reg[slot_finish_idx][47:16]; // ns
            m_axis_cpl.tdata[111:96]  <= slot_ts_reg[slot_finish_idx][15:0];  // fns
            m_axis_cpl.tdest <= slot_cqn_reg[slot_finish_idx]; // CQN
            m_axis_cpl.tvalid <= 1'b1;

            slot_finish_ptr_reg <= slot_finish_ptr_reg + 1;
        end
    end

    if (rst) begin
        slot_start_ptr_reg <= '0;
        slot_frame_ptr_reg <= '0;
        slot_req_ptr_reg <= '0;
        slot_desc_ptr_reg <= '0;
        slot_write_ptr_reg <= '0;
        slot_finish_ptr_reg <= '0;
        slot_ts_idx_reg <= '0;
        slot_last_idx_reg <= '0;
        slot_csum_idx_reg <= '0;
        slot_done_reg <= '0;
        slot_drop_reg <= '0;
        beat_cnt_reg <= '0;
        stat_no_desc_reg <= 1'b0;
        stat_oversize_reg <= 1'b0;
        stat_buf_short_reg <= 1'b0;

        m_axis_desc_req_tvalid_reg <= 1'b0;
        s_axis_desc.tready <= 1'b0;
        dma_wr_desc_req.req_valid <= 1'b0;
        dma_desc.req_valid <= 1'b0;
        m_axis_cpl.tvalid <= 1'b0;
    end
end

telconic_dma_ram_if #(
    .SEGS(dma_ram_rd.SEGS),
    .SEG_ADDR_W(dma_ram_rd.SEG_ADDR_W),
    .SEG_DATA_W(dma_ram_rd.SEG_DATA_W),
    .SEG_BE_W(dma_ram_rd.SEG_BE_W)
) dma_ram_wr();

telconic_dma_psdpram #(
    .SIZE(SLOT_CNT*SLOT_SIZE),
    .PIPELINE(2)
)
ram_inst (
    .clk(clk),
    .rst(rst),

    /*
     * Write port
     */
    .dma_ram_wr(dma_ram_wr),

    /*
     * Read port
     */
    .dma_ram_rd(dma_ram_rd)
);

telconic_dma_client_axis_sink
dma_inst (
    .clk(clk),
    .rst(rst),

    /*
     * DMA descriptor
     */
    .desc_req(dma_desc),
    .desc_sts(dma_desc),

    /*
     * AXI stream write data input
     */
    .s_axis_wr_data(rx_data),

    /*
     * RAM interface
     */
    .dma_ram_wr(dma_ram_wr),

    /*
     * Configuration
     */
    .enable(1),
    .abort(0)
);


endmodule

`resetall
