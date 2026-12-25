// SPDX-License-Identifier: CERN-OHL-S-2.0
/*
 * telconic: flat-port wrapper around telconic_pcie_us, shared by all boards
 *
 * telconic_pcie_us has SystemVerilog interface ports, which cannot be top-level
 * ports of a synthesis run. This wrapper flattens them. The parameters are set
 * per board in boards/<board>/board.tcl. The sideband widths are those of the
 * UltraScale+ PCIe hard IP (PCIE4) for a 512-bit or a 256-bit interface.
 *
 * It is for out-of-context synthesis only (size, timing estimate). It is not a
 * board top: there is no PCIe IP, MAC/PHY, clocking or pinout here.
 */

`resetall
`timescale 1ns / 1ps
`default_nettype none

module telconic_ooc #(
    parameter string FAMILY = "virtexuplus",
    parameter int PORTS = 2,
    parameter int PCIE_DATA_W = 512,
    parameter int PCIE_KEEP_W = PCIE_DATA_W/32,
    parameter int CQ_USER_W = PCIE_DATA_W == 512 ? 183 : 88,
    parameter int CC_USER_W = PCIE_DATA_W == 512 ? 81 : 33,
    parameter int RQ_USER_W = PCIE_DATA_W == 512 ? 137 : 62,
    parameter int RC_USER_W = PCIE_DATA_W == 512 ? 161 : 75,
    parameter int RQ_SEQ_NUM_W = 6,
    // PTP clock period in ns = NUM/DEN
    parameter int PTP_CLK_PER_NS_NUM = 512,
    parameter int PTP_CLK_PER_NS_DEN = 165,
    parameter int MAC_DATA_W = 64,
    parameter int MAC_KEEP_W = MAC_DATA_W/8,
    parameter int MAC_TX_ID_W = 8,
    // relative PTP timestamp (PTP_TS_FMT_TOD = 0)
    parameter int PTP_TS_W = 48,
    // RX tuser = {timestamp, bad frame}
    parameter int MAC_RX_USER_W = PTP_TS_W + 1
)
(
    // PCIe
    input  wire logic                                pcie_clk,
    input  wire logic                                pcie_rst,

    input  wire logic [PCIE_DATA_W-1:0]              pcie_cq_tdata,
    input  wire logic [PCIE_KEEP_W-1:0]              pcie_cq_tkeep,
    input  wire logic [CQ_USER_W-1:0]                pcie_cq_tuser,
    input  wire logic                                pcie_cq_tlast,
    input  wire logic                                pcie_cq_tvalid,
    output wire logic                                pcie_cq_tready,

    output wire logic [PCIE_DATA_W-1:0]              pcie_cc_tdata,
    output wire logic [PCIE_KEEP_W-1:0]              pcie_cc_tkeep,
    output wire logic [CC_USER_W-1:0]                pcie_cc_tuser,
    output wire logic                                pcie_cc_tlast,
    output wire logic                                pcie_cc_tvalid,
    input  wire logic                                pcie_cc_tready,

    output wire logic [PCIE_DATA_W-1:0]              pcie_rq_tdata,
    output wire logic [PCIE_KEEP_W-1:0]              pcie_rq_tkeep,
    output wire logic [RQ_USER_W-1:0]                pcie_rq_tuser,
    output wire logic                                pcie_rq_tlast,
    output wire logic                                pcie_rq_tvalid,
    input  wire logic                                pcie_rq_tready,

    input  wire logic [PCIE_DATA_W-1:0]              pcie_rc_tdata,
    input  wire logic [PCIE_KEEP_W-1:0]              pcie_rc_tkeep,
    input  wire logic [RC_USER_W-1:0]                pcie_rc_tuser,
    input  wire logic                                pcie_rc_tlast,
    input  wire logic                                pcie_rc_tvalid,
    output wire logic                                pcie_rc_tready,

    input  wire logic [RQ_SEQ_NUM_W-1:0]             pcie_rq_seq_num0,
    input  wire logic                                pcie_rq_seq_num_vld0,
    input  wire logic [RQ_SEQ_NUM_W-1:0]             pcie_rq_seq_num1,
    input  wire logic                                pcie_rq_seq_num_vld1,

    input  wire logic [2:0]                          cfg_max_payload,
    input  wire logic [2:0]                          cfg_max_read_req,
    input  wire logic [3:0]                          cfg_rcb_status,

    output wire logic [9:0]                          cfg_mgmt_addr,
    output wire logic [7:0]                          cfg_mgmt_function_number,
    output wire logic                                cfg_mgmt_write,
    output wire logic [31:0]                         cfg_mgmt_write_data,
    output wire logic [3:0]                          cfg_mgmt_byte_enable,
    output wire logic                                cfg_mgmt_read,
    input  wire logic [31:0]                         cfg_mgmt_read_data,
    input  wire logic                                cfg_mgmt_read_write_done,

    input  wire logic [7:0]                          cfg_fc_ph,
    input  wire logic [11:0]                         cfg_fc_pd,
    input  wire logic [7:0]                          cfg_fc_nph,
    input  wire logic [11:0]                         cfg_fc_npd,
    input  wire logic [7:0]                          cfg_fc_cplh,
    input  wire logic [11:0]                         cfg_fc_cpld,
    output wire logic [2:0]                          cfg_fc_sel,

    input  wire logic [3:0]                          cfg_interrupt_msi_enable,
    input  wire logic [11:0]                         cfg_interrupt_msi_mmenable,
    input  wire logic                                cfg_interrupt_msi_mask_update,
    input  wire logic [31:0]                         cfg_interrupt_msi_data,
    output wire logic [1:0]                          cfg_interrupt_msi_select,
    output wire logic [31:0]                         cfg_interrupt_msi_int,
    output wire logic [31:0]                         cfg_interrupt_msi_pending_status,
    output wire logic                                cfg_interrupt_msi_pending_status_data_enable,
    output wire logic [1:0]                          cfg_interrupt_msi_pending_status_function_num,
    input  wire logic                                cfg_interrupt_msi_sent,
    input  wire logic                                cfg_interrupt_msi_fail,
    output wire logic [2:0]                          cfg_interrupt_msi_attr,
    output wire logic                                cfg_interrupt_msi_tph_present,
    output wire logic [1:0]                          cfg_interrupt_msi_tph_type,
    output wire logic [7:0]                          cfg_interrupt_msi_tph_st_tag,
    output wire logic [7:0]                          cfg_interrupt_msi_function_number,

    // PTP
    input  wire logic                                ptp_clk,
    input  wire logic                                ptp_rst,
    input  wire logic                                ptp_sample_clk,
    input  wire logic                                ptp_td_sdi,
    output wire logic                                ptp_td_sdo,
    output wire logic                                ptp_pps,
    output wire logic                                ptp_pps_str,
    output wire logic                                ptp_sync_locked,
    output wire logic [63:0]                         ptp_sync_ts_rel,
    output wire logic                                ptp_sync_ts_rel_step,
    output wire logic [95:0]                         ptp_sync_ts_tod,
    output wire logic                                ptp_sync_ts_tod_step,
    output wire logic                                ptp_sync_pps,
    output wire logic                                ptp_sync_pps_str,

    // Ethernet MACs
    input  wire logic [PORTS-1:0]                    mac_tx_clk,
    input  wire logic [PORTS-1:0]                    mac_tx_rst,
    output wire logic [PORTS-1:0][MAC_DATA_W-1:0]    mac_tx_tdata,
    output wire logic [PORTS-1:0][MAC_KEEP_W-1:0]    mac_tx_tkeep,
    output wire logic [PORTS-1:0][MAC_TX_ID_W-1:0]   mac_tx_tid,
    output wire logic [PORTS-1:0]                    mac_tx_tuser,
    output wire logic [PORTS-1:0]                    mac_tx_tlast,
    output wire logic [PORTS-1:0]                    mac_tx_tvalid,
    input  wire logic [PORTS-1:0]                    mac_tx_tready,

    input  wire logic [PORTS-1:0][PTP_TS_W-1:0]      mac_tx_cpl_tdata,
    input  wire logic [PORTS-1:0][MAC_TX_ID_W-1:0]   mac_tx_cpl_tid,
    input  wire logic [PORTS-1:0]                    mac_tx_cpl_tvalid,
    output wire logic [PORTS-1:0]                    mac_tx_cpl_tready,

    input  wire logic [PORTS-1:0]                    mac_rx_clk,
    input  wire logic [PORTS-1:0]                    mac_rx_rst,
    input  wire logic [PORTS-1:0][MAC_DATA_W-1:0]    mac_rx_tdata,
    input  wire logic [PORTS-1:0][MAC_KEEP_W-1:0]    mac_rx_tkeep,
    input  wire logic [PORTS-1:0][MAC_RX_USER_W-1:0] mac_rx_tuser,
    input  wire logic [PORTS-1:0]                    mac_rx_tlast,
    input  wire logic [PORTS-1:0]                    mac_rx_tvalid,

    output wire logic [PORTS-1:0][7:0]               mac_tx_pfc_req
);

if (PCIE_DATA_W != 512 && PCIE_DATA_W != 256)
    $fatal(0, "Error: PCIE_DATA_W must be 256 or 512 (instance %m)");

// ---------------------------------------------------------------------------
// PCIe streams
// ---------------------------------------------------------------------------

telconic_axis_if #(.DATA_W(PCIE_DATA_W), .KEEP_EN(1), .KEEP_W(PCIE_KEEP_W), .USER_EN(1), .USER_W(CQ_USER_W)) axis_cq();
telconic_axis_if #(.DATA_W(PCIE_DATA_W), .KEEP_EN(1), .KEEP_W(PCIE_KEEP_W), .USER_EN(1), .USER_W(CC_USER_W)) axis_cc();
telconic_axis_if #(.DATA_W(PCIE_DATA_W), .KEEP_EN(1), .KEEP_W(PCIE_KEEP_W), .USER_EN(1), .USER_W(RQ_USER_W)) axis_rq();
telconic_axis_if #(.DATA_W(PCIE_DATA_W), .KEEP_EN(1), .KEEP_W(PCIE_KEEP_W), .USER_EN(1), .USER_W(RC_USER_W)) axis_rc();

assign axis_cq.tdata  = pcie_cq_tdata;
assign axis_cq.tkeep  = pcie_cq_tkeep;
assign axis_cq.tstrb  = '1;
assign axis_cq.tid    = '0;
assign axis_cq.tdest  = '0;
assign axis_cq.tuser  = pcie_cq_tuser;
assign axis_cq.tlast  = pcie_cq_tlast;
assign axis_cq.tvalid = pcie_cq_tvalid;
assign pcie_cq_tready = axis_cq.tready;

assign axis_rc.tdata  = pcie_rc_tdata;
assign axis_rc.tkeep  = pcie_rc_tkeep;
assign axis_rc.tstrb  = '1;
assign axis_rc.tid    = '0;
assign axis_rc.tdest  = '0;
assign axis_rc.tuser  = pcie_rc_tuser;
assign axis_rc.tlast  = pcie_rc_tlast;
assign axis_rc.tvalid = pcie_rc_tvalid;
assign pcie_rc_tready = axis_rc.tready;

assign pcie_cc_tdata  = axis_cc.tdata;
assign pcie_cc_tkeep  = axis_cc.tkeep;
assign pcie_cc_tuser  = axis_cc.tuser;
assign pcie_cc_tlast  = axis_cc.tlast;
assign pcie_cc_tvalid = axis_cc.tvalid;
assign axis_cc.tready = pcie_cc_tready;

assign pcie_rq_tdata  = axis_rq.tdata;
assign pcie_rq_tkeep  = axis_rq.tkeep;
assign pcie_rq_tuser  = axis_rq.tuser;
assign pcie_rq_tlast  = axis_rq.tlast;
assign pcie_rq_tvalid = axis_rq.tvalid;
assign axis_rq.tready = pcie_rq_tready;

// ---------------------------------------------------------------------------
// Board control (BRD_CTRL_EN = 0: unused)
// ---------------------------------------------------------------------------

telconic_axis_if #(.DATA_W(32), .KEEP_EN(1), .ID_EN(1), .USER_EN(1)) axis_brd_cmd(), axis_brd_rsp();

assign axis_brd_cmd.tready = 1'b1;
assign axis_brd_rsp.tdata  = '0;
assign axis_brd_rsp.tkeep  = '0;
assign axis_brd_rsp.tstrb  = '0;
assign axis_brd_rsp.tid    = '0;
assign axis_brd_rsp.tdest  = '0;
assign axis_brd_rsp.tuser  = '0;
assign axis_brd_rsp.tlast  = 1'b0;
assign axis_brd_rsp.tvalid = 1'b0;

// ---------------------------------------------------------------------------
// MAC streams
// ---------------------------------------------------------------------------

telconic_axis_if #(.DATA_W(MAC_DATA_W), .ID_EN(1), .ID_W(MAC_TX_ID_W), .USER_EN(1), .USER_W(1)) axis_tx[PORTS]();
telconic_axis_if #(.DATA_W(PTP_TS_W), .KEEP_EN(0), .KEEP_W(1), .ID_EN(1), .ID_W(MAC_TX_ID_W)) axis_tx_cpl[PORTS]();
telconic_axis_if #(.DATA_W(MAC_DATA_W), .USER_EN(1), .USER_W(MAC_RX_USER_W)) axis_rx[PORTS]();

logic       tx_clk[PORTS];
logic       tx_rst[PORTS];
logic       rx_clk[PORTS];
logic       rx_rst[PORTS];
wire  [7:0] pfc_req[PORTS];

for (genvar p = 0; p < PORTS; p++) begin : mac

    assign tx_clk[p] = mac_tx_clk[p];
    assign tx_rst[p] = mac_tx_rst[p];
    assign rx_clk[p] = mac_rx_clk[p];
    assign rx_rst[p] = mac_rx_rst[p];

    assign mac_tx_tdata[p]   = axis_tx[p].tdata;
    assign mac_tx_tkeep[p]   = axis_tx[p].tkeep;
    assign mac_tx_tid[p]     = axis_tx[p].tid;
    assign mac_tx_tuser[p]   = axis_tx[p].tuser[0];
    assign mac_tx_tlast[p]   = axis_tx[p].tlast;
    assign mac_tx_tvalid[p]  = axis_tx[p].tvalid;
    assign axis_tx[p].tready = mac_tx_tready[p];

    assign axis_tx_cpl[p].tdata  = mac_tx_cpl_tdata[p];
    assign axis_tx_cpl[p].tkeep  = '1;
    assign axis_tx_cpl[p].tstrb  = '1;
    assign axis_tx_cpl[p].tid    = mac_tx_cpl_tid[p];
    assign axis_tx_cpl[p].tdest  = '0;
    assign axis_tx_cpl[p].tuser  = '0;
    assign axis_tx_cpl[p].tlast  = 1'b1;
    assign axis_tx_cpl[p].tvalid = mac_tx_cpl_tvalid[p];
    assign mac_tx_cpl_tready[p]  = axis_tx_cpl[p].tready;

    // the MAC receive stream has no backpressure
    assign axis_rx[p].tdata  = mac_rx_tdata[p];
    assign axis_rx[p].tkeep  = mac_rx_tkeep[p];
    assign axis_rx[p].tstrb  = mac_rx_tkeep[p];
    assign axis_rx[p].tid    = '0;
    assign axis_rx[p].tdest  = '0;
    assign axis_rx[p].tuser  = mac_rx_tuser[p];
    assign axis_rx[p].tlast  = mac_rx_tlast[p];
    assign axis_rx[p].tvalid = mac_rx_tvalid[p];

    assign mac_tx_pfc_req[p] = pfc_req[p];

end

// ---------------------------------------------------------------------------
// telconic
// ---------------------------------------------------------------------------

telconic_pcie_us #(
    .SIM(1'b0),
    .VENDOR("XILINX"),
    .FAMILY(FAMILY),
    .PORTS(PORTS),
    .PTP_CLK_PER_NS_NUM(PTP_CLK_PER_NS_NUM),
    .PTP_CLK_PER_NS_DEN(PTP_CLK_PER_NS_DEN),
    .RQ_SEQ_NUM_W(RQ_SEQ_NUM_W)
)
telconic_inst (
    .pcie_clk(pcie_clk),
    .pcie_rst(pcie_rst),
    .s_axis_pcie_cq(axis_cq),
    .m_axis_pcie_cc(axis_cc),
    .m_axis_pcie_rq(axis_rq),
    .s_axis_pcie_rc(axis_rc),

    .m_axis_brd_ctrl_cmd(axis_brd_cmd),
    .s_axis_brd_ctrl_rsp(axis_brd_rsp),

    .mac_tx_clk(tx_clk),
    .mac_tx_rst(tx_rst),
    .mac_axis_tx(axis_tx),
    .mac_axis_tx_cpl(axis_tx_cpl),
    .mac_rx_clk(rx_clk),
    .mac_rx_rst(rx_rst),
    .mac_axis_rx(axis_rx),
    .mac_tx_pfc_req(pfc_req),

    // sequence numbers, cfg_* and PTP ports
    .*
);

endmodule

`resetall
