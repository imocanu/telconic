// SPDX-License-Identifier: CERN-OHL-S-2.0
/*
 * telconic: one direction of an Ethernet link, in place of two MACs and a cable
 *
 * - A frame leaves without a gap between its beats, then three beats of nothing (FCS, gap,
 *   preamble). A real MAC cannot wait in the middle of a frame: if the network block has no
 *   data there, it is counted (stat_underrun).
 * - Frames of 58 and 59 bytes are made 60 bytes long. telconic sends none that are shorter.
 * - A frame gets a wrong FCS (tuser at its end) by chance: probability bad_p / 65536.
 * - Pause: with obey = 1 no new frame starts while the receiver asks for a pause. The
 *   request takes 64 cycles to get here. A frame that has started is finished.
 * - A transmit completion is given for every frame, as by the MAC.
 */

`resetall
`timescale 1ns / 1ps
`default_nettype none

module telconic_loop_wire #(
    parameter logic [31:0] LFSR_INIT = 32'h1
)
(
    input  wire logic         clk,
    input  wire logic         rst,

    telconic_axis_if.snk      s_axis,
    telconic_axis_if.src      m_axis,
    telconic_axis_if.src      m_axis_cpl,

    input  wire logic         pause_req,
    input  wire logic         obey,
    input  wire logic [15:0]  bad_p,

    output wire logic [31:0]  stat_roce,        // RoCE frames
    output wire logic [31:0]  stat_roce_bad,    // of these with a wrong FCS
    output wire logic [31:0]  stat_nic,         // other frames
    output wire logic [31:0]  stat_underrun,
    output wire logic [31:0]  stat_pause_req,   // cycles the receiver asked for a pause
    output wire logic [31:0]  stat_paused       // cycles a frame waited for it
);

localparam int ID_W = s_axis.ID_W;

logic [31:0] lfsr_reg = LFSR_INIT;
logic [63:0] pause_dly_reg = '0;
logic        in_frame_reg = 1'b0;
logic [1:0]  gap_reg = '0;
logic [3:0]  beat_reg = '0;     // stops at 15
logic        bad_reg = 1'b0;

wire pause = obey && pause_dly_reg[63];
wire start = !in_frame_reg && gap_reg == 0 && !pause;
wire bad = in_frame_reg ? bad_reg : lfsr_reg[15:0] < bad_p;
wire roce = s_axis.tid[ID_W-1];

assign s_axis.tready = in_frame_reg || start;
wire xfer = s_axis.tvalid && s_axis.tready;

logic [63:0] data_reg = '0;
logic [7:0]  keep_reg = '0;
logic        last_reg = 1'b0, user_reg = 1'b0, valid_reg = 1'b0;
logic [ID_W-1:0] id_reg = '0;

logic [31:0] roce_reg = '0, roce_bad_reg = '0, nic_reg = '0, underrun_reg = '0, pause_req_reg = '0, paused_reg = '0;

always_ff @(posedge clk) begin
    pause_dly_reg <= {pause_dly_reg[62:0], pause_req};
    if (gap_reg != 0) gap_reg <= gap_reg - 1;

    valid_reg <= xfer;
    data_reg <= s_axis.tdata;
    keep_reg <= s_axis.tkeep | (beat_reg == 7 ? 8'h0F : 8'h00);
    last_reg <= s_axis.tlast;
    user_reg <= s_axis.tlast && (bad || s_axis.tuser[0]);
    id_reg <= s_axis.tid;

    if (xfer) begin
        in_frame_reg <= !s_axis.tlast;
        bad_reg <= bad;
        beat_reg <= s_axis.tlast ? '0 : beat_reg == '1 ? beat_reg : beat_reg + 1;
        if (s_axis.tlast) begin
            gap_reg <= 2'd3;
            lfsr_reg <= lfsr_next(lfsr_reg);
            roce_reg <= roce_reg + 32'(roce);
            roce_bad_reg <= roce_bad_reg + 32'(roce && bad);
            nic_reg <= nic_reg + 32'(!roce);
        end
    end
    underrun_reg <= underrun_reg + 32'(in_frame_reg && !s_axis.tvalid);
    pause_req_reg <= pause_req_reg + 32'(pause_req);
    paused_reg <= paused_reg + 32'(pause && !in_frame_reg && s_axis.tvalid);

    if (rst) begin
        pause_dly_reg <= '0;
        in_frame_reg <= 1'b0;
        gap_reg <= '0;
        beat_reg <= '0;
        valid_reg <= 1'b0;
        roce_reg <= '0;
        roce_bad_reg <= '0;
        nic_reg <= '0;
        underrun_reg <= '0;
        pause_req_reg <= '0;
        paused_reg <= '0;
    end
end

// the receive side of a MAC has no backpressure, and neither has this
assign m_axis.tdata  = data_reg;
assign m_axis.tkeep  = keep_reg;
assign m_axis.tstrb  = keep_reg;
assign m_axis.tid    = '0;
assign m_axis.tdest  = '0;
assign m_axis.tuser  = user_reg;
assign m_axis.tlast  = last_reg;
assign m_axis.tvalid = valid_reg;

assign m_axis_cpl.tdata  = '0;
assign m_axis_cpl.tkeep  = '1;
assign m_axis_cpl.tstrb  = '1;
assign m_axis_cpl.tid    = id_reg;
assign m_axis_cpl.tdest  = '0;
assign m_axis_cpl.tuser  = '0;
assign m_axis_cpl.tlast  = 1'b1;
assign m_axis_cpl.tvalid = valid_reg && last_reg;

assign stat_roce = roce_reg;
assign stat_roce_bad = roce_bad_reg;
assign stat_nic = nic_reg;
assign stat_underrun = underrun_reg;
assign stat_pause_req = pause_req_reg;
assign stat_paused = paused_reg;

// 32 steps of x^32 + x^22 + x^2 + x + 1
function automatic logic [31:0] lfsr_next(input logic [31:0] s);
    logic [31:0] x;
    x = s;
    for (int i = 0; i < 32; i++) x = {x[30:0], x[31] ^ x[21] ^ x[1] ^ x[0]};
    return x;
endfunction

endmodule

`resetall
