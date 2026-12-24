// SPDX-License-Identifier: CERN-OHL-S-2.0
/*
 * telconic: host memory DMA client for the RoCE engine
 *
 * Read path (host -> engine):
 *   job {addr, len, dest} -> PCIe DMA read into staging RAM, one chunk at a time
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
 * MVP: one chunk in flight per direction. Addresses are DMA (bus) addresses;
 * software must use pinned, physically contiguous buffers.
 */

`resetall
`timescale 1ns / 1ps
`default_nettype none

module telconic_dma_client #(
    parameter int CHUNK_BYTES = telconic_pkg::CHUNK_BYTES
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
    input  telconic_pkg::mem_req_t  s_rd_job,
    input  wire logic               s_rd_job_dest,
    input  wire logic               s_rd_job_discard,
    input  wire logic               s_rd_job_valid,
    output wire logic               s_rd_job_ready,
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
     * Status
     */
    output wire logic               stat_rd_err,
    output wire logic               stat_wr_err,
    output wire logic               stat_wr_trunc
);

localparam int RAM_ADDR_W = 16;
localparam int LOCAL_LEN_W = 16;
localparam int NET_W = m_axis_rd_sq.DATA_W;
localparam int NET_BYTES = NET_W/8;
localparam int HOST_LEN_W = dma_rd_desc_req.LEN_W;

if (CHUNK_BYTES >= 2**LOCAL_LEN_W || CHUNK_BYTES > 2**RAM_ADDR_W)
    $fatal(0, "Error: CHUNK_BYTES too large (instance %m)");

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
    .USER_EN(1'b0)
) src_desc();

telconic_axis_if #(
    .DATA_W(NET_W),
    .KEEP_EN(1),
    .LAST_EN(1),
    .ID_EN(0),
    .DEST_EN(1),
    .DEST_W(1),
    .USER_EN(0)
) src_data();

typedef enum logic [1:0] {
    RD_IDLE,
    RD_WAIT_DMA,
    RD_WAIT_SRC,
    RD_ZERO
} rd_state_t;

rd_state_t rd_state_reg = RD_IDLE;

logic [63:0] rd_addr_reg = '0;
logic [31:0] rd_rem_reg = '0;
logic        rd_dest_reg = 1'b0;
logic        rd_job_ready_reg = 1'b0;
logic        rd_err_reg = 1'b0;
logic [31:0] zero_chunk_rem_reg = '0;

wire [31:0] rd_chunk = rd_rem_reg > 32'(CHUNK_BYTES) ? 32'(CHUNK_BYTES) : rd_rem_reg;

// zero fill: one beat of min(chunk remainder, NET_BYTES) bytes
wire        zero_active = rd_state_reg == RD_ZERO;
wire [31:0] zero_n      = zero_chunk_rem_reg > 32'(NET_BYTES) ? 32'(NET_BYTES) : zero_chunk_rem_reg;
wire        zero_last   = zero_chunk_rem_reg <= 32'(NET_BYTES);
wire        zero_xfer;

assign s_rd_job_ready = rd_job_ready_reg;
assign stat_rd_err = rd_err_reg;

always_ff @(posedge clk) begin
    rd_job_ready_reg <= 1'b0;
    rd_err_reg <= 1'b0;

    dma_rd_desc_req.req_src_sel <= '0;
    dma_rd_desc_req.req_src_asid <= '0;
    dma_rd_desc_req.req_dst_addr <= '0;
    dma_rd_desc_req.req_dst_sel <= '0;
    dma_rd_desc_req.req_dst_asid <= '0;
    dma_rd_desc_req.req_imm <= '0;
    dma_rd_desc_req.req_imm_en <= 1'b0;
    dma_rd_desc_req.req_tag <= '0;
    dma_rd_desc_req.req_id <= '0;
    dma_rd_desc_req.req_dest <= '0;
    dma_rd_desc_req.req_user <= '0;
    dma_rd_desc_req.req_valid <= dma_rd_desc_req.req_valid && !dma_rd_desc_req.req_ready;

    src_desc.req_src_addr <= '0;
    src_desc.req_src_sel <= '0;
    src_desc.req_src_asid <= '0;
    src_desc.req_dst_addr <= '0;
    src_desc.req_dst_sel <= '0;
    src_desc.req_dst_asid <= '0;
    src_desc.req_imm <= '0;
    src_desc.req_imm_en <= 1'b0;
    src_desc.req_tag <= '0;
    src_desc.req_id <= '0;
    src_desc.req_user <= '0;
    src_desc.req_valid <= src_desc.req_valid && !src_desc.req_ready;

    case (rd_state_reg)
        RD_IDLE: begin
            if (s_rd_job_valid && !rd_job_ready_reg) begin
                rd_job_ready_reg <= 1'b1;
                rd_addr_reg <= s_rd_job.addr;
                rd_rem_reg <= s_rd_job.len;
                rd_dest_reg <= s_rd_job_dest;

                if (s_rd_job.len != 0 && s_rd_job_discard) begin
                    zero_chunk_rem_reg <= s_rd_job.len > 32'(CHUNK_BYTES) ? 32'(CHUNK_BYTES) : s_rd_job.len;
                    rd_state_reg <= RD_ZERO;
                end else if (s_rd_job.len != 0) begin
                    dma_rd_desc_req.req_src_addr <= s_rd_job.addr;
                    dma_rd_desc_req.req_len <= HOST_LEN_W'(s_rd_job.len > 32'(CHUNK_BYTES) ? 32'(CHUNK_BYTES) : s_rd_job.len);
                    dma_rd_desc_req.req_valid <= 1'b1;
                    rd_state_reg <= RD_WAIT_DMA;
                end
            end
        end
        RD_WAIT_DMA: begin
            if (dma_rd_desc_sts.sts_valid) begin
                if (dma_rd_desc_sts.sts_error != 0) begin
                    rd_err_reg <= 1'b1;
                end
                // stream the chunk out of the staging RAM (also on error,
                // so the engine never waits for missing data)
                src_desc.req_len <= LOCAL_LEN_W'(rd_chunk);
                src_desc.req_dest <= rd_dest_reg;
                src_desc.req_valid <= 1'b1;
                rd_state_reg <= RD_WAIT_SRC;
            end
        end
        RD_WAIT_SRC: begin
            if (src_desc.sts_valid) begin
                rd_addr_reg <= rd_addr_reg + 64'(rd_chunk);
                rd_rem_reg <= rd_rem_reg - rd_chunk;

                if (rd_rem_reg == rd_chunk) begin
                    rd_state_reg <= RD_IDLE;
                end else begin
                    dma_rd_desc_req.req_src_addr <= rd_addr_reg + 64'(rd_chunk);
                    dma_rd_desc_req.req_len <= HOST_LEN_W'((rd_rem_reg - rd_chunk) > 32'(CHUNK_BYTES) ? 32'(CHUNK_BYTES) : (rd_rem_reg - rd_chunk));
                    dma_rd_desc_req.req_valid <= 1'b1;
                    rd_state_reg <= RD_WAIT_DMA;
                end
            end
        end
        RD_ZERO: begin
            if (zero_xfer) begin
                rd_rem_reg <= rd_rem_reg - zero_n;
                zero_chunk_rem_reg <= zero_chunk_rem_reg - zero_n;
                if (zero_last) begin
                    if (rd_rem_reg == zero_n) begin
                        rd_state_reg <= RD_IDLE;
                    end else begin
                        zero_chunk_rem_reg <= (rd_rem_reg - zero_n) > 32'(CHUNK_BYTES) ? 32'(CHUNK_BYTES) : (rd_rem_reg - zero_n);
                    end
                end
            end
        end
        default: begin
            rd_state_reg <= RD_IDLE;
        end
    endcase

    if (rst) begin
        rd_state_reg <= RD_IDLE;
        rd_job_ready_reg <= 1'b0;
        rd_err_reg <= 1'b0;
        dma_rd_desc_req.req_valid <= 1'b0;
        src_desc.req_valid <= 1'b0;
    end
end

telconic_dma_ram_if #(
    .SEGS(dma_ram_wr.SEGS),
    .SEG_ADDR_W(dma_ram_wr.SEG_ADDR_W),
    .SEG_DATA_W(dma_ram_wr.SEG_DATA_W),
    .SEG_BE_W(dma_ram_wr.SEG_BE_W)
) rd_ram_local();

telconic_dma_psdpram #(
    .SIZE(CHUNK_BYTES),
    .PIPELINE(2)
)
rd_ram_inst (
    .clk(clk),
    .rst(rst),
    .dma_ram_wr(dma_ram_wr),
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

// source data or zero fill
wire [NET_W-1:0]     rd_tdata  = zero_active ? '0 : src_data.tdata;
wire [NET_BYTES-1:0] rd_tkeep  = zero_active ? NET_BYTES'({NET_BYTES{1'b1}} >> (32'(NET_BYTES) - zero_n)) : src_data.tkeep;
wire                 rd_tlast  = zero_active ? zero_last : src_data.tlast;
wire                 rd_tvalid = zero_active ? 1'b1 : src_data.tvalid;
wire                 rd_tdest  = zero_active ? rd_dest_reg : src_data.tdest[0];
wire                 rd_tready = rd_tdest ? m_axis_rd_rsp.tready : m_axis_rd_sq.tready;

assign src_data.tready = !zero_active && rd_tready;
assign zero_xfer = zero_active && rd_tready;

// demux by tdest: 0 = SQ payload, 1 = READ response
assign m_axis_rd_sq.tdata  = rd_tdata;
assign m_axis_rd_sq.tkeep  = rd_tkeep;
assign m_axis_rd_sq.tstrb  = rd_tkeep;
assign m_axis_rd_sq.tid    = '0;
assign m_axis_rd_sq.tdest  = '0;
assign m_axis_rd_sq.tuser  = '0;
assign m_axis_rd_sq.tlast  = rd_tlast;
assign m_axis_rd_sq.tvalid = rd_tvalid && !rd_tdest;

assign m_axis_rd_rsp.tdata  = rd_tdata;
assign m_axis_rd_rsp.tkeep  = rd_tkeep;
assign m_axis_rd_rsp.tstrb  = rd_tkeep;
assign m_axis_rd_rsp.tid    = '0;
assign m_axis_rd_rsp.tdest  = '0;
assign m_axis_rd_rsp.tuser  = '0;
assign m_axis_rd_rsp.tlast  = rd_tlast;
assign m_axis_rd_rsp.tvalid = rd_tvalid && rd_tdest;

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
    .TAG_W(1),
    .ID_EN(1'b0),
    .DEST_EN(1'b0),
    .USER_EN(1'b0)
) sink_desc();

typedef enum logic [1:0] {
    WR_IDLE,
    WR_WAIT_SINK,
    WR_WAIT_DMA
} wr_state_t;

wr_state_t wr_state_reg = WR_IDLE;

logic [63:0] wr_addr_reg = '0;
logic        wr_discard_reg = 1'b0;
logic        wr_job_ready_reg = 1'b0;
logic        wr_err_reg = 1'b0;
logic        wr_trunc_reg = 1'b0;

assign s_wr_job_ready = wr_job_ready_reg;
assign stat_wr_err = wr_err_reg;
assign stat_wr_trunc = wr_trunc_reg;

always_ff @(posedge clk) begin
    wr_job_ready_reg <= 1'b0;
    wr_err_reg <= 1'b0;
    wr_trunc_reg <= 1'b0;

    dma_wr_desc_req.req_src_addr <= '0;
    dma_wr_desc_req.req_src_sel <= '0;
    dma_wr_desc_req.req_src_asid <= '0;
    dma_wr_desc_req.req_dst_sel <= '0;
    dma_wr_desc_req.req_dst_asid <= '0;
    dma_wr_desc_req.req_imm <= '0;
    dma_wr_desc_req.req_imm_en <= 1'b0;
    dma_wr_desc_req.req_tag <= '0;
    dma_wr_desc_req.req_id <= '0;
    dma_wr_desc_req.req_dest <= '0;
    dma_wr_desc_req.req_user <= '0;
    dma_wr_desc_req.req_valid <= dma_wr_desc_req.req_valid && !dma_wr_desc_req.req_ready;

    sink_desc.req_src_addr <= '0;
    sink_desc.req_src_sel <= '0;
    sink_desc.req_src_asid <= '0;
    sink_desc.req_dst_addr <= '0;
    sink_desc.req_dst_sel <= '0;
    sink_desc.req_dst_asid <= '0;
    sink_desc.req_imm <= '0;
    sink_desc.req_imm_en <= 1'b0;
    sink_desc.req_tag <= '0;
    sink_desc.req_id <= '0;
    sink_desc.req_dest <= '0;
    sink_desc.req_user <= '0;
    sink_desc.req_valid <= sink_desc.req_valid && !sink_desc.req_ready;

    case (wr_state_reg)
        WR_IDLE: begin
            if (s_wr_job_valid && !wr_job_ready_reg) begin
                wr_job_ready_reg <= 1'b1;
                wr_addr_reg <= s_wr_job.addr;
                wr_discard_reg <= s_wr_job_discard;

                if (s_wr_job.len > 32'(CHUNK_BYTES)) begin
                    wr_trunc_reg <= 1'b1;
                end

                sink_desc.req_len <= LOCAL_LEN_W'(CHUNK_BYTES);
                sink_desc.req_valid <= 1'b1;
                wr_state_reg <= WR_WAIT_SINK;
            end
        end
        WR_WAIT_SINK: begin
            if (sink_desc.sts_valid) begin
                // data is consumed either way; a discarded job is not written to the host
                if (sink_desc.sts_len != 0 && !wr_discard_reg) begin
                    dma_wr_desc_req.req_dst_addr <= wr_addr_reg;
                    dma_wr_desc_req.req_len <= HOST_LEN_W'(sink_desc.sts_len);
                    dma_wr_desc_req.req_valid <= 1'b1;
                    wr_state_reg <= WR_WAIT_DMA;
                end else begin
                    wr_state_reg <= WR_IDLE;
                end
            end
        end
        WR_WAIT_DMA: begin
            if (dma_wr_desc_sts.sts_valid) begin
                if (dma_wr_desc_sts.sts_error != 0) begin
                    wr_err_reg <= 1'b1;
                end
                wr_state_reg <= WR_IDLE;
            end
        end
        default: begin
            wr_state_reg <= WR_IDLE;
        end
    endcase

    if (rst) begin
        wr_state_reg <= WR_IDLE;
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
) wr_ram_local();

telconic_dma_psdpram #(
    .SIZE(CHUNK_BYTES),
    .PIPELINE(2)
)
wr_ram_inst (
    .clk(clk),
    .rst(rst),
    .dma_ram_wr(wr_ram_local),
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
