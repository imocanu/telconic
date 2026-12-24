// SPDX-License-Identifier: CERN-OHL-S-2.0
/*
 * telconic: NIC port drop and error counters, features (AXI-Lite, read only)
 *
 * Mapped at offset 0x8000 of each port's host register window. Register 4*k is
 * counter k; other addresses read 0 and writes are ignored.
 *
 *   0x00  RX FIFO overflow: host DMA did not keep up, frame dropped
 *   0x04  RX bad frame: marked bad by the MAC (e.g. FCS error), frame dropped
 *   0x08  RX no descriptor: receive queue empty or disabled, frame dropped
 *   0x0C  RX oversize: frame longer than the packet buffer, truncated
 *   0x10  RX short host buffer: frame longer than its descriptor, truncated
 *   0x14  TX oversize: descriptor longer than the packet buffer, truncated
 *   0x18  Completion lost: completion queue full or disabled
 *   0x1C  Event lost: event queue full or disabled
 *   0x20  DMA read errors (descriptors and TX data)
 *   0x24  DMA write errors (RX data, completions and events)
 *   0x80  Features: bit 0 RX checksum, bit 1 TX checksum
 *
 * Counters are 32 bits and wrap; software takes differences. Only a reset
 * clears them. On the RDMA port, RoCE frames are split off before the NIC and
 * have their own counters (see telconic_rdma_regs).
 */

`resetall
`timescale 1ns / 1ps
`default_nettype none

module telconic_nic_drop_cnt #(
    parameter int CNT_N = 10,
    parameter logic [31:0] FEATURES = '0
)
(
    input  wire logic              clk,
    input  wire logic              rst,

    /*
     * Control register interface
     */
    telconic_axil_if.wr_slv        s_axil_wr,
    telconic_axil_if.rd_slv        s_axil_rd,

    /*
     * Events, one-cycle pulses
     */
    input  wire logic [CNT_N-1:0]  inc
);

if (s_axil_rd.DATA_W != 32)
    $fatal(0, "Error: AXI data width must be 32 (instance %m)");

localparam int IDX_W = s_axil_rd.ADDR_W-2;
localparam int FEATURES_IDX = 32;

if (CNT_N > FEATURES_IDX)
    $fatal(0, "Error: too many counters (instance %m)");

logic [CNT_N-1:0] inc_reg = '0;
logic [31:0] cnt_reg[CNT_N] = '{default: '0};

logic s_axil_wready_reg = 1'b0;
logic s_axil_bvalid_reg = 1'b0;
logic s_axil_arready_reg = 1'b0;
logic [31:0] s_axil_rdata_reg = '0;
logic s_axil_rvalid_reg = 1'b0;

assign s_axil_wr.awready = s_axil_wready_reg;
assign s_axil_wr.wready = s_axil_wready_reg;
assign s_axil_wr.bresp = '0;
assign s_axil_wr.buser = '0;
assign s_axil_wr.bvalid = s_axil_bvalid_reg;

assign s_axil_rd.arready = s_axil_arready_reg;
assign s_axil_rd.rdata = s_axil_rdata_reg;
assign s_axil_rd.rresp = '0;
assign s_axil_rd.ruser = '0;
assign s_axil_rd.rvalid = s_axil_rvalid_reg;

wire [IDX_W-1:0] rd_idx = s_axil_rd.araddr[2 +: IDX_W];

always_ff @(posedge clk) begin
    inc_reg <= inc;

    for (int k = 0; k < CNT_N; k++) begin
        if (inc_reg[k]) cnt_reg[k] <= cnt_reg[k] + 1;
    end

    // accept and ignore writes
    s_axil_wready_reg <= 1'b0;
    s_axil_bvalid_reg <= s_axil_bvalid_reg && !s_axil_wr.bready;

    if (s_axil_wr.awvalid && s_axil_wr.wvalid && !s_axil_wready_reg && !s_axil_bvalid_reg) begin
        s_axil_wready_reg <= 1'b1;
        s_axil_bvalid_reg <= 1'b1;
    end

    s_axil_arready_reg <= 1'b0;
    s_axil_rvalid_reg <= s_axil_rvalid_reg && !s_axil_rd.rready;

    if (s_axil_rd.arvalid && !s_axil_arready_reg && !s_axil_rvalid_reg) begin
        s_axil_arready_reg <= 1'b1;
        s_axil_rvalid_reg <= 1'b1;
        s_axil_rdata_reg <= '0;
        for (int k = 0; k < CNT_N; k++) begin
            if (rd_idx == IDX_W'(k)) s_axil_rdata_reg <= cnt_reg[k];
        end
        if (rd_idx == IDX_W'(FEATURES_IDX)) s_axil_rdata_reg <= FEATURES;
    end

    if (rst) begin
        inc_reg <= '0;
        cnt_reg <= '{default: '0};
        s_axil_wready_reg <= 1'b0;
        s_axil_bvalid_reg <= 1'b0;
        s_axil_arready_reg <= 1'b0;
        s_axil_rvalid_reg <= 1'b0;
    end
end

endmodule

`resetall
