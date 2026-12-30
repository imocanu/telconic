// SPDX-License-Identifier: CERN-OHL-S-2.0
/*
 * telconic: RDMA loop test on the K7-480T card (YPCB-00338 / YZCA-00338)
 *
 * The card has no network port, so this is not a network card: telconic_loop_core connects
 * two RDMA blocks to each other, and Vivado controls the test over JTAG (loop_test.tcl).
 *
 * LEDs: red error, green clock runs (0.75 Hz), yellow traffic.
 */

`resetall
`timescale 1ns / 1ps
`default_nettype none

module telconic_k7_480t #(
    // 1000 MHz / CLK_DIV
    parameter int CLK_DIV = 10,
    parameter logic [31:0] BUILD_DATE = '0,
    parameter logic [31:0] GIT_HASH = '0
)
(
    input  wire logic        clk_50mhz_i,
    // resets the whole card when low, see board.xdc
    output wire logic        board_rst_no,
    output wire logic [2:0]  led_o
);

assign board_rst_no = 1'b1;

wire clk_in, clk_fb, clk_mmcm, clk, locked;

IBUF ibuf_inst (.I(clk_50mhz_i), .O(clk_in));

MMCME2_BASE #(
    .CLKIN1_PERIOD(20.0),
    .CLKFBOUT_MULT_F(20.0),
    .CLKOUT0_DIVIDE_F(real'(CLK_DIV))
)
mmcm_inst (
    .CLKIN1(clk_in),
    .CLKFBIN(clk_fb),
    .CLKFBOUT(clk_fb),
    .CLKFBOUTB(),
    .CLKOUT0(clk_mmcm),
    .CLKOUT0B(),
    .CLKOUT1(), .CLKOUT1B(),
    .CLKOUT2(), .CLKOUT2B(),
    .CLKOUT3(), .CLKOUT3B(),
    .CLKOUT4(), .CLKOUT5(), .CLKOUT6(),
    .LOCKED(locked),
    .PWRDWN(1'b0),
    .RST(1'b0)
);

BUFG bufg_inst (.I(clk_mmcm), .O(clk));

// 156.25 MHz for the Ethernet side of the network blocks: 64 bits for 10 Gbit/s
wire net_fb, net_mmcm, net_clk, net_locked;

MMCME2_BASE #(
    .CLKIN1_PERIOD(20.0),
    .CLKFBOUT_MULT_F(25.0),
    .CLKOUT0_DIVIDE_F(8.0)
)
net_mmcm_inst (
    .CLKIN1(clk_in),
    .CLKFBIN(net_fb),
    .CLKFBOUT(net_fb),
    .CLKFBOUTB(),
    .CLKOUT0(net_mmcm),
    .CLKOUT0B(),
    .CLKOUT1(), .CLKOUT1B(),
    .CLKOUT2(), .CLKOUT2B(),
    .CLKOUT3(), .CLKOUT3B(),
    .CLKOUT4(), .CLKOUT5(), .CLKOUT6(),
    .LOCKED(net_locked),
    .PWRDWN(1'b0),
    .RST(1'b0)
);

BUFG net_bufg_inst (.I(net_mmcm), .O(net_clk));

wire all_locked = locked && net_locked;

(* ASYNC_REG = "TRUE" *)
logic [3:0] rst_sync_reg = '1;
logic       rst_reg = 1'b1;

always_ff @(posedge clk or negedge all_locked) begin
    if (!all_locked) rst_sync_reg <= '1;
    else rst_sync_reg <= {rst_sync_reg[2:0], 1'b0};
end

always_ff @(posedge clk) rst_reg <= rst_sync_reg[3];

wire [31:0] awaddr, wdata, araddr, rdata;
wire [7:0]  awlen, arlen;
wire        awvalid, awready, wvalid, wready, bvalid, bready;
wire        arvalid, arready, rvalid, rready, rlast;

jtag_axi_0 jtag_axi_inst (
    .aclk(clk),
    .aresetn(!rst_reg),
    .m_axi_awid(),
    .m_axi_awaddr(awaddr),
    .m_axi_awlen(awlen),
    .m_axi_awsize(),
    .m_axi_awburst(),
    .m_axi_awlock(),
    .m_axi_awcache(),
    .m_axi_awprot(),
    .m_axi_awqos(),
    .m_axi_awvalid(awvalid),
    .m_axi_awready(awready),
    .m_axi_wdata(wdata),
    .m_axi_wstrb(),
    .m_axi_wlast(),
    .m_axi_wvalid(wvalid),
    .m_axi_wready(wready),
    .m_axi_bid(1'b0),
    .m_axi_bresp(2'b00),
    .m_axi_bvalid(bvalid),
    .m_axi_bready(bready),
    .m_axi_arid(),
    .m_axi_araddr(araddr),
    .m_axi_arlen(arlen),
    .m_axi_arsize(),
    .m_axi_arburst(),
    .m_axi_arlock(),
    .m_axi_arcache(),
    .m_axi_arprot(),
    .m_axi_arqos(),
    .m_axi_arvalid(arvalid),
    .m_axi_arready(arready),
    .m_axi_rid(1'b0),
    .m_axi_rdata(rdata),
    .m_axi_rresp(2'b00),
    .m_axi_rlast(rlast),
    .m_axi_rvalid(rvalid),
    .m_axi_rready(rready)
);

wire led_error, led_traffic;

telconic_loop_core #(
    .CLK_MHZ(1000/CLK_DIV),
    .BUILD_DATE(BUILD_DATE),
    .GIT_HASH(GIT_HASH)
)
core_inst (
    .clk(clk),
    .rst(rst_reg),
    .net_clk(net_clk),
    .s_axi_awaddr(awaddr),
    .s_axi_awlen(awlen),
    .s_axi_awvalid(awvalid),
    .s_axi_awready(awready),
    .s_axi_wdata(wdata),
    .s_axi_wvalid(wvalid),
    .s_axi_wready(wready),
    .s_axi_bvalid(bvalid),
    .s_axi_bready(bready),
    .s_axi_araddr(araddr),
    .s_axi_arlen(arlen),
    .s_axi_arvalid(arvalid),
    .s_axi_arready(arready),
    .s_axi_rdata(rdata),
    .s_axi_rlast(rlast),
    .s_axi_rvalid(rvalid),
    .s_axi_rready(rready),
    .led_error(led_error),
    .led_traffic(led_traffic)
);

logic [26:0] count_reg = '0;
always_ff @(posedge clk) count_reg <= count_reg + 1;

assign led_o = {led_traffic, count_reg[26], led_error};

endmodule

`resetall
