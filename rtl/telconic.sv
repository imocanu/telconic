// SPDX-License-Identifier: CERN-OHL-S-2.0
/*
 * telconic: Ethernet NIC with a RoCEv2 RDMA engine
 *
 * Drop-in replacement for telconic_nic_core: same ports and parameters, plus the
 * RDMA parameters below. The NIC core (telconic_nic_core) is instantiated unchanged; telconic
 * adds around it:
 *   - an AXI-Lite split: NIC core in the lower half of the BAR, the RDMA
 *     register window (64 KB) at RDMA_BASE_ADDR
 *   - a 2-port DMA mux: port 0 = NIC core, port 1 = RDMA DMA client
 *     (the DMA interfaces need one more TAG and RAM select bit than
 *     telconic_nic_core; telconic_pcie_us provides them)
 *   - telconic_net_shim on port RDMA_PORT, between the MAC and NIC core
 *   - telconic_rdma: registers, RoCE engine, DMA client, retransmission buffer
 *
 * Ports other than RDMA_PORT connect straight through to NIC core.
 *
 *            +------------------------ telconic ------------------------+
 *  MAC[p] -->| net_shim[RDMA_PORT] --> telconic_nic_core (Ethernet NIC)    |
 *            |    |  ^                       |                           |
 *            |    v  |                       |  DMA mux port 0           |
 *            | telconic_rdma ----------------+--DMA mux port 1--> PCIe   |
 *  AXI-Lite->| split: core (low half) / RDMA regs (RDMA_BASE_ADDR)      |
 *            +----------------------------------------------------------+
 */

`resetall
`timescale 1ns / 1ps
`default_nettype none

module telconic #(
    // simulation (set to avoid vendor primitives)
    parameter logic SIM = 1'b0,
    // vendor ("GENERIC", "XILINX", "ALTERA")
    parameter string VENDOR = "XILINX",
    // device family
    parameter string FAMILY = "virtexuplus",

    // FW ID
    parameter FPGA_ID = 32'hDEADBEEF,
    parameter FW_ID = 32'h0000C001,
    parameter FW_VER = 32'h000_01_000,
    parameter BOARD_ID = 32'h1234_0000,
    parameter BOARD_VER = 32'h001_00_000,
    parameter BUILD_DATE = 32'd602976000,
    parameter GIT_HASH = 32'h5f87c2e8,
    parameter RELEASE_INFO = 32'h00000000,

    // Structural configuration
    parameter PORTS = 2,
    parameter logic BRD_CTRL_EN = 1'b0,
    parameter SYS_CLK_PER_NS_NUM = 4,
    parameter SYS_CLK_PER_NS_DEN = 1,

    // Queue configuration
    parameter WQN_W = 5,
    parameter CQN_W = WQN_W,

    // PTP configuration
    parameter logic PTP_TS_EN = 1'b1,
    parameter logic PTP_TS_FMT_TOD = 1'b0,
    parameter PTP_CLK_PER_NS_NUM = 512,
    parameter PTP_CLK_PER_NS_DEN = 165,

    // RDMA configuration
    // Ethernet port carrying RoCEv2
    parameter int RDMA_PORT = 0,
    // neighbor table entries (IPv4 -> MAC)
    parameter int NEIGH_N = 8,
    // retransmission buffer: 2**RT_SLOT_W slots of PMTU bytes (16 per QP)
    parameter int RT_SLOT_W = 6,
    // DCQCN congestion control state for 2**CC_W QPs
    parameter int CC_W = 4,
    // interrupt number used for RDMA completions (shared MSI vector space
    // with the NIC core; pick one the core's event queues do not use)
    parameter int RDMA_IRQ = 31
)
(
    input  wire logic              clk,
    input  wire logic              rst,

    /*
     * Control register interface
     */
    telconic_axil_if.wr_slv            s_axil_ctrl_wr,
    telconic_axil_if.rd_slv            s_axil_ctrl_rd,

    /*
     * DMA
     */
    telconic_dma_desc_if.req_src       dma_rd_desc_req,
    telconic_dma_desc_if.sts_snk       dma_rd_desc_sts,
    telconic_dma_desc_if.req_src       dma_wr_desc_req,
    telconic_dma_desc_if.sts_snk       dma_wr_desc_sts,
    telconic_dma_ram_if.wr_slv         dma_ram_wr,
    telconic_dma_ram_if.rd_slv         dma_ram_rd,

    /*
     * Interrupts
     */
    telconic_axis_if.src               m_axis_irq,

    /*
     * Board control
     */
    telconic_axis_if.src               m_axis_brd_ctrl_cmd,
    telconic_axis_if.snk               s_axis_brd_ctrl_rsp,

    /*
     * PTP
     */
    input  wire logic              ptp_clk = 1'b0,
    input  wire logic              ptp_rst = 1'b0,
    input  wire logic              ptp_sample_clk = 1'b0,
    input  wire logic              ptp_td_sdi = 1'b0,
    output wire logic              ptp_td_sdo,
    output wire logic              ptp_pps,
    output wire logic              ptp_pps_str,
    output wire logic              ptp_sync_locked,
    output wire logic [63:0]       ptp_sync_ts_rel,
    output wire logic              ptp_sync_ts_rel_step,
    output wire logic [95:0]       ptp_sync_ts_tod,
    output wire logic              ptp_sync_ts_tod_step,
    output wire logic              ptp_sync_pps,
    output wire logic              ptp_sync_pps_str,

    /*
     * Ethernet
     */
    input  wire logic              mac_tx_clk[PORTS],
    input  wire logic              mac_tx_rst[PORTS],
    telconic_axis_if.src               mac_axis_tx[PORTS],
    telconic_axis_if.snk               mac_axis_tx_cpl[PORTS],

    input  wire logic              mac_rx_clk[PORTS],
    input  wire logic              mac_rx_rst[PORTS],
    telconic_axis_if.snk               mac_axis_rx[PORTS],

    /*
     * PFC pause requests (mac_tx_clk), connect to the MAC's tx_pfc_req
     */
    output wire logic [7:0]        mac_tx_pfc_req[PORTS]
);

localparam AXIL_ADDR_W = s_axil_ctrl_wr.ADDR_W;
localparam AXIL_DATA_W = s_axil_ctrl_wr.DATA_W;

localparam RDMA_WIN_ADDR_W = 16;
localparam logic [AXIL_ADDR_W-1:0] RDMA_BASE_ADDR = AXIL_ADDR_W'(1) << (AXIL_ADDR_W-1);

localparam RAM_SEGS = dma_ram_wr.SEGS;
localparam RAM_SEG_ADDR_W = dma_ram_wr.SEG_ADDR_W;
localparam RAM_SEG_DATA_W = dma_ram_wr.SEG_DATA_W;
localparam RAM_SEG_BE_W = dma_ram_wr.SEG_BE_W;
localparam RAM_SEL_W = dma_ram_wr.SEL_W;

localparam NET_W = telconic_pkg::NET_W;

localparam SYS_CLK_CYC_PER_US = (1000*SYS_CLK_PER_NS_DEN+SYS_CLK_PER_NS_NUM-1)/SYS_CLK_PER_NS_NUM;

localparam IRQN_W = m_axis_irq.DATA_W;

if (RDMA_IRQ < 0 || RDMA_IRQ >= 2**IRQN_W)
    $fatal(0, "Error: RDMA_IRQ out of range (instance %m)");

if (RDMA_PORT >= PORTS)
    $fatal(0, "Error: RDMA_PORT out of range (instance %m)");

if (AXIL_ADDR_W - 1 < RDMA_WIN_ADDR_W)
    $fatal(0, "Error: control BAR too small for the RDMA window (instance %m)");

// ---------------------------------------------------------------------------
// AXI-Lite split
// ---------------------------------------------------------------------------

telconic_axil_if #(
    .DATA_W(AXIL_DATA_W),
    .ADDR_W(AXIL_ADDR_W),
    .STRB_W(s_axil_ctrl_wr.STRB_W),
    .AWUSER_EN(s_axil_ctrl_wr.AWUSER_EN),
    .AWUSER_W(s_axil_ctrl_wr.AWUSER_W),
    .WUSER_EN(s_axil_ctrl_wr.WUSER_EN),
    .WUSER_W(s_axil_ctrl_wr.WUSER_W),
    .BUSER_EN(s_axil_ctrl_wr.BUSER_EN),
    .BUSER_W(s_axil_ctrl_wr.BUSER_W),
    .ARUSER_EN(s_axil_ctrl_wr.ARUSER_EN),
    .ARUSER_W(s_axil_ctrl_wr.ARUSER_W),
    .RUSER_EN(s_axil_ctrl_wr.RUSER_EN),
    .RUSER_W(s_axil_ctrl_wr.RUSER_W)
)
axil_split[2]();

telconic_axil_interconnect_1s #(
    .M_COUNT(2),
    .ADDR_W(AXIL_ADDR_W),
    .M_REGIONS(1),
    .M_BASE_ADDR({RDMA_BASE_ADDR, AXIL_ADDR_W'(0)}),
    .M_ADDR_W({32'(RDMA_WIN_ADDR_W), 32'(AXIL_ADDR_W-1)}),
    .M_SECURE(2'b00)
)
axil_split_inst (
    .clk(clk),
    .rst(rst),
    .s_axil_wr(s_axil_ctrl_wr),
    .s_axil_rd(s_axil_ctrl_rd),
    .m_axil_wr(axil_split),
    .m_axil_rd(axil_split)
);

// ---------------------------------------------------------------------------
// DMA mux: 0 = NIC core, 1 = RDMA
// ---------------------------------------------------------------------------

telconic_dma_desc_if #(
    .SRC_ADDR_W(dma_rd_desc_req.SRC_ADDR_W),
    .SRC_SEL_EN(dma_rd_desc_req.SRC_SEL_EN),
    .SRC_SEL_W(dma_rd_desc_req.SRC_SEL_W),
    .SRC_ASID_EN(dma_rd_desc_req.SRC_ASID_EN),
    .DST_ADDR_W(dma_rd_desc_req.DST_ADDR_W),
    .DST_SEL_EN(dma_rd_desc_req.DST_SEL_EN),
    .DST_SEL_W(dma_rd_desc_req.DST_SEL_W-1),
    .DST_ASID_EN(dma_rd_desc_req.DST_ASID_EN),
    .IMM_EN(dma_rd_desc_req.IMM_EN),
    .LEN_W(dma_rd_desc_req.LEN_W),
    .TAG_W(dma_rd_desc_req.TAG_W-1),
    .ID_EN(dma_rd_desc_req.ID_EN),
    .DEST_EN(dma_rd_desc_req.DEST_EN),
    .USER_EN(dma_rd_desc_req.USER_EN)
) dma_rd_desc_int[2]();

telconic_dma_desc_if #(
    .SRC_ADDR_W(dma_wr_desc_req.SRC_ADDR_W),
    .SRC_SEL_EN(dma_wr_desc_req.SRC_SEL_EN),
    .SRC_SEL_W(dma_wr_desc_req.SRC_SEL_W-1),
    .SRC_ASID_EN(dma_wr_desc_req.SRC_ASID_EN),
    .DST_ADDR_W(dma_wr_desc_req.DST_ADDR_W),
    .DST_SEL_EN(dma_wr_desc_req.DST_SEL_EN),
    .DST_SEL_W(dma_wr_desc_req.DST_SEL_W),
    .DST_ASID_EN(dma_wr_desc_req.DST_ASID_EN),
    .IMM_EN(dma_wr_desc_req.IMM_EN),
    .IMM_W(dma_wr_desc_req.IMM_W),
    .LEN_W(dma_wr_desc_req.LEN_W),
    .TAG_W(dma_wr_desc_req.TAG_W-1),
    .ID_EN(dma_wr_desc_req.ID_EN),
    .DEST_EN(dma_wr_desc_req.DEST_EN),
    .USER_EN(dma_wr_desc_req.USER_EN)
) dma_wr_desc_int[2]();

telconic_dma_ram_if #(
    .SEGS(RAM_SEGS),
    .SEG_ADDR_W(RAM_SEG_ADDR_W),
    .SEG_DATA_W(RAM_SEG_DATA_W),
    .SEG_BE_W(RAM_SEG_BE_W),
    .SEL_W(RAM_SEL_W-1)
) dma_ram_int[2]();

telconic_dma_if_mux #(
    .PORTS(2),
    .ARB_ROUND_ROBIN(1),
    .ARB_LSB_HIGH_PRIO(1)
)
dma_mux_inst (
    .clk(clk),
    .rst(rst),

    .client_rd_req(dma_rd_desc_int),
    .client_rd_sts(dma_rd_desc_int),
    .client_wr_req(dma_wr_desc_int),
    .client_wr_sts(dma_wr_desc_int),

    .dma_rd_req(dma_rd_desc_req),
    .dma_rd_sts(dma_rd_desc_sts),
    .dma_wr_req(dma_wr_desc_req),
    .dma_wr_sts(dma_wr_desc_sts),

    .dma_ram_wr(dma_ram_wr),
    .dma_ram_rd(dma_ram_rd),

    .client_ram_wr(dma_ram_int),
    .client_ram_rd(dma_ram_int)
);

// ---------------------------------------------------------------------------
// MAC <-> NIC core, with the shim on RDMA_PORT
// ---------------------------------------------------------------------------

telconic_axis_if #(
    .DATA_W(mac_axis_tx[0].DATA_W),
    .KEEP_W(mac_axis_tx[0].KEEP_W),
    .ID_EN(1),
    .ID_W(mac_axis_tx[0].ID_W),
    .USER_EN(1),
    .USER_W(mac_axis_tx[0].USER_W)
) core_axis_tx[PORTS]();

telconic_axis_if #(
    .DATA_W(mac_axis_tx_cpl[0].DATA_W),
    .KEEP_EN(mac_axis_tx_cpl[0].KEEP_EN),
    .KEEP_W(mac_axis_tx_cpl[0].KEEP_W),
    .LAST_EN(mac_axis_tx_cpl[0].LAST_EN),
    .ID_EN(1),
    .ID_W(mac_axis_tx_cpl[0].ID_W),
    .USER_EN(mac_axis_tx_cpl[0].USER_EN),
    .USER_W(mac_axis_tx_cpl[0].USER_W)
) core_axis_tx_cpl[PORTS]();

telconic_axis_if #(
    .DATA_W(mac_axis_rx[0].DATA_W),
    .KEEP_W(mac_axis_rx[0].KEEP_W),
    .ID_W(mac_axis_rx[0].ID_W),
    .USER_EN(1),
    .USER_W(mac_axis_rx[0].USER_W)
) core_axis_rx[PORTS]();

// tuser[0] on TX marks packets whose DSCP/ECN must not be rewritten (CNPs)
telconic_axis_if #(.DATA_W(NET_W), .KEEP_EN(1), .LAST_EN(1), .USER_EN(1), .USER_W(1)) roce_net_rx(), roce_net_tx();

telconic_pkg::net_cfg_t net_cfg;
telconic_pkg::neigh_t   neigh[NEIGH_N];

logic stat_rx_roce_pkt;
logic stat_rx_roce_overflow;
logic stat_rx_roce_bad_frame;
logic stat_tx_roce_pkt;
logic stat_tx_neigh_miss;

for (genvar p = 0; p < PORTS; p = p + 1) begin : port

    if (p == RDMA_PORT) begin : shim

        telconic_net_shim #(
            .NEIGH_N(NEIGH_N)
        )
        shim_inst (
            .clk(clk),
            .rst(rst),

            .mac_rx_clk(mac_rx_clk[p]),
            .mac_rx_rst(mac_rx_rst[p]),
            .s_mac_axis_rx(mac_axis_rx[p]),

            .mac_tx_clk(mac_tx_clk[p]),
            .mac_tx_rst(mac_tx_rst[p]),
            .m_mac_axis_tx(mac_axis_tx[p]),
            .s_mac_axis_tx_cpl(mac_axis_tx_cpl[p]),

            .m_core_axis_rx(core_axis_rx[p]),
            .s_core_axis_tx(core_axis_tx[p]),
            .m_core_axis_tx_cpl(core_axis_tx_cpl[p]),

            .m_roce_axis_rx(roce_net_rx),
            .s_roce_axis_tx(roce_net_tx),

            .cfg(net_cfg),
            .neigh(neigh),

            .stat_rx_roce_pkt(stat_rx_roce_pkt),
            .stat_rx_roce_overflow(stat_rx_roce_overflow),
            .stat_rx_roce_bad_frame(stat_rx_roce_bad_frame),
            .stat_tx_roce_pkt(stat_tx_roce_pkt),
            .stat_tx_neigh_miss(stat_tx_neigh_miss),

            .m_mac_tx_pfc_req(mac_tx_pfc_req[p])
        );

    end else begin : pass

        telconic_axis_pass rx_pass_inst     (.s_axis(mac_axis_rx[p]),      .m_axis(core_axis_rx[p]));
        telconic_axis_pass tx_pass_inst     (.s_axis(core_axis_tx[p]),     .m_axis(mac_axis_tx[p]));
        telconic_axis_pass tx_cpl_pass_inst (.s_axis(mac_axis_tx_cpl[p]),  .m_axis(core_axis_tx_cpl[p]));

        assign mac_tx_pfc_req[p] = '0;

    end

end

// ---------------------------------------------------------------------------
// Interrupts: NIC core and RDMA completions share the IRQ stream
// ---------------------------------------------------------------------------

telconic_axis_if #(
    .DATA_W(IRQN_W),
    .KEEP_EN(0),
    .KEEP_W(1)
) core_axis_irq(), irq_in[3]();

logic rdma_cq_irq;
logic rdma_irq_pending_reg = 1'b0;

always_ff @(posedge clk) begin
    if (irq_in[1].tvalid && irq_in[1].tready) begin
        rdma_irq_pending_reg <= 1'b0;
    end
    if (rdma_cq_irq) begin
        rdma_irq_pending_reg <= 1'b1;
    end
    if (rst) begin
        rdma_irq_pending_reg <= 1'b0;
    end
end

telconic_axis_pass
core_irq_pass_inst (
    .s_axis(core_axis_irq),
    .m_axis(irq_in[0])
);

assign irq_in[1].tdata  = IRQN_W'(RDMA_IRQ);
assign irq_in[1].tkeep  = '1;
assign irq_in[1].tstrb  = '1;
assign irq_in[1].tid    = '0;
assign irq_in[1].tdest  = '0;
assign irq_in[1].tuser  = '0;
assign irq_in[1].tlast  = 1'b1;
assign irq_in[1].tvalid = rdma_irq_pending_reg;

// completion queues in host memory: software chooses the number
wire [4:0] rdma_host_irq_num;
wire       rdma_host_irq_valid;

assign irq_in[2].tdata  = IRQN_W'(rdma_host_irq_num);
assign irq_in[2].tkeep  = '1;
assign irq_in[2].tstrb  = '1;
assign irq_in[2].tid    = '0;
assign irq_in[2].tdest  = '0;
assign irq_in[2].tuser  = '0;
assign irq_in[2].tlast  = 1'b1;
assign irq_in[2].tvalid = rdma_host_irq_valid;

telconic_axis_arb_mux #(
    .S_COUNT(3),
    .UPDATE_TID(1'b0),
    .ARB_ROUND_ROBIN(1'b1),
    .ARB_LSB_HIGH_PRIO(1'b1)
)
irq_mux_inst (
    .clk(clk),
    .rst(rst),
    .s_axis(irq_in),
    .m_axis(m_axis_irq)
);

// ---------------------------------------------------------------------------
// NIC core (unchanged)
// ---------------------------------------------------------------------------

telconic_nic_core #(
    .SIM(SIM),
    .VENDOR(VENDOR),
    .FAMILY(FAMILY),

    .FPGA_ID(FPGA_ID),
    .FW_ID(FW_ID),
    .FW_VER(FW_VER),
    .BOARD_ID(BOARD_ID),
    .BOARD_VER(BOARD_VER),
    .BUILD_DATE(BUILD_DATE),
    .GIT_HASH(GIT_HASH),
    .RELEASE_INFO(RELEASE_INFO),

    .PORTS(PORTS),
    .BRD_CTRL_EN(BRD_CTRL_EN),
    .SYS_CLK_PER_NS_NUM(SYS_CLK_PER_NS_NUM),
    .SYS_CLK_PER_NS_DEN(SYS_CLK_PER_NS_DEN),

    .WQN_W(WQN_W),
    .CQN_W(CQN_W),

    .PTP_TS_EN(PTP_TS_EN),
    .PTP_TS_FMT_TOD(PTP_TS_FMT_TOD),
    .PTP_CLK_PER_NS_NUM(PTP_CLK_PER_NS_NUM),
    .PTP_CLK_PER_NS_DEN(PTP_CLK_PER_NS_DEN)
)
core_inst (
    .clk(clk),
    .rst(rst),

    .s_axil_ctrl_wr(axil_split[0]),
    .s_axil_ctrl_rd(axil_split[0]),

    .dma_rd_desc_req(dma_rd_desc_int[0]),
    .dma_rd_desc_sts(dma_rd_desc_int[0]),
    .dma_wr_desc_req(dma_wr_desc_int[0]),
    .dma_wr_desc_sts(dma_wr_desc_int[0]),
    .dma_ram_wr(dma_ram_int[0]),
    .dma_ram_rd(dma_ram_int[0]),

    .m_axis_irq(core_axis_irq),

    .m_axis_brd_ctrl_cmd(m_axis_brd_ctrl_cmd),
    .s_axis_brd_ctrl_rsp(s_axis_brd_ctrl_rsp),

    .ptp_clk(ptp_clk),
    .ptp_rst(ptp_rst),
    .ptp_sample_clk(ptp_sample_clk),
    .ptp_td_sdi(ptp_td_sdi),
    .ptp_td_sdo(ptp_td_sdo),
    .ptp_pps(ptp_pps),
    .ptp_pps_str(ptp_pps_str),
    .ptp_sync_locked(ptp_sync_locked),
    .ptp_sync_ts_rel(ptp_sync_ts_rel),
    .ptp_sync_ts_rel_step(ptp_sync_ts_rel_step),
    .ptp_sync_ts_tod(ptp_sync_ts_tod),
    .ptp_sync_ts_tod_step(ptp_sync_ts_tod_step),
    .ptp_sync_pps(ptp_sync_pps),
    .ptp_sync_pps_str(ptp_sync_pps_str),

    .mac_tx_clk(mac_tx_clk),
    .mac_tx_rst(mac_tx_rst),
    .mac_axis_tx(core_axis_tx),
    .mac_axis_tx_cpl(core_axis_tx_cpl),

    .mac_rx_clk(mac_rx_clk),
    .mac_rx_rst(mac_rx_rst),
    .mac_axis_rx(core_axis_rx)
);

// ---------------------------------------------------------------------------
// RDMA
// ---------------------------------------------------------------------------

telconic_axil_if #(
    .DATA_W(AXIL_DATA_W),
    .ADDR_W(RDMA_WIN_ADDR_W)
) axil_rdma();

// the RDMA registers decode only the low 16 address bits
assign axil_rdma.awaddr  = RDMA_WIN_ADDR_W'(axil_split[1].awaddr);
assign axil_rdma.awprot  = axil_split[1].awprot;
assign axil_rdma.awuser  = '0;
assign axil_rdma.awvalid = axil_split[1].awvalid;
assign axil_split[1].awready = axil_rdma.awready;
assign axil_rdma.wdata   = axil_split[1].wdata;
assign axil_rdma.wstrb   = axil_split[1].wstrb;
assign axil_rdma.wuser   = '0;
assign axil_rdma.wvalid  = axil_split[1].wvalid;
assign axil_split[1].wready = axil_rdma.wready;
assign axil_split[1].bresp  = axil_rdma.bresp;
assign axil_split[1].buser  = '0;
assign axil_split[1].bvalid = axil_rdma.bvalid;
assign axil_rdma.bready  = axil_split[1].bready;
assign axil_rdma.araddr  = RDMA_WIN_ADDR_W'(axil_split[1].araddr);
assign axil_rdma.arprot  = axil_split[1].arprot;
assign axil_rdma.aruser  = '0;
assign axil_rdma.arvalid = axil_split[1].arvalid;
assign axil_split[1].arready = axil_rdma.arready;
assign axil_split[1].rdata  = axil_rdma.rdata;
assign axil_split[1].rresp  = axil_rdma.rresp;
assign axil_split[1].ruser  = '0;
assign axil_split[1].rvalid = axil_rdma.rvalid;
assign axil_rdma.rready  = axil_split[1].rready;

telconic_rdma #(
    .NEIGH_N(NEIGH_N),
    .RT_SLOT_W(RT_SLOT_W),
    .CC_W(CC_W),
    .CLK_CYC_PER_US(SYS_CLK_CYC_PER_US)
)
rdma_inst (
    .clk(clk),
    .rst(rst),

    .s_axil_wr(axil_rdma),
    .s_axil_rd(axil_rdma),

    .dma_rd_desc_req(dma_rd_desc_int[1]),
    .dma_rd_desc_sts(dma_rd_desc_int[1]),
    .dma_wr_desc_req(dma_wr_desc_int[1]),
    .dma_wr_desc_sts(dma_wr_desc_int[1]),
    .dma_ram_wr(dma_ram_int[1]),
    .dma_ram_rd(dma_ram_int[1]),

    .s_axis_net_rx(roce_net_rx),
    .m_axis_net_tx(roce_net_tx),

    .net_cfg(net_cfg),
    .neigh(neigh),

    .stat_rx_roce_pkt(stat_rx_roce_pkt),
    .stat_rx_roce_overflow(stat_rx_roce_overflow),
    .stat_rx_roce_bad_frame(stat_rx_roce_bad_frame),
    .stat_tx_roce_pkt(stat_tx_roce_pkt),
    .stat_tx_neigh_miss(stat_tx_neigh_miss),

    .cq_irq(rdma_cq_irq),
    .host_irq_num(rdma_host_irq_num),
    .host_irq_valid(rdma_host_irq_valid),
    .host_irq_ready(irq_in[2].tready)
);

endmodule

`resetall
