// SPDX-License-Identifier: CERN-OHL-S-2.0
// telconic: derived from taxi/src/cndm/rtl/cndm_micro_tx.sv (renamed). Original notices kept below.
/*

Copyright (c) 2025 FPGA Ninja, LLC

Authors:
- Alex Forencich

*/

`resetall
`timescale 1ns / 1ps
`default_nettype none

/*
 * telconic NIC transmit datapath
 *
 * Packets move through a ring of SLOT_CNT slots, each with its own SLOT_SIZE
 * bytes of buffer RAM.  Host reads may finish in any order; packets are
 * transmitted, and completions are returned, in descriptor order.
 *
 * Descriptor lengths above SLOT_SIZE are truncated to SLOT_SIZE.
 *
 * Descriptor bits [31:16] are a checksum command, see telconic_nic_tx_csum; 0
 * sends the packet as it is.  Truncated packets get no checksum.
 */
module telconic_nic_tx #(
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
    telconic_dma_desc_if.req_src       dma_rd_desc_req,
    telconic_dma_desc_if.sts_snk       dma_rd_desc_sts,
    telconic_dma_ram_if.wr_slv         dma_ram_wr,

    input  wire logic [WQN_W-1:0]  tx_queue,
    telconic_axis_if.src               m_axis_desc_req,
    telconic_axis_if.snk               s_axis_desc,
    telconic_axis_if.src               tx_data,
    telconic_axis_if.snk               tx_cpl,
    telconic_axis_if.src               m_axis_cpl,

    /*
     * Status, one-cycle pulse
     */
    output wire logic              stat_oversize
);

localparam RAM_ADDR_W = 16;

localparam SLOT_AW = $clog2(SLOT_CNT);
localparam CL_SLOT_SIZE = $clog2(SLOT_SIZE);

// check configuration
if (SLOT_CNT < 2 || 2**SLOT_AW != SLOT_CNT || 2**CL_SLOT_SIZE != SLOT_SIZE)
    $fatal(0, "Error: SLOT_CNT and SLOT_SIZE must be powers of 2 (instance %m)");

if (SLOT_AW+CL_SLOT_SIZE > RAM_ADDR_W || SLOT_AW+CL_SLOT_SIZE > dma_rd_desc_req.DST_ADDR_W)
    $fatal(0, "Error: RAM address width not sufficient for packet slots (instance %m)");

if (dma_rd_desc_req.TAG_W < SLOT_AW)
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
    .TAG_W(1),
    .ID_EN(0),
    .DEST_EN(0),
    .USER_EN(1),
    .USER_W(17)
) dma_desc();

// packet data with the checksum command in tuser[16:1]
telconic_axis_if #(
    .DATA_W(tx_data.DATA_W),
    .USER_EN(1),
    .USER_W(17)
) tx_data_int();

// slot ring pointers, in the order a packet passes them
logic [SLOT_AW+1-1:0] slot_desc_ptr_reg = '0;   // descriptor stored
logic [SLOT_AW+1-1:0] slot_read_ptr_reg = '0;   // host read issued
logic [SLOT_AW+1-1:0] slot_stream_ptr_reg = '0; // transmit started
logic [SLOT_AW+1-1:0] slot_ts_ptr_reg = '0;     // transmit completion received
logic [SLOT_AW+1-1:0] slot_finish_ptr_reg = '0; // completion sent, slot free

wire [SLOT_AW-1:0] slot_desc_idx = slot_desc_ptr_reg[SLOT_AW-1:0];
wire [SLOT_AW-1:0] slot_read_idx = slot_read_ptr_reg[SLOT_AW-1:0];
wire [SLOT_AW-1:0] slot_stream_idx = slot_stream_ptr_reg[SLOT_AW-1:0];
wire [SLOT_AW-1:0] slot_ts_idx = slot_ts_ptr_reg[SLOT_AW-1:0];
wire [SLOT_AW-1:0] slot_finish_idx = slot_finish_ptr_reg[SLOT_AW-1:0];

logic [SLOT_CNT-1:0] slot_data_valid_reg = '0;
logic [63:0] slot_addr_reg[SLOT_CNT] = '{default: '0};
logic [15:0] slot_len_reg[SLOT_CNT] = '{default: '0};
logic [15:0] slot_csum_cmd_reg[SLOT_CNT] = '{default: '0};
logic [m_axis_cpl.DEST_W-1:0] slot_cqn_reg[SLOT_CNT] = '{default: '0};
logic [95:0] slot_ts_reg[SLOT_CNT] = '{default: '0};

// slots in use or reserved by an outstanding descriptor request
logic [SLOT_AW+1-1:0] slot_rsvd_cnt_reg = '0;
// outstanding descriptor requests
logic [SLOT_AW+1-1:0] desc_req_cnt_reg = '0;
// last descriptor request failed; poll with one request at a time
logic desc_poll_reg = 1'b1;

logic stat_oversize_reg = 1'b0;

assign stat_oversize = stat_oversize_reg;

logic desc_req_start;
logic desc_done;
logic desc_error;
logic slot_finish;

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

wire [95:0] tx_cpl_ptp_ts;
wire tx_cpl_valid;

if (PTP_TS_EN) begin

    if (PTP_TS_FMT_TOD) begin

        assign tx_cpl_ptp_ts = tx_cpl.tdata;
        assign tx_cpl_valid = tx_cpl.tvalid;
        assign tx_cpl.tready = 1'b1;

    end else begin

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
        ) tx_cpl_tod();

        assign tx_cpl_ptp_ts = tx_cpl_tod.tdata;
        assign tx_cpl_valid = tx_cpl_tod.tvalid;

        telconic_ptp_td_rel2tod #(
            .TS_FNS_W(16),
            .TS_REL_NS_W(tx_cpl.DATA_W-16),
            .TS_TOD_S_W(48),
            .TS_REL_W(tx_cpl.DATA_W),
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
            .s_axis_ts_rel(tx_cpl),
            .m_axis_ts_tod(tx_cpl_tod)
        );

    end

end else begin

    assign tx_cpl_ptp_ts = '0;
    assign tx_cpl_valid = tx_cpl.tvalid;
    assign tx_cpl.tready = 1'b1;

end

// Slots are reserved before requesting descriptors, so descriptors can always
// be accepted and never block the descriptor path shared with RX
assign desc_req_start = (!m_axis_desc_req_tvalid_reg || m_axis_desc_req.tready)
    && slot_rsvd_cnt_reg != (SLOT_AW+1)'(SLOT_CNT)
    && (!desc_poll_reg || desc_req_cnt_reg == 0);
assign desc_done = s_axis_desc.tvalid && s_axis_desc.tready;
assign desc_error = desc_done && s_axis_desc.tuser[0];
assign slot_finish = slot_finish_ptr_reg != slot_ts_ptr_reg && (!m_axis_cpl.tvalid || m_axis_cpl.tready);

always_ff @(posedge clk) begin
    m_axis_desc_req_tvalid_reg <= m_axis_desc_req_tvalid_reg && !m_axis_desc_req.tready;

    s_axis_desc.tready <= 1'b1;

    dma_rd_desc_req.req_src_sel <= '0;
    dma_rd_desc_req.req_src_asid <= '0;
    dma_rd_desc_req.req_dst_sel <= '0;
    dma_rd_desc_req.req_dst_asid <= '0;
    dma_rd_desc_req.req_imm <= '0;
    dma_rd_desc_req.req_imm_en <= '0;
    dma_rd_desc_req.req_id <= '0;
    dma_rd_desc_req.req_dest <= '0;
    dma_rd_desc_req.req_user <= '0;
    dma_rd_desc_req.req_valid <= dma_rd_desc_req.req_valid && !dma_rd_desc_req.req_ready;

    dma_desc.req_src_sel <= '0;
    dma_desc.req_src_asid <= '0;
    dma_desc.req_dst_addr <= '0;
    dma_desc.req_dst_sel <= '0;
    dma_desc.req_dst_asid <= '0;
    dma_desc.req_imm <= '0;
    dma_desc.req_imm_en <= '0;
    dma_desc.req_tag <= '0; // transmitted in order, status not used
    dma_desc.req_id <= '0;
    dma_desc.req_dest <= '0;
    dma_desc.req_valid <= dma_desc.req_valid && !dma_desc.req_ready;

    m_axis_cpl.tkeep <= '0;
    m_axis_cpl.tid <= '0;
    m_axis_cpl.tuser <= '0;
    m_axis_cpl.tlast <= 1'b1;
    m_axis_cpl.tvalid <= m_axis_cpl.tvalid && !m_axis_cpl.tready;

    // request descriptors
    if (desc_req_start) begin
        m_axis_desc_req_tvalid_reg <= 1'b1;
        m_axis_desc_req_tdest_reg <= tx_queue;
        m_axis_desc_req_tuser_reg <= QTYPE_SQ;
    end

    desc_req_cnt_reg <= desc_req_cnt_reg + (SLOT_AW+1)'(desc_req_start) - (SLOT_AW+1)'(desc_done);
    slot_rsvd_cnt_reg <= slot_rsvd_cnt_reg + (SLOT_AW+1)'(desc_req_start) - (SLOT_AW+1)'(desc_error) - (SLOT_AW+1)'(slot_finish);

    stat_oversize_reg <= desc_done && !desc_error && s_axis_desc.tdata[47:32] > 16'(SLOT_SIZE);

    // store descriptors; a failed request does not use a slot
    if (desc_done) begin
        desc_poll_reg <= desc_error;

        slot_addr_reg[slot_desc_idx] <= s_axis_desc.tdata[127:64];
        if (s_axis_desc.tdata[47:32] > 16'(SLOT_SIZE)) begin
            slot_len_reg[slot_desc_idx] <= 16'(SLOT_SIZE);
            slot_csum_cmd_reg[slot_desc_idx] <= '0;
        end else begin
            slot_len_reg[slot_desc_idx] <= s_axis_desc.tdata[47:32];
            slot_csum_cmd_reg[slot_desc_idx] <= s_axis_desc.tdata[31:16];
        end
        slot_cqn_reg[slot_desc_idx] <= s_axis_desc.tdest; // CQN

        if (!desc_error) begin
            slot_desc_ptr_reg <= slot_desc_ptr_reg + 1;
        end
    end

    // read packet data from host
    if (slot_read_ptr_reg != slot_desc_ptr_reg && (!dma_rd_desc_req.req_valid || dma_rd_desc_req.req_ready)) begin
        dma_rd_desc_req.req_src_addr <= slot_addr_reg[slot_read_idx];
        dma_rd_desc_req.req_dst_addr <= RAM_ADDR_W'({slot_read_idx, {CL_SLOT_SIZE{1'b0}}});
        dma_rd_desc_req.req_len <= 20'(slot_len_reg[slot_read_idx]);
        dma_rd_desc_req.req_tag <= slot_read_idx;
        dma_rd_desc_req.req_valid <= 1'b1;

        slot_read_ptr_reg <= slot_read_ptr_reg + 1;
    end

    // transmit in order, once the data is in the buffer
    if (slot_data_valid_reg[slot_stream_idx] && (!dma_desc.req_valid || dma_desc.req_ready)) begin
        dma_desc.req_src_addr <= RAM_ADDR_W'({slot_stream_idx, {CL_SLOT_SIZE{1'b0}}});
        dma_desc.req_len <= slot_len_reg[slot_stream_idx];
        dma_desc.req_user <= {slot_csum_cmd_reg[slot_stream_idx], 1'b0};
        dma_desc.req_valid <= 1'b1;

        slot_data_valid_reg[slot_stream_idx] <= 1'b0;
        slot_stream_ptr_reg <= slot_stream_ptr_reg + 1;
    end

    if (dma_rd_desc_sts.sts_valid) begin
        slot_data_valid_reg[dma_rd_desc_sts.sts_tag[SLOT_AW-1:0]] <= 1'b1;
    end

    // transmit completions arrive in transmit order
    if (tx_cpl_valid && slot_ts_ptr_reg != slot_stream_ptr_reg) begin
        slot_ts_reg[slot_ts_idx] <= tx_cpl_ptp_ts;
        slot_ts_ptr_reg <= slot_ts_ptr_reg + 1;
    end

    // return completions
    if (slot_finish) begin
        m_axis_cpl.tdata <= '0;
        m_axis_cpl.tdata[47:32]   <= slot_len_reg[slot_finish_idx];
        m_axis_cpl.tdata[127:112] <= slot_ts_reg[slot_finish_idx][63:48]; // sec
        m_axis_cpl.tdata[95:64]   <= slot_ts_reg[slot_finish_idx][47:16]; // ns
        m_axis_cpl.tdata[111:96]  <= slot_ts_reg[slot_finish_idx][15:0];  // fns
        m_axis_cpl.tdest <= slot_cqn_reg[slot_finish_idx]; // CQN
        m_axis_cpl.tvalid <= 1'b1;

        slot_finish_ptr_reg <= slot_finish_ptr_reg + 1;
    end

    if (rst) begin
        slot_desc_ptr_reg <= '0;
        slot_read_ptr_reg <= '0;
        slot_stream_ptr_reg <= '0;
        slot_ts_ptr_reg <= '0;
        slot_finish_ptr_reg <= '0;
        slot_data_valid_reg <= '0;
        slot_rsvd_cnt_reg <= '0;
        desc_req_cnt_reg <= '0;
        desc_poll_reg <= 1'b1;
        stat_oversize_reg <= 1'b0;

        m_axis_desc_req_tvalid_reg <= 1'b0;
        s_axis_desc.tready <= 1'b0;
        dma_rd_desc_req.req_valid <= 1'b0;
        dma_desc.req_valid <= 1'b0;
        m_axis_cpl.tvalid <= 1'b0;
    end
end

telconic_dma_ram_if #(
    .SEGS(dma_ram_wr.SEGS),
    .SEG_ADDR_W(dma_ram_wr.SEG_ADDR_W),
    .SEG_DATA_W(dma_ram_wr.SEG_DATA_W),
    .SEG_BE_W(dma_ram_wr.SEG_BE_W)
) dma_ram_rd();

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

telconic_dma_client_axis_source
dma_inst (
    .clk(clk),
    .rst(rst),

    /*
     * DMA descriptor
     */
    .desc_req(dma_desc),
    .desc_sts(dma_desc),

    /*
     * AXI stream read data output
     */
    .m_axis_rd_data(tx_data_int),

    /*
     * RAM interface
     */
    .dma_ram_rd(dma_ram_rd),

    /*
     * Configuration
     */
    .enable(1'b1)
);

telconic_nic_tx_csum #(
    .MAX_FRAME(SLOT_SIZE)
)
tx_csum_inst (
    .clk(clk),
    .rst(rst),
    .s_axis(tx_data_int),
    .m_axis(tx_data)
);

endmodule

`resetall
