// SPDX-License-Identifier: CERN-OHL-S-2.0
/*
 * telconic: host memory DMA client for the RoCE engine
 *
 * Read path (host -> engine):
 *   job {addr, len, dest} -> PCIe DMA reads into staging RAM, one per chunk
 *   -> stream out of the RAM with tlast at the end of every chunk.
 *   dest 0 = SQ payload (outgoing WRITE/SEND), dest 1 = READ response payload.
 *   Chunks are CHUNK_BYTES (= PMTU), counted from the start of the job, which
 *   matches the engine's packet segmentation.
 *
 * Write path (engine -> host):
 *   job {addr, len} + data stream -> stage one packet in RAM -> PCIe DMA write.
 *   One job is one engine packet, at most CHUNK_BYTES, ending with tlast.
 *   Longer jobs are truncated and counted in stat_wr_trunc.
 *
 * Discarded jobs (memory region violation, see telconic_mr_xlate) never
 * touch host memory: a discarded write job still consumes its data stream
 * but skips the PCIe write; a discarded read job returns zeros (same length
 * and chunking) so the engine does not wait for data.
 *
 * Up to RD_SLOTS / WR_SLOTS chunks are in flight, each in its own slot of the
 * staging RAM. Host reads may finish in any order; data is streamed in job
 * order, separately for each dest: data of one that the engine does not take yet
 * never holds up the other. Host writes are issued in job order, and the PCIe DMA engine keeps
 * that order.
 *
 * Ordering between the paths: a READ response (dest 1) is fetched only after
 * the packets the engine received before it are in host memory. The engine
 * counts them (fence in the job).
 * telconic_cq_fence does the same for completions.
 *
 * Completion queue entries (16 bytes, telconic_cq_host) have a path of their own. They
 * use the upper half of the write staging RAM, one row each, and share the PCIe DMA
 * write port. A completion comes here only when its data is in host memory, so the
 * two need no order between them.
 *
 * Work queue entries (telconic_wq_host) are read into a RAM of their own, which the
 * DMA engine sees as RAM 1 (dst_sel). They go before the payload.
 *
 * Addresses are DMA (bus) addresses; software must use pinned, physically
 * contiguous buffers.
 */

`resetall
`timescale 1ns / 1ps
`default_nettype none

module telconic_dma_client #(
    parameter int CHUNK_BYTES = telconic_pkg::CHUNK_BYTES,
    // completion queue entries in flight (power of 2)
    parameter int CQ_SLOTS = 8,
    // chunks in flight (powers of 2); RD_SLOTS each for SQ payload and READ responses
    parameter int RD_SLOTS = 8,
    parameter int WR_SLOTS = 8,
    parameter int CNT_W = telconic_pkg::WR_CNT_W
)
(
    input  wire logic               clk,
    input  wire logic               rst,

    /*
     * DMA (towards the PCIe DMA engine, through telconic_dma_if_mux)
     */
    telconic_dma_desc_if.req_src        dma_rd_desc_req,
    telconic_dma_desc_if.sts_snk        dma_rd_desc_sts,
    telconic_dma_desc_if.req_src        dma_wr_desc_req,
    telconic_dma_desc_if.sts_snk        dma_wr_desc_sts,
    telconic_dma_ram_if.wr_slv          dma_ram_wr,
    telconic_dma_ram_if.rd_slv          dma_ram_rd,

    /*
     * Read jobs and data
     */
    // [0]: SQ payload, [1]: READ response
    input  telconic_pkg::mem_req_t  s_rd_job[2],
    input  wire logic [1:0]         s_rd_job_discard,
    input  wire logic [1:0]         s_rd_job_valid,
    output wire logic [1:0]         s_rd_job_ready,
    telconic_axis_if.src                m_axis_rd_sq,
    telconic_axis_if.src                m_axis_rd_rsp,

    /*
     * Write jobs and data
     */
    input  telconic_pkg::mem_req_t  s_wr_job,
    input  wire logic               s_wr_job_discard,
    input  wire logic               s_wr_job_valid,
    output wire logic               s_wr_job_ready,
    telconic_axis_if.snk                s_axis_wr,

    /*
     * Work queue reads, [0] SQ, [1] RQ: at most WQ_SLOT_BYTES into slot s_wq_slot.
     * wq_ram_data is the content of slot wq_ram_slot.
     */
    input  wire logic [63:0]        s_wq_addr[2],
    input  wire logic [7:0]         s_wq_len[2],
    input  wire logic [telconic_pkg::WQ_SLOT_W-1:0] s_wq_slot[2],
    input  wire logic [1:0]         s_wq_valid,
    output wire logic [1:0]         s_wq_ready,
    output wire logic [1:0]         wq_sts_valid,
    output wire logic [telconic_pkg::WQ_SLOT_W-1:0] wq_sts_slot,
    output wire logic               wq_sts_error,
    input  wire logic [telconic_pkg::WQ_SLOT_W-1:0] wq_ram_slot[2],
    output wire logic [telconic_pkg::WQ_SLOT_BYTES*8-1:0] wq_ram_data[2],

    /*
     * Completion queue entries; cqe_done: one more is written, in the same order
     */
    input  wire logic [63:0]        s_cqe_addr,
    input  wire logic [127:0]       s_cqe_data,
    input  wire logic               s_cqe_valid,
    output wire logic               s_cqe_ready,
    output wire logic               cqe_done,

    /*
     * Write jobs finished (written to host memory or discarded) so far; the count
     * wraps
     */
    output wire logic [CNT_W-1:0]   wr_done_cnt,

    /*
     * Status
     */
    output wire logic               stat_rd_err,
    output wire logic               stat_wr_err,
    output wire logic               stat_wr_trunc
);

import telconic_pkg::WQ_SLOT_W;
import telconic_pkg::WQ_SLOT_BYTES;

localparam int RAM_ADDR_W = 16;
localparam int LOCAL_LEN_W = 16;
localparam int NET_W = m_axis_rd_sq.DATA_W;
localparam int NET_BYTES = NET_W/8;
localparam int HOST_LEN_W = dma_rd_desc_req.LEN_W;

localparam int CL_CHUNK = $clog2(CHUNK_BYTES);
localparam int RD_AW = $clog2(RD_SLOTS);
localparam int WR_AW = $clog2(WR_SLOTS);
localparam int CQ_AW = $clog2(CQ_SLOTS);
localparam int ROW_BYTES = dma_ram_rd.SEGS*dma_ram_rd.SEG_BE_W;
localparam int SEG_ADDR_W = dma_ram_rd.SEG_ADDR_W;
localparam int SEG_BE_W = dma_ram_rd.SEG_BE_W;
localparam int CQ_RAM_BASE = WR_SLOTS*CHUNK_BYTES;

if (CHUNK_BYTES >= 2**LOCAL_LEN_W || 2**CL_CHUNK != CHUNK_BYTES)
    $fatal(0, "Error: CHUNK_BYTES must be a power of 2 and fit the length field (instance %m)");

if (RD_SLOTS < 2 || 2**RD_AW != RD_SLOTS || WR_SLOTS < 2 || 2**WR_AW != WR_SLOTS)
    $fatal(0, "Error: RD_SLOTS and WR_SLOTS must be powers of 2 (instance %m)");

if (RD_AW+1+CL_CHUNK > RAM_ADDR_W || RD_AW+1+CL_CHUNK > dma_rd_desc_req.DST_ADDR_W
        || WR_AW+1+CL_CHUNK > RAM_ADDR_W || WR_AW+1+CL_CHUNK > dma_wr_desc_req.SRC_ADDR_W)
    $fatal(0, "Error: RAM address width not sufficient for the slots (instance %m)");

if (WQ_SLOT_W > RD_AW || !dma_rd_desc_req.DST_SEL_EN || dma_ram_wr.SEG_DATA_W*dma_ram_wr.SEGS > WQ_SLOT_BYTES*8)
    $fatal(0, "Error: unsupported RAM width, or no DST_SEL (instance %m)");

if (dma_rd_desc_req.TAG_W < RD_AW+2 || dma_wr_desc_req.TAG_W < WR_AW+1)
    $fatal(0, "Error: DMA tag width not sufficient for the slots (instance %m)");

if (2**CQ_AW != CQ_SLOTS || CQ_SLOTS > WR_SLOTS || CQ_SLOTS*ROW_BYTES > WR_SLOTS*CHUNK_BYTES
        || dma_ram_rd.SEG_DATA_W < 128)
    $fatal(0, "Error: unsupported CQ_SLOTS or RAM width (instance %m)");

if (CNT_W < WR_AW+2)
    $fatal(0, "Error: CNT_W too small (instance %m)");

// ===========================================================================
// Read path
// ===========================================================================

telconic_dma_desc_if #(
    .SRC_ADDR_W(RAM_ADDR_W),
    .SRC_SEL_EN(1'b0),
    .SRC_ASID_EN(1'b0),
    .DST_ADDR_W(RAM_ADDR_W),
    .DST_SEL_EN(1'b0),
    .DST_ASID_EN(1'b0),
    .IMM_EN(1'b0),
    .LEN_W(LOCAL_LEN_W),
    .TAG_W(1),
    .ID_EN(1'b0),
    .DEST_EN(1'b1),
    .DEST_W(1),
    .USER_EN(1'b1),
    .USER_W(1)
) src_desc();

telconic_axis_if #(
    .DATA_W(NET_W),
    .KEEP_EN(1),
    .LAST_EN(1),
    .ID_EN(0),
    .DEST_EN(1),
    .DEST_W(1),
    .USER_EN(1),
    .USER_W(1)
) src_data();

// One job, slot ring and output FIFO per destination (d: 0 = SQ payload, 1 = READ
// response). Neither may wait for the other: the engine takes the data in the
// order of its packets, not in the order of the jobs.
logic [1:0]       rd_busy_reg = '0;
logic [63:0]      rd_addr_reg[2] = '{default: '0};
logic [31:0]      rd_rem_reg[2] = '{default: '0};
logic [1:0]       rd_discard_reg = '0;
logic [CNT_W-1:0] rd_fence_reg = '0;
logic [1:0]       rd_go_reg = '0;       // earlier writes are done
logic             rd_err_reg = 1'b0;

// slot ring pointers, in the order a chunk passes them
logic [RD_AW:0] rd_start_ptr_reg[2] = '{default: '0};  // host read issued (or zero chunk)
logic [RD_AW:0] rd_stream_ptr_reg[2] = '{default: '0}; // streaming started
logic [RD_AW:0] rd_finish_ptr_reg[2] = '{default: '0}; // read out of the RAM, slot free

logic [2*RD_SLOTS-1:0]  rd_slot_valid_reg = '0;
logic [2*RD_SLOTS-1:0]  rd_slot_zero_reg = '0;
logic [LOCAL_LEN_W-1:0] rd_slot_len_reg[2*RD_SLOTS] = '{default: '0};

// chunks in the output FIFOs or on the way there
localparam int RD_FIFO_CHUNKS = 512*NET_BYTES/CHUNK_BYTES;
logic [$clog2(RD_FIFO_CHUNKS):0] rd_fifo_cnt_reg[2] = '{default: '0};
wire [1:0] rd_fifo_out;

// the two take turns
logic rd_turn_reg = 1'b0;

wire [RD_AW:0] rd_start_idx = {rd_turn_reg, rd_start_ptr_reg[rd_turn_reg][RD_AW-1:0]};
wire [RD_AW:0] rd_stream_idx = {rd_turn_reg, rd_stream_ptr_reg[rd_turn_reg][RD_AW-1:0]};
wire           rd_slot_avail = (rd_start_ptr_reg[rd_turn_reg] ^ rd_finish_ptr_reg[rd_turn_reg]) != {1'b1, {RD_AW{1'b0}}};
wire           rd_fifo_avail = rd_fifo_cnt_reg[rd_turn_reg] != ($clog2(RD_FIFO_CHUNKS)+1)'(RD_FIFO_CHUNKS);

wire [31:0] rd_rem = rd_rem_reg[rd_turn_reg];
wire [31:0] rd_chunk = rd_rem > 32'(CHUNK_BYTES) ? 32'(CHUNK_BYTES) : rd_rem;

// writes received before the job that are not yet in host memory (MSB set)
wire [CNT_W-1:0] rd_fence_diff = wr_done_cnt - rd_fence_reg;

wire rd_stream_start = rd_slot_valid_reg[rd_stream_idx] && rd_fifo_avail && (!src_desc.req_valid || src_desc.req_ready);

// work queue reads: receive buffers first
wire       rd_desc_free = !dma_rd_desc_req.req_valid || dma_rd_desc_req.req_ready;
wire       wq_sel = s_wq_valid[1];
wire       wq_start = |s_wq_valid && rd_desc_free;
logic [1:0]           wq_sts_valid_reg = '0;
logic [WQ_SLOT_W-1:0] wq_sts_slot_reg = '0;
logic                 wq_sts_error_reg = 1'b0;

assign s_wq_ready = {rd_desc_free, rd_desc_free && !s_wq_valid[1]};
assign wq_sts_valid = wq_sts_valid_reg;
assign wq_sts_slot = wq_sts_slot_reg;
assign wq_sts_error = wq_sts_error_reg;

assign s_rd_job_ready = ~rd_busy_reg;
assign stat_rd_err = rd_err_reg;

always_ff @(posedge clk) begin
    rd_err_reg <= 1'b0;
    rd_turn_reg <= !rd_turn_reg;

    dma_rd_desc_req.req_src_sel <= '0;
    dma_rd_desc_req.req_src_asid <= '0;
    dma_rd_desc_req.req_dst_asid <= '0;
    dma_rd_desc_req.req_imm <= '0;
    dma_rd_desc_req.req_imm_en <= 1'b0;
    dma_rd_desc_req.req_id <= '0;
    dma_rd_desc_req.req_dest <= '0;
    dma_rd_desc_req.req_user <= '0;
    dma_rd_desc_req.req_valid <= dma_rd_desc_req.req_valid && !dma_rd_desc_req.req_ready;

    src_desc.req_src_sel <= '0;
    src_desc.req_src_asid <= '0;
    src_desc.req_dst_addr <= '0;
    src_desc.req_dst_sel <= '0;
    src_desc.req_dst_asid <= '0;
    src_desc.req_imm <= '0;
    src_desc.req_imm_en <= 1'b0;
    src_desc.req_id <= '0;
    src_desc.req_valid <= src_desc.req_valid && !src_desc.req_ready;

    rd_go_reg[0] <= rd_busy_reg[0];
    rd_go_reg[1] <= rd_busy_reg[1] && (rd_discard_reg[1] || !rd_fence_diff[CNT_W-1]);

    for (int d = 0; d < 2; d++) begin
        if (!rd_busy_reg[d]) begin
            rd_addr_reg[d] <= s_rd_job[d].addr;
            rd_rem_reg[d] <= s_rd_job[d].len;
            rd_discard_reg[d] <= s_rd_job_discard[d];
            rd_busy_reg[d] <= s_rd_job_valid[d] && s_rd_job[d].len != 0;
        end
    end
    if (!rd_busy_reg[1]) begin
        rd_fence_reg <= CNT_W'(s_rd_job[1].fence);
    end

    if (wq_start) begin
        dma_rd_desc_req.req_src_addr <= s_wq_addr[wq_sel];
        dma_rd_desc_req.req_dst_sel <= 1;
        dma_rd_desc_req.req_dst_addr <= RAM_ADDR_W'({wq_sel, s_wq_slot[wq_sel], {$clog2(WQ_SLOT_BYTES){1'b0}}});
        dma_rd_desc_req.req_len <= HOST_LEN_W'(s_wq_len[wq_sel]);
        dma_rd_desc_req.req_tag <= {1'b1, wq_sel, RD_AW'(s_wq_slot[wq_sel])};
        dma_rd_desc_req.req_valid <= 1'b1;
    end

    // one slot per chunk; discarded jobs do not read host memory
    if (rd_busy_reg[rd_turn_reg] && rd_go_reg[rd_turn_reg] && rd_slot_avail && rd_desc_free && !wq_start) begin
        dma_rd_desc_req.req_dst_sel <= '0;
        dma_rd_desc_req.req_src_addr <= rd_addr_reg[rd_turn_reg];
        dma_rd_desc_req.req_dst_addr <= {rd_start_idx, {CL_CHUNK{1'b0}}};
        dma_rd_desc_req.req_len <= HOST_LEN_W'(rd_chunk);
        dma_rd_desc_req.req_tag <= rd_start_idx;
        dma_rd_desc_req.req_valid <= !rd_discard_reg[rd_turn_reg];

        rd_slot_valid_reg[rd_start_idx] <= rd_discard_reg[rd_turn_reg];
        rd_slot_zero_reg[rd_start_idx] <= rd_discard_reg[rd_turn_reg];
        rd_slot_len_reg[rd_start_idx] <= LOCAL_LEN_W'(rd_chunk);
        rd_start_ptr_reg[rd_turn_reg] <= rd_start_ptr_reg[rd_turn_reg] + 1;

        rd_addr_reg[rd_turn_reg] <= rd_addr_reg[rd_turn_reg] + 64'(rd_chunk);
        rd_rem_reg[rd_turn_reg] <= rd_rem - rd_chunk;
        if (rd_rem == rd_chunk) begin
            rd_busy_reg[rd_turn_reg] <= 1'b0;
            rd_go_reg[rd_turn_reg] <= 1'b0;
        end
    end

    // stream chunks out of the staging RAM in order (also on error, so the
    // engine never waits for missing data), if the FIFO has room for all of it
    if (rd_stream_start) begin
        src_desc.req_src_addr <= RAM_ADDR_W'({rd_stream_idx, {CL_CHUNK{1'b0}}});
        src_desc.req_len <= rd_slot_len_reg[rd_stream_idx];
        src_desc.req_tag <= rd_turn_reg;
        src_desc.req_dest <= rd_turn_reg;
        src_desc.req_user <= rd_slot_zero_reg[rd_stream_idx];
        src_desc.req_valid <= 1'b1;

        rd_slot_valid_reg[rd_stream_idx] <= 1'b0;
        rd_stream_ptr_reg[rd_turn_reg] <= rd_stream_ptr_reg[rd_turn_reg] + 1;
    end

    for (int d = 0; d < 2; d++) begin
        rd_fifo_cnt_reg[d] <= rd_fifo_cnt_reg[d]
                + ($clog2(RD_FIFO_CHUNKS)+1)'(rd_stream_start && rd_turn_reg == 1'(d))
                - ($clog2(RD_FIFO_CHUNKS)+1)'(rd_fifo_out[d]);
    end

    if (dma_rd_desc_sts.sts_valid) begin
        if (!dma_rd_desc_sts.sts_tag[RD_AW+1]) begin
            rd_slot_valid_reg[dma_rd_desc_sts.sts_tag[RD_AW:0]] <= 1'b1;
        end
        rd_err_reg <= dma_rd_desc_sts.sts_error != 0;
    end

    wq_sts_valid_reg[0] <= dma_rd_desc_sts.sts_valid && dma_rd_desc_sts.sts_tag[RD_AW +: 2] == 2'b10;
    wq_sts_valid_reg[1] <= dma_rd_desc_sts.sts_valid && dma_rd_desc_sts.sts_tag[RD_AW +: 2] == 2'b11;
    wq_sts_slot_reg <= dma_rd_desc_sts.sts_tag[WQ_SLOT_W-1:0];
    wq_sts_error_reg <= dma_rd_desc_sts.sts_error != 0;

    if (src_desc.sts_valid) begin
        rd_finish_ptr_reg[src_desc.sts_tag[0]] <= rd_finish_ptr_reg[src_desc.sts_tag[0]] + 1;
    end

    if (rst) begin
        rd_busy_reg <= '0;
        rd_go_reg <= '0;
        rd_start_ptr_reg <= '{default: '0};
        rd_stream_ptr_reg <= '{default: '0};
        rd_finish_ptr_reg <= '{default: '0};
        rd_fifo_cnt_reg <= '{default: '0};
        rd_slot_valid_reg <= '0;
        rd_err_reg <= 1'b0;
        wq_sts_valid_reg <= '0;
        dma_rd_desc_req.req_valid <= 1'b0;
        src_desc.req_valid <= 1'b0;
    end
end

telconic_dma_ram_if #(
    .SEGS(dma_ram_wr.SEGS),
    .SEG_ADDR_W(dma_ram_wr.SEG_ADDR_W),
    .SEG_DATA_W(dma_ram_wr.SEG_DATA_W),
    .SEG_BE_W(dma_ram_wr.SEG_BE_W)
) rd_ram_local(), rd_ram_mux();

// RAM 1: work queue entries. Every 32-bit word is written on its own, because a
// read arrives in pieces.
localparam int RD_SEGS = dma_ram_wr.SEGS;
localparam int RD_SEG_WORDS = dma_ram_wr.SEG_DATA_W/32;
localparam int RD_ROW_WORDS = RD_SEGS*RD_SEG_WORDS;
localparam int WQ_ROW_W = $clog2(WQ_SLOT_BYTES/4/RD_ROW_WORDS);

logic [RD_SEGS-1:0] rd_ram_done_reg = '0;
wire  [RD_SEGS-1:0] rd_ram_is_wq;

for (genvar n = 0; n < RD_SEGS; n++) begin : rd_ram_seg
    assign rd_ram_is_wq[n] = dma_ram_wr.wr_cmd_sel[n][0];
    assign rd_ram_mux.wr_cmd_sel[n] = '0;
    assign rd_ram_mux.wr_cmd_addr[n] = dma_ram_wr.wr_cmd_addr[n];
    assign rd_ram_mux.wr_cmd_data[n] = dma_ram_wr.wr_cmd_data[n];
    assign rd_ram_mux.wr_cmd_be[n] = dma_ram_wr.wr_cmd_be[n];
    assign rd_ram_mux.wr_cmd_valid[n] = dma_ram_wr.wr_cmd_valid[n] && !rd_ram_is_wq[n];
    // both RAMs are always ready
    assign dma_ram_wr.wr_cmd_ready[n] = 1'b1;
    assign dma_ram_wr.wr_done[n] = rd_ram_done_reg[n];
end

always_ff @(posedge clk) begin
    rd_ram_done_reg <= dma_ram_wr.wr_cmd_valid;
    if (rst) begin
        rd_ram_done_reg <= '0;
    end
end

for (genvar w = 0; w < WQ_SLOT_BYTES/4; w++) begin : wq_ram
    localparam int SEG = (w % RD_ROW_WORDS) / RD_SEG_WORDS;
    localparam int LANE = w % RD_SEG_WORDS;
    localparam int ROW = w / RD_ROW_WORDS;

    (* ram_style = "distributed" *)
    logic [31:0] mem[2**(WQ_SLOT_W+1)];

    wire [15:0] row_addr = 16'(dma_ram_wr.wr_cmd_addr[SEG]);

    always_ff @(posedge clk) begin
        if (dma_ram_wr.wr_cmd_valid[SEG] && rd_ram_is_wq[SEG] && dma_ram_wr.wr_cmd_be[SEG][LANE*4]
                && (row_addr & 16'((1 << WQ_ROW_W) - 1)) == 16'(ROW)) begin
            mem[row_addr[WQ_ROW_W +: WQ_SLOT_W+1]] <= dma_ram_wr.wr_cmd_data[SEG][LANE*32 +: 32];
        end
    end

    assign wq_ram_data[0][w*32 +: 32] = mem[{1'b0, wq_ram_slot[0]}];
    assign wq_ram_data[1][w*32 +: 32] = mem[{1'b1, wq_ram_slot[1]}];
end

telconic_dma_psdpram #(
    .SIZE(2*RD_SLOTS*CHUNK_BYTES),
    .PIPELINE(2)
)
rd_ram_inst (
    .clk(clk),
    .rst(rst),
    .dma_ram_wr(rd_ram_mux),
    .dma_ram_rd(rd_ram_local)
);

telconic_dma_client_axis_source
rd_source_inst (
    .clk(clk),
    .rst(rst),
    .desc_req(src_desc),
    .desc_sts(src_desc),
    .m_axis_rd_data(src_data),
    .dma_ram_rd(rd_ram_local),
    .enable(1'b1)
);

// chunks of discarded jobs are streamed like any other, with the data zeroed
wire [NET_W-1:0]     rd_tdata  = src_data.tuser[0] ? '0 : src_data.tdata;
wire [NET_BYTES-1:0] rd_tkeep  = src_data.tkeep;
wire                 rd_tlast  = src_data.tlast;
wire                 rd_tvalid = src_data.tvalid;
wire                 rd_tdest  = src_data.tdest[0];

// demux by tdest: 0 = SQ payload, 1 = READ response. The FIFOs always have room.
wire [1:0] rd_fifo_ready;

assign src_data.tready = rd_fifo_ready[rd_tdest];

telconic_axis_if #(.DATA_W(NET_W), .KEEP_EN(1), .LAST_EN(1)) rd_out[2]();

for (genvar d = 0; d < 2; d++) begin : rd_fifo
    telconic_sync_fifo #(
        .WIDTH(1+NET_BYTES+NET_W),
        .DEPTH(512),
        .RAM_STYLE("block")
    )
    fifo_inst (
        .clk(clk),
        .rst(rst),
        .s_data({rd_tlast, rd_tkeep, rd_tdata}),
        .s_valid(rd_tvalid && rd_tdest == 1'(d)),
        .s_ready(rd_fifo_ready[d]),
        .m_data({rd_out[d].tlast, rd_out[d].tkeep, rd_out[d].tdata}),
        .m_valid(rd_out[d].tvalid),
        .m_ready(rd_out[d].tready),
        .count()
    );

    assign rd_fifo_out[d] = rd_out[d].tvalid && rd_out[d].tready && rd_out[d].tlast;
end

assign m_axis_rd_sq.tdata  = rd_out[0].tdata;
assign m_axis_rd_sq.tkeep  = rd_out[0].tkeep;
assign m_axis_rd_sq.tstrb  = rd_out[0].tkeep;
assign m_axis_rd_sq.tid    = '0;
assign m_axis_rd_sq.tdest  = '0;
assign m_axis_rd_sq.tuser  = '0;
assign m_axis_rd_sq.tlast  = rd_out[0].tlast;
assign m_axis_rd_sq.tvalid = rd_out[0].tvalid;
assign rd_out[0].tready = m_axis_rd_sq.tready;

assign m_axis_rd_rsp.tdata  = rd_out[1].tdata;
assign m_axis_rd_rsp.tkeep  = rd_out[1].tkeep;
assign m_axis_rd_rsp.tstrb  = rd_out[1].tkeep;
assign m_axis_rd_rsp.tid    = '0;
assign m_axis_rd_rsp.tdest  = '0;
assign m_axis_rd_rsp.tuser  = '0;
assign m_axis_rd_rsp.tlast  = rd_out[1].tlast;
assign m_axis_rd_rsp.tvalid = rd_out[1].tvalid;
assign rd_out[1].tready = m_axis_rd_rsp.tready;

// ===========================================================================
// Write path
// ===========================================================================

telconic_dma_desc_if #(
    .SRC_ADDR_W(RAM_ADDR_W),
    .SRC_SEL_EN(1'b0),
    .SRC_ASID_EN(1'b0),
    .DST_ADDR_W(RAM_ADDR_W),
    .DST_SEL_EN(1'b0),
    .DST_ASID_EN(1'b0),
    .IMM_EN(1'b0),
    .LEN_W(LOCAL_LEN_W),
    .TAG_W(WR_AW),
    .ID_EN(1'b0),
    .DEST_EN(1'b0),
    .USER_EN(1'b0)
) sink_desc();

// slot ring pointers, in the order a packet passes them (wider than needed
// for the ring, because wr_done_cnt is also compared outside)
logic [CNT_W-1:0] wr_start_cnt_reg = '0;  // job accepted
logic [CNT_W-1:0] wr_stored_cnt_reg = '0; // data in the staging RAM
logic [CNT_W-1:0] wr_issue_cnt_reg = '0;  // host write issued (or skipped)
logic [CNT_W-1:0] wr_done_cnt_reg = '0;   // host write done, slot free

wire [WR_AW-1:0] wr_start_idx = wr_start_cnt_reg[WR_AW-1:0];
wire [WR_AW-1:0] wr_issue_idx = wr_issue_cnt_reg[WR_AW-1:0];
wire [WR_AW-1:0] wr_done_idx = wr_done_cnt_reg[WR_AW-1:0];
wire             wr_slot_avail = CNT_W'(wr_start_cnt_reg - wr_done_cnt_reg) != CNT_W'(WR_SLOTS);

logic [WR_SLOTS-1:0]    wr_slot_done_reg = '0;
logic [WR_SLOTS-1:0]    wr_slot_discard_reg = '0;
logic [63:0]            wr_slot_addr_reg[WR_SLOTS] = '{default: '0};
logic [LOCAL_LEN_W-1:0] wr_slot_len_reg[WR_SLOTS] = '{default: '0};

// nothing to write to the host
wire wr_issue_skip = wr_slot_discard_reg[wr_issue_idx] || wr_slot_len_reg[wr_issue_idx] == 0;

logic        wr_job_ready_reg = 1'b0;
logic        wr_err_reg = 1'b0;
logic        wr_trunc_reg = 1'b0;

assign wr_done_cnt = wr_done_cnt_reg;

// completion queue entries: slot ring pointers
logic [CQ_AW:0]      cqe_start_ptr_reg = '0;    // accepted
logic [CQ_AW:0]      cqe_stored_ptr_reg = '0;   // in the staging RAM
logic [CQ_AW:0]      cqe_issue_ptr_reg = '0;    // host write issued
logic [CQ_AW:0]      cqe_done_ptr_reg = '0;     // host write done, slot free
logic [CQ_SLOTS-1:0] cqe_slot_done_reg = '0;
logic [63:0]         cqe_addr_reg[CQ_SLOTS] = '{default: '0};
logic [127:0]        cqe_data_reg = '0;
logic                cqe_ram_wr_reg = 1'b0;     // write to the RAM in this cycle
logic                cqe_done_reg = 1'b0;

wire [CQ_AW-1:0] cqe_stored_idx = cqe_stored_ptr_reg[CQ_AW-1:0];
wire [CQ_AW-1:0] cqe_issue_idx = cqe_issue_ptr_reg[CQ_AW-1:0];

assign s_cqe_ready = !cqe_ram_wr_reg && (cqe_start_ptr_reg ^ cqe_done_ptr_reg) != {1'b1, {CQ_AW{1'b0}}};
assign cqe_done = cqe_done_reg;

assign s_wr_job_ready = wr_job_ready_reg;
assign stat_wr_err = wr_err_reg;
assign stat_wr_trunc = wr_trunc_reg;

always_ff @(posedge clk) begin
    wr_job_ready_reg <= 1'b0;
    wr_err_reg <= 1'b0;
    wr_trunc_reg <= 1'b0;

    dma_wr_desc_req.req_src_sel <= '0;
    dma_wr_desc_req.req_src_asid <= '0;
    dma_wr_desc_req.req_dst_sel <= '0;
    dma_wr_desc_req.req_dst_asid <= '0;
    dma_wr_desc_req.req_imm <= '0;
    dma_wr_desc_req.req_imm_en <= 1'b0;
    dma_wr_desc_req.req_id <= '0;
    dma_wr_desc_req.req_dest <= '0;
    dma_wr_desc_req.req_user <= '0;
    dma_wr_desc_req.req_valid <= dma_wr_desc_req.req_valid && !dma_wr_desc_req.req_ready;

    sink_desc.req_src_addr <= '0;
    sink_desc.req_src_sel <= '0;
    sink_desc.req_src_asid <= '0;
    sink_desc.req_dst_sel <= '0;
    sink_desc.req_dst_asid <= '0;
    sink_desc.req_imm <= '0;
    sink_desc.req_imm_en <= 1'b0;
    sink_desc.req_len <= LOCAL_LEN_W'(CHUNK_BYTES);
    sink_desc.req_id <= '0;
    sink_desc.req_dest <= '0;
    sink_desc.req_user <= '0;
    sink_desc.req_valid <= sink_desc.req_valid && !sink_desc.req_ready;

    // accept a job and hand its slot to the stream sink
    if (s_wr_job_valid && !wr_job_ready_reg && wr_slot_avail && (!sink_desc.req_valid || sink_desc.req_ready)) begin
        wr_job_ready_reg <= 1'b1;
        wr_trunc_reg <= s_wr_job.len > 32'(CHUNK_BYTES);

        sink_desc.req_dst_addr <= RAM_ADDR_W'({wr_start_idx, {CL_CHUNK{1'b0}}});
        sink_desc.req_tag <= wr_start_idx;
        sink_desc.req_valid <= 1'b1;

        wr_slot_addr_reg[wr_start_idx] <= s_wr_job.addr;
        wr_slot_discard_reg[wr_start_idx] <= s_wr_job_discard;
        wr_slot_done_reg[wr_start_idx] <= 1'b0;
        wr_start_cnt_reg <= wr_start_cnt_reg + 1;
    end

    // data stored; the sink finishes packets in order
    if (sink_desc.sts_valid) begin
        wr_slot_len_reg[sink_desc.sts_tag] <= sink_desc.sts_len;
        wr_stored_cnt_reg <= wr_stored_cnt_reg + 1;
    end

    // completion queue entries go first
    if (cqe_issue_ptr_reg != cqe_stored_ptr_reg && (!dma_wr_desc_req.req_valid || dma_wr_desc_req.req_ready)) begin
        dma_wr_desc_req.req_src_addr <= RAM_ADDR_W'(CQ_RAM_BASE + ROW_BYTES*32'(cqe_issue_idx));
        dma_wr_desc_req.req_dst_addr <= cqe_addr_reg[cqe_issue_idx];
        dma_wr_desc_req.req_len <= HOST_LEN_W'(16);
        dma_wr_desc_req.req_tag <= {1'b1, WR_AW'(cqe_issue_idx)};
        dma_wr_desc_req.req_valid <= 1'b1;
        cqe_issue_ptr_reg <= cqe_issue_ptr_reg + 1;
    // write to the host in order; a discarded job is not written
    end else if (wr_issue_cnt_reg != wr_stored_cnt_reg && (!dma_wr_desc_req.req_valid || dma_wr_desc_req.req_ready)) begin
        dma_wr_desc_req.req_src_addr <= {wr_issue_idx, {CL_CHUNK{1'b0}}};
        dma_wr_desc_req.req_dst_addr <= wr_slot_addr_reg[wr_issue_idx];
        dma_wr_desc_req.req_len <= HOST_LEN_W'(wr_slot_len_reg[wr_issue_idx]);
        dma_wr_desc_req.req_tag <= wr_issue_idx;
        dma_wr_desc_req.req_valid <= !wr_issue_skip;

        if (wr_issue_skip) begin
            wr_slot_done_reg[wr_issue_idx] <= 1'b1;
        end
        wr_issue_cnt_reg <= wr_issue_cnt_reg + 1;
    end

    if (dma_wr_desc_sts.sts_valid) begin
        if (dma_wr_desc_sts.sts_tag[WR_AW]) begin
            cqe_slot_done_reg[dma_wr_desc_sts.sts_tag[CQ_AW-1:0]] <= 1'b1;
        end else begin
            wr_slot_done_reg[dma_wr_desc_sts.sts_tag[WR_AW-1:0]] <= 1'b1;
        end
        wr_err_reg <= dma_wr_desc_sts.sts_error != 0;
    end

    // free slots in order
    if (wr_done_cnt_reg != wr_issue_cnt_reg && wr_slot_done_reg[wr_done_idx]) begin
        wr_done_cnt_reg <= wr_done_cnt_reg + 1;
    end

    // completion queue entries
    cqe_ram_wr_reg <= 1'b0;
    if (s_cqe_valid && s_cqe_ready) begin
        cqe_ram_wr_reg <= 1'b1;
        cqe_data_reg <= s_cqe_data;
        cqe_addr_reg[cqe_start_ptr_reg[CQ_AW-1:0]] <= s_cqe_addr;
        cqe_slot_done_reg[cqe_start_ptr_reg[CQ_AW-1:0]] <= 1'b0;
        cqe_start_ptr_reg <= cqe_start_ptr_reg + 1;
    end
    if (cqe_ram_wr_reg) begin
        cqe_stored_ptr_reg <= cqe_stored_ptr_reg + 1;
    end
    cqe_done_reg <= 1'b0;
    if (cqe_done_ptr_reg != cqe_issue_ptr_reg && cqe_slot_done_reg[cqe_done_ptr_reg[CQ_AW-1:0]]) begin
        cqe_done_reg <= 1'b1;
        cqe_done_ptr_reg <= cqe_done_ptr_reg + 1;
    end

    if (rst) begin
        wr_start_cnt_reg <= '0;
        wr_stored_cnt_reg <= '0;
        wr_issue_cnt_reg <= '0;
        wr_done_cnt_reg <= '0;
        wr_slot_done_reg <= '0;
        cqe_start_ptr_reg <= '0;
        cqe_stored_ptr_reg <= '0;
        cqe_issue_ptr_reg <= '0;
        cqe_done_ptr_reg <= '0;
        cqe_ram_wr_reg <= 1'b0;
        cqe_done_reg <= 1'b0;
        wr_job_ready_reg <= 1'b0;
        wr_err_reg <= 1'b0;
        wr_trunc_reg <= 1'b0;
        dma_wr_desc_req.req_valid <= 1'b0;
        sink_desc.req_valid <= 1'b0;
    end
end

telconic_dma_ram_if #(
    .SEGS(dma_ram_rd.SEGS),
    .SEG_ADDR_W(dma_ram_rd.SEG_ADDR_W),
    .SEG_DATA_W(dma_ram_rd.SEG_DATA_W),
    .SEG_BE_W(dma_ram_rd.SEG_BE_W)
) wr_ram_local(), wr_ram_mux();

// An entry goes in between the data. The RAM is always ready and done one cycle
// later; wr_ram_local waits for its ready and must not see the done of an entry.
logic cqe_ram_done_reg = 1'b0;

always_ff @(posedge clk) begin
    cqe_ram_done_reg <= cqe_ram_wr_reg;
end

always_comb begin
    wr_ram_mux.wr_cmd_sel = wr_ram_local.wr_cmd_sel;
    wr_ram_mux.wr_cmd_addr = wr_ram_local.wr_cmd_addr;
    wr_ram_mux.wr_cmd_data = wr_ram_local.wr_cmd_data;
    wr_ram_mux.wr_cmd_be = wr_ram_local.wr_cmd_be;
    wr_ram_mux.wr_cmd_valid = wr_ram_local.wr_cmd_valid;
    if (cqe_ram_wr_reg) begin
        wr_ram_mux.wr_cmd_addr[0] = SEG_ADDR_W'(CQ_RAM_BASE/ROW_BYTES + 32'(cqe_stored_idx));
        wr_ram_mux.wr_cmd_data[0][127:0] = cqe_data_reg;
        wr_ram_mux.wr_cmd_be[0] = SEG_BE_W'(16'hFFFF);
        wr_ram_mux.wr_cmd_valid = '0;
        wr_ram_mux.wr_cmd_valid[0] = 1'b1;
    end
end

assign wr_ram_local.wr_cmd_ready = cqe_ram_wr_reg ? '0 : wr_ram_mux.wr_cmd_ready;
assign wr_ram_local.wr_done = cqe_ram_done_reg ? '0 : wr_ram_mux.wr_done;

telconic_dma_psdpram #(
    .SIZE(2*WR_SLOTS*CHUNK_BYTES),
    .PIPELINE(2)
)
wr_ram_inst (
    .clk(clk),
    .rst(rst),
    .dma_ram_wr(wr_ram_mux),
    .dma_ram_rd(dma_ram_rd)
);

telconic_dma_client_axis_sink
wr_sink_inst (
    .clk(clk),
    .rst(rst),
    .desc_req(sink_desc),
    .desc_sts(sink_desc),
    .s_axis_wr_data(s_axis_wr),
    .dma_ram_wr(wr_ram_local),
    .enable(1'b1),
    .abort(1'b0)
);

endmodule

`resetall
