// SPDX-License-Identifier: CERN-OHL-S-2.0
/*
 * telconic: transmit checksum insertion
 *
 * s_axis.tuser[16:1] is the checksum command of the frame, the same on every
 * beat (tuser[0] is not used):
 *
 *   [15]    enable
 *   [14:8]  offset: position of the checksum field, relative to start
 *   [7:0]   start: first byte that is summed, from the start of the frame
 *
 * The sum runs to the end of the frame and includes the checksum field, which
 * software sets to the pseudo header sum. The inverted sum replaces the field; a result of 0 is sent as 0xFFFF, because 0 means "no checksum"
 * in UDP. A frame that ends before the end of the field is sent unchanged.
 *
 * Frames with a checksum wait in a FIFO until the sum is known. Other frames
 * pass without waiting for their end.
 */

`resetall
`timescale 1ns / 1ps
`default_nettype none

module telconic_nic_tx_csum #(
    // longest frame in bytes (power of 2)
    parameter int MAX_FRAME = 4096
)
(
    input  wire logic     clk,
    input  wire logic     rst,

    telconic_axis_if.snk  s_axis,
    telconic_axis_if.src  m_axis
);

localparam int DATA_W = s_axis.DATA_W;
localparam int KEEP_W = DATA_W/8;
localparam int CL_KEEP_W = $clog2(KEEP_W);

// room for two frames: one leaves while the next one is summed
localparam int FIFO_DEPTH = 2*MAX_FRAME/KEEP_W;

// frames in the FIFO; stop early, because commands arrive with a delay
localparam int CMD_DEPTH = 32;
localparam int CMD_LIMIT = CMD_DEPTH-8;

localparam int CMD_DELAY = 3; // latency of telconic_nic_csum
localparam int POS_W = 9;

if (m_axis.DATA_W != DATA_W || 2**CL_KEEP_W != KEEP_W)
    $fatal(0, "Error: unsupported data width (instance %m)");

if (s_axis.USER_W < 17)
    $fatal(0, "Error: tuser too small for the checksum command (instance %m)");

wire       cmd_en = s_axis.tuser[16];
wire [6:0] cmd_offset = s_axis.tuser[15:9];
wire [7:0] cmd_start = s_axis.tuser[8:1];

wire fifo_s_ready;
wire [$clog2(CMD_DEPTH):0] cmd_count;

assign s_axis.tready = fifo_s_ready && cmd_count < CMD_LIMIT;

wire s_xfer = s_axis.tvalid && s_axis.tready;

// tkeep is contiguous: store the index of the last valid byte
logic [CL_KEEP_W-1:0] s_last_idx;

always_comb begin
    s_last_idx = '0;
    for (int i = 0; i < KEEP_W; i++) begin
        if (s_axis.tkeep[i]) s_last_idx = CL_KEEP_W'(i);
    end
end

// ---------------------------------------------------------------------------
// Sum and command, one per frame and in frame order
// ---------------------------------------------------------------------------

wire [15:0] sum;

telconic_nic_csum #(
    .DATA_W(DATA_W),
    .START_W(8)
)
csum_inst (
    .clk(clk),
    .rst(rst),
    .start(cmd_start),
    .data(s_axis.tdata),
    .keep(s_axis.tkeep),
    .last(s_axis.tlast),
    .valid(s_xfer),
    .sum(sum),
    .sum_valid()
);

logic        s_first_reg = 1'b1;
logic [15:0] s_ofs_reg = '0;

wire [POS_W-1:0] s_pos = POS_W'(cmd_start) + POS_W'(cmd_offset);
// second byte of the field is inside the frame (last beat only)
wire s_fits = 17'(s_pos) + 17'd1 <= 17'(s_ofs_reg) + 17'(s_last_idx);

logic [CMD_DELAY-1:0] cmd_valid_pipe_reg = '0;
logic [CMD_DELAY-1:0] cmd_en_pipe_reg = '0;
logic [POS_W-1:0]     cmd_pos_pipe_reg[CMD_DELAY] = '{default: '0};

always_ff @(posedge clk) begin
    if (s_xfer) begin
        s_first_reg <= s_axis.tlast;
        s_ofs_reg <= s_axis.tlast ? '0 : s_ofs_reg + 16'(KEEP_W);
    end

    cmd_valid_pipe_reg <= {cmd_valid_pipe_reg[CMD_DELAY-2:0], s_xfer && (cmd_en ? s_axis.tlast : s_first_reg)};
    cmd_en_pipe_reg <= {cmd_en_pipe_reg[CMD_DELAY-2:0], cmd_en && s_fits};
    cmd_pos_pipe_reg[0] <= s_pos;
    for (int i = 1; i < CMD_DELAY; i++) begin
        cmd_pos_pipe_reg[i] <= cmd_pos_pipe_reg[i-1];
    end

    if (rst) begin
        s_first_reg <= 1'b1;
        s_ofs_reg <= '0;
        cmd_valid_pipe_reg <= '0;
    end
end

wire [15:0] csum = sum == 16'hffff ? 16'hffff : ~sum;

wire             cmd_m_en;
wire [POS_W-1:0] cmd_m_pos;
wire [15:0]      cmd_m_csum;
wire             cmd_m_valid;
wire             cmd_m_ready;

telconic_sync_fifo #(
    .WIDTH(1+POS_W+16),
    .DEPTH(CMD_DEPTH)
)
cmd_fifo_inst (
    .clk(clk),
    .rst(rst),
    .s_data({cmd_en_pipe_reg[CMD_DELAY-1], cmd_pos_pipe_reg[CMD_DELAY-1], csum}),
    .s_valid(cmd_valid_pipe_reg[CMD_DELAY-1]),
    .s_ready(),
    .m_data({cmd_m_en, cmd_m_pos, cmd_m_csum}),
    .m_valid(cmd_m_valid),
    .m_ready(cmd_m_ready),
    .count(cmd_count)
);

// ---------------------------------------------------------------------------
// Frame data
// ---------------------------------------------------------------------------

wire [DATA_W-1:0]    fifo_data;
wire [CL_KEEP_W-1:0] fifo_last_idx;
wire                 fifo_last;
wire                 fifo_m_valid;
wire                 fifo_m_ready;

telconic_sync_fifo #(
    .WIDTH(1+CL_KEEP_W+DATA_W),
    .DEPTH(FIFO_DEPTH),
    .RAM_STYLE("block")
)
data_fifo_inst (
    .clk(clk),
    .rst(rst),
    .s_data({s_axis.tlast, s_last_idx, s_axis.tdata}),
    .s_valid(s_xfer),
    .s_ready(fifo_s_ready),
    .m_data({fifo_last, fifo_last_idx, fifo_data}),
    .m_valid(fifo_m_valid),
    .m_ready(fifo_m_ready),
    .count()
);

// ---------------------------------------------------------------------------
// Insertion
// ---------------------------------------------------------------------------

logic [15:0]       m_ofs_reg = '0;

logic [DATA_W-1:0] m_axis_tdata_reg = '0;
logic [KEEP_W-1:0] m_axis_tkeep_reg = '0;
logic              m_axis_tlast_reg = 1'b0;
logic              m_axis_tvalid_reg = 1'b0;

wire out_ready = !m_axis_tvalid_reg || m_axis.tready;

assign fifo_m_ready = out_ready && cmd_m_valid;
assign cmd_m_ready = out_ready && fifo_m_valid && fifo_last;

assign m_axis.tdata = m_axis_tdata_reg;
assign m_axis.tkeep = m_axis_tkeep_reg;
assign m_axis.tstrb = m_axis_tkeep_reg;
assign m_axis.tid = '0;
assign m_axis.tdest = '0;
assign m_axis.tuser = '0;
assign m_axis.tlast = m_axis_tlast_reg;
assign m_axis.tvalid = m_axis_tvalid_reg;

always_ff @(posedge clk) begin
    if (out_ready) begin
        m_axis_tvalid_reg <= fifo_m_valid && cmd_m_valid;
        m_axis_tlast_reg <= fifo_last;

        for (int i = 0; i < KEEP_W; i++) begin
            m_axis_tkeep_reg[i] <= !fifo_last || CL_KEEP_W'(i) <= fifo_last_idx;

            m_axis_tdata_reg[i*8 +: 8] <= fifo_data[i*8 +: 8];
            if (cmd_m_en && m_ofs_reg + 16'(i) == 16'(cmd_m_pos)) begin
                m_axis_tdata_reg[i*8 +: 8] <= cmd_m_csum[15:8];
            end
            if (cmd_m_en && m_ofs_reg + 16'(i) == 16'(cmd_m_pos) + 16'd1) begin
                m_axis_tdata_reg[i*8 +: 8] <= cmd_m_csum[7:0];
            end
        end

        if (fifo_m_valid && cmd_m_valid) begin
            m_ofs_reg <= fifo_last ? '0 : m_ofs_reg + 16'(KEEP_W);
        end
    end

    if (rst) begin
        m_ofs_reg <= '0;
        m_axis_tvalid_reg <= 1'b0;
    end
end

endmodule

`resetall
