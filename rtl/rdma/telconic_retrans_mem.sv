// SPDX-License-Identifier: CERN-OHL-S-2.0
/*
 * telconic: on-chip retransmission buffer for the RoCE engine
 *
 * telconic_roce_mux_retrans copies every outgoing WRITE/SEND packet to card
 * memory and reads it back on retry. It addresses one PMTU slot per
 * (vfid, pid, outstanding index):
 *   addr = ({vfid, pid, offs} << log2(PMTU)) << RDMA_MEM_SHIFT(27)
 * This module keeps 2**SLOT_W slots of PMTU bytes in block/ultra RAM and
 * takes the slot index from addr[ADDR_SHIFT +: SLOT_W].
 *
 * SLOT_W = 4 + log2(QPs): e.g. SLOT_W = 6 keeps 4 QPs x 16 outstanding
 * packets = 256 KB. Slots of QPs beyond that alias, so software must limit
 * the number of active QPs to 2**(SLOT_W-4).
 */

`resetall
`timescale 1ns / 1ps
`default_nettype none

module telconic_retrans_mem #(
    parameter int SLOT_W = 6,
    parameter int PMTU_BYTES = telconic_pkg::PMTU_BYTES,
    parameter int ADDR_SHIFT = 27 + $clog2(PMTU_BYTES)
)
(
    input  wire logic                clk,
    input  wire logic                rst,

    input  telconic_pkg::rt_cmd_t    s_wr_cmd,
    input  wire logic                s_wr_cmd_valid,
    output wire logic                s_wr_cmd_ready,
    telconic_axis_if.snk                 s_axis_wr,

    input  telconic_pkg::rt_cmd_t    s_rd_cmd,
    input  wire logic                s_rd_cmd_valid,
    output wire logic                s_rd_cmd_ready,
    telconic_axis_if.src                 m_axis_rd
);

localparam int DATA_W = s_axis_wr.DATA_W;
localparam int BYTES = DATA_W/8;
localparam int BEATS_PER_SLOT = PMTU_BYTES / BYTES;
localparam int BEAT_W = $clog2(BEATS_PER_SLOT);
localparam int MEM_AW = SLOT_W + BEAT_W;

(* ram_style = "ultra" *)
logic [DATA_W-1:0] mem[2**MEM_AW];

// ---------------------------------------------------------------------------
// Write
// ---------------------------------------------------------------------------

logic             wr_active_reg = 1'b0;
logic [MEM_AW-1:0] wr_ptr_reg = '0;

assign s_wr_cmd_ready = !wr_active_reg;
assign s_axis_wr.tready = wr_active_reg;

always_ff @(posedge clk) begin
    if (!wr_active_reg) begin
        if (s_wr_cmd_valid) begin
            wr_ptr_reg <= {s_wr_cmd.addr[ADDR_SHIFT +: SLOT_W], BEAT_W'(0)};
            wr_active_reg <= 1'b1;
        end
    end else if (s_axis_wr.tvalid) begin
        mem[wr_ptr_reg] <= s_axis_wr.tdata;
        wr_ptr_reg <= wr_ptr_reg + 1;
        if (s_axis_wr.tlast) begin
            wr_active_reg <= 1'b0;
        end
    end

    if (rst) begin
        wr_active_reg <= 1'b0;
    end
end

// ---------------------------------------------------------------------------
// Read: issue RAM reads while the output FIFO has room
// ---------------------------------------------------------------------------

logic              rd_active_reg = 1'b0;
logic [MEM_AW-1:0] rd_ptr_reg = '0;
logic [31:0]       rd_rem_reg = '0;

logic              ram_rd_valid_reg = 1'b0;
logic [DATA_W-1:0] ram_rd_data_reg = '0;
logic [BYTES-1:0]  ram_rd_keep_reg = '0;
logic              ram_rd_last_reg = 1'b0;

wire [3:0] out_fifo_count;
wire       out_fifo_s_ready;

wire rd_issue = rd_active_reg && (out_fifo_count + 4'(ram_rd_valid_reg)) < 4'd6;

assign s_rd_cmd_ready = !rd_active_reg;

always_ff @(posedge clk) begin
    ram_rd_valid_reg <= 1'b0;

    if (!rd_active_reg) begin
        if (s_rd_cmd_valid && s_rd_cmd.len != 0) begin
            rd_ptr_reg <= {s_rd_cmd.addr[ADDR_SHIFT +: SLOT_W], BEAT_W'(0)};
            rd_rem_reg <= s_rd_cmd.len;
            rd_active_reg <= 1'b1;
        end
    end else if (rd_issue) begin
        ram_rd_valid_reg <= 1'b1;
        ram_rd_data_reg <= mem[rd_ptr_reg];
        rd_ptr_reg <= rd_ptr_reg + 1;

        if (rd_rem_reg <= 32'(BYTES)) begin
            ram_rd_keep_reg <= {BYTES{1'b1}} >> (BYTES - rd_rem_reg);
            ram_rd_last_reg <= 1'b1;
            rd_rem_reg <= '0;
            rd_active_reg <= 1'b0;
        end else begin
            ram_rd_keep_reg <= {BYTES{1'b1}};
            ram_rd_last_reg <= 1'b0;
            rd_rem_reg <= rd_rem_reg - 32'(BYTES);
        end
    end

    if (rst) begin
        rd_active_reg <= 1'b0;
        ram_rd_valid_reg <= 1'b0;
    end
end

wire [DATA_W+BYTES:0] out_fifo_m_data;
wire                  out_fifo_m_valid;

telconic_sync_fifo #(
    .WIDTH(DATA_W+BYTES+1),
    .DEPTH(8)
)
out_fifo_inst (
    .clk(clk),
    .rst(rst),
    .s_data({ram_rd_last_reg, ram_rd_keep_reg, ram_rd_data_reg}),
    .s_valid(ram_rd_valid_reg),
    .s_ready(out_fifo_s_ready),
    .m_data(out_fifo_m_data),
    .m_valid(out_fifo_m_valid),
    .m_ready(m_axis_rd.tready),
    .count(out_fifo_count)
);

assign m_axis_rd.tdata  = out_fifo_m_data[0 +: DATA_W];
assign m_axis_rd.tkeep  = out_fifo_m_data[DATA_W +: BYTES];
assign m_axis_rd.tstrb  = out_fifo_m_data[DATA_W +: BYTES];
assign m_axis_rd.tid    = '0;
assign m_axis_rd.tdest  = '0;
assign m_axis_rd.tuser  = '0;
assign m_axis_rd.tlast  = out_fifo_m_data[DATA_W+BYTES];
assign m_axis_rd.tvalid = out_fifo_m_valid;

endmodule

`resetall
