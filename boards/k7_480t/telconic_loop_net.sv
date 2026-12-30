// SPDX-License-Identifier: CERN-OHL-S-2.0
/*
 * telconic: the network between the two RDMA blocks of the loop test: a telconic_net_shim
 * for each, with its own clock on the network side, and an Ethernet wire in each direction
 *
 *   roce_tx[n] -> shim n -> wire n -> shim 1-n -> roce_rx[1-n]
 *   nic n (other frames) -^               `-> nic 1-n
 *
 * Settings and statistics of index i belong to the direction from i to 1-i. The statistics
 * are only exact while they do not change. A reset clears them.
 */

`resetall
`timescale 1ns / 1ps
`default_nettype none

module telconic_loop_net
(
    input  wire logic         clk,
    input  wire logic         rst,
    input  wire logic         net_clk,

    telconic_axis_if.snk      s_roce_tx[2],
    telconic_axis_if.src      m_roce_rx[2],

    input  telconic_pkg::net_cfg_t cfg[2],
    input  telconic_pkg::neigh_t   neigh[2][8],

    input  wire logic         obey_pause,
    input  wire logic [1:0]   nic_enable,
    input  wire logic [7:0]   nic_gap,
    input  wire logic [15:0]  bad_p[2],

    output wire logic [1:0]   stat_rx_pkt,
    output wire logic [1:0]   stat_rx_overflow,
    output wire logic [1:0]   stat_rx_bad_frame,
    output wire logic [1:0]   stat_tx_pkt,
    output wire logic [1:0]   stat_tx_neigh_miss,

    // RoCE frames, bad ones, other frames, underruns, cycles with a pause request, cycles
    // paused, NIC frames sent, received, wrong, completed
    output wire logic [31:0]  stat[2][10]
);

// all crossings of this module; board constraints find them by the name
(* ASYNC_REG = "TRUE" *) logic [2:0] rst_sync_1_reg = '1;

always_ff @(posedge net_clk) rst_sync_1_reg <= {rst_sync_1_reg[1:0], rst};
logic net_rst_reg = 1'b1;
always_ff @(posedge net_clk) net_rst_reg <= rst_sync_1_reg[2];

localparam int CFG_W = 1 + 2 + 8 + 32;
(* ASYNC_REG = "TRUE" *) logic [CFG_W-1:0] cfg_sync_1_reg = '0;
(* ASYNC_REG = "TRUE" *) logic [CFG_W-1:0] cfg_sync_2_reg = '0;

always_ff @(posedge net_clk) begin
    cfg_sync_1_reg <= {obey_pause, nic_enable, nic_gap, bad_p[1], bad_p[0]};
    cfg_sync_2_reg <= cfg_sync_1_reg;
end

wire        obey = cfg_sync_2_reg[42];
wire [1:0]  enable = cfg_sync_2_reg[41:40];
wire [7:0]  gap = cfg_sync_2_reg[39:32];
wire [31:0] bad = cfg_sync_2_reg[31:0];

telconic_axis_if #(.DATA_W(64), .ID_EN(1), .ID_W(8), .USER_EN(1), .USER_W(1)) mac_tx[2](), nic_tx[2]();
telconic_axis_if #(.DATA_W(64), .USER_EN(1), .USER_W(1)) mac_rx[2](), nic_rx[2]();
telconic_axis_if #(.DATA_W(96), .KEEP_EN(0), .KEEP_W(1), .ID_EN(1), .ID_W(8)) mac_cpl[2](), nic_cpl[2]();
wire [7:0] pause_req[2];

for (genvar n = 0; n < 2; n++) begin : side

    logic [31:0] ip_sync_1_reg = '0, ip_sync_2_reg = '0;    // of the other side
    logic [31:0] own_sync_1_reg = '0, own_sync_2_reg = '0;

    always_ff @(posedge net_clk) begin
        ip_sync_1_reg <= cfg[1-n].local_ip;
        ip_sync_2_reg <= ip_sync_1_reg;
        own_sync_1_reg <= cfg[n].local_ip;
        own_sync_2_reg <= own_sync_1_reg;
    end

    wire [31:0] net_stat[10];

    telconic_net_shim
    shim_inst (
        .clk(clk),
        .rst(rst),
        .mac_rx_clk(net_clk),
        .mac_rx_rst(net_rst_reg),
        .s_mac_axis_rx(mac_rx[n]),
        .mac_tx_clk(net_clk),
        .mac_tx_rst(net_rst_reg),
        .m_mac_axis_tx(mac_tx[n]),
        .s_mac_axis_tx_cpl(mac_cpl[n]),
        .m_core_axis_rx(nic_rx[n]),
        .s_core_axis_tx(nic_tx[n]),
        .m_core_axis_tx_cpl(nic_cpl[n]),
        .m_roce_axis_rx(m_roce_rx[n]),
        .s_roce_axis_tx(s_roce_tx[n]),
        .cfg(cfg[n]),
        .neigh(neigh[n]),
        .stat_rx_roce_pkt(stat_rx_pkt[n]),
        .stat_rx_roce_overflow(stat_rx_overflow[n]),
        .stat_rx_roce_bad_frame(stat_rx_bad_frame[n]),
        .stat_tx_roce_pkt(stat_tx_pkt[n]),
        .stat_tx_neigh_miss(stat_tx_neigh_miss[n]),
        .m_mac_tx_pfc_req(pause_req[n])
    );

    telconic_loop_wire #(
        .LFSR_INIT(n == 0 ? 32'h2468_ACE1 : 32'h1357_9BDF)
    )
    wire_inst (
        .clk(net_clk),
        .rst(net_rst_reg),
        .s_axis(mac_tx[n]),
        .m_axis(mac_rx[1-n]),
        .m_axis_cpl(mac_cpl[n]),
        .pause_req(|pause_req[1-n]),
        .obey(obey),
        .bad_p(bad[16*n +: 16]),
        .stat_roce(net_stat[0]),
        .stat_roce_bad(net_stat[1]),
        .stat_nic(net_stat[2]),
        .stat_underrun(net_stat[3]),
        .stat_pause_req(net_stat[4]),
        .stat_paused(net_stat[5])
    );

    // received and wrong frames belong to the other direction
    wire [31:0] nic_received, nic_wrong;

    telconic_loop_nic
    nic_inst (
        .clk(net_clk),
        .rst(net_rst_reg),
        .enable(enable[n]),
        .gap(gap),
        .local_ip(own_sync_2_reg),
        .remote_ip(ip_sync_2_reg),
        .m_axis(nic_tx[n]),
        .s_axis(nic_rx[n]),
        .s_axis_cpl(nic_cpl[n]),
        .stat_sent(net_stat[6]),
        .stat_received(nic_received),
        .stat_wrong(nic_wrong),
        .stat_cpl(net_stat[9])
    );

    assign net_stat[7] = side[1-n].nic_received;
    assign net_stat[8] = side[1-n].nic_wrong;

    logic [31:0] stat_sync_1_reg[10], stat_sync_2_reg[10];

    always_ff @(posedge clk) begin
        for (int k = 0; k < 10; k++) stat_sync_1_reg[k] <= net_stat[k];
        stat_sync_2_reg <= stat_sync_1_reg;
    end

    assign stat[n] = stat_sync_2_reg;
end

endmodule

`resetall
