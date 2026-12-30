// SPDX-License-Identifier: CERN-OHL-S-2.0
/*
 * telconic: RDMA loop test, everything but the clock and the JTAG block
 *
 * Two telconic_rdma blocks, each with a telconic_loop_host, talk to each other through two
 * telconic_loop_link. An AXI4 master with 32-bit data controls it all (one burst at a time):
 *
 *   0x0000_0000 + n*0x0100_0000   registers of RDMA block n
 *   0x0080_0000 + n*0x0100_0000   memory of host n
 *   0x0200_0000                   registers of the test:
 *     00 ID 4B374C50               04 [0] reset of the RDMA blocks, hosts and links
 *     08 [15:0] drop, [31:16] damage: link 0 -> 1, probability / 65536     0C link 1 -> 0
 *     10 write: clear the link counters
 *     14 clock in MHz              18 accesses outside of the memory: host 0, [31:16] host 1
 *     1C build date, 60 git hash
 *     20 + 20*i  link i: packets, beats, dropped, damaged, cycles, held back, copied, marked
 *     64 + 4*i   link i: [15:0] hold back, [31:16] send a copy later, probability / 65536
 *     6C + 4*i   link i: [15:0] mark (ECN), probability / 65536, [19:16] log2 of the longest
 *                delay in cycles of a packet held back or copied, [20] 1: a full link loses
 *                packets, 0: the sender waits
 *     74 + 4*i   link i: packets lost because it was full
 *     C0 network: [0] 1: the packets go through telconic_loop_net (Ethernet, a network block
 *        at each end) and then through the link; change it only without traffic. [1] the wire obeys
 *        pause requests, [2] host 0 sends other frames too, [3] host 1, [15:8] gap between
 *        these frames in units of 16 cycles
 *     C4 + 4*n   RDMA block n takes a beat from the network only every 1 + [15:0] cycles
 *     CC + 4*i   wire i: [15:0] wrong FCS, probability / 65536
 *     D4 + 4*n   memory of host n: [3:0] a read waits less than 2**this cycles, [7:4] the same
 *                for a write (0: no wait), [12:8] log2 of the cycles of a stall (up to 20),
 *                [31:16] a transfer waits for a stall, probability / 65536
 *     DC + 4*n   link to RDMA block n: [15:0] a stall after a beat, probability / 65536,
 *                [20:16] log2 of its cycles (up to 20)
 *     E4 + 4*n   stalls of the memory of host n        EC + 4*n   stalls of the link to n
 *     100 + 40*i wire i, see telconic_loop_net: RoCE frames, bad ones, other frames,
 *                underruns, cycles with a pause request, cycles paused, NIC frames sent,
 *                received, wrong, completed
 *     80 + 20*n  pattern engine of host n:
 *       00 address, 04 bytes, 08 seed, 0C write 1: fill, 2: compare; read: [0] busy
 *       10 rows that differ, 14 first one
 */

`resetall
`timescale 1ns / 1ps
`default_nettype none

module telconic_loop_core #(
    parameter int CLK_MHZ = 100,
    parameter int MEM_AW = 12,
    parameter logic [31:0] BUILD_DATE = '0,
    parameter logic [31:0] GIT_HASH = '0
)
(
    input  wire logic         clk,
    input  wire logic         rst,
    // the Ethernet side of the network blocks
    input  wire logic         net_clk,

    input  wire logic [31:0]  s_axi_awaddr,
    input  wire logic [7:0]   s_axi_awlen,
    input  wire logic         s_axi_awvalid,
    output wire logic         s_axi_awready,
    input  wire logic [31:0]  s_axi_wdata,
    input  wire logic         s_axi_wvalid,
    output wire logic         s_axi_wready,
    output wire logic         s_axi_bvalid,
    input  wire logic         s_axi_bready,
    input  wire logic [31:0]  s_axi_araddr,
    input  wire logic [7:0]   s_axi_arlen,
    input  wire logic         s_axi_arvalid,
    output wire logic         s_axi_arready,
    output wire logic [31:0]  s_axi_rdata,
    output wire logic         s_axi_rlast,
    output wire logic         s_axi_rvalid,
    input  wire logic         s_axi_rready,

    output wire logic         led_error,
    output wire logic         led_traffic
);

localparam int A_W = MEM_AW + 6;

// ---------------------------------------------------------------------------
// AXI4 -> one 32-bit access at a time
// ---------------------------------------------------------------------------

typedef enum logic [2:0] {IDLE, W_DATA, W_BUS, W_RESP, R_BUS, R_DATA} state_t;
state_t      state_reg = IDLE;
logic [31:0] addr_reg = '0;
logic [31:0] wdata_reg = '0;
logic [31:0] rdata_reg = '0;
logic [7:0]  left_reg = '0;

wire        bus_req = state_reg == W_BUS || state_reg == R_BUS;
wire        bus_we = state_reg == W_BUS;
logic       bus_ack;
logic [31:0] bus_rdata;

assign s_axi_awready = state_reg == IDLE;
assign s_axi_arready = state_reg == IDLE && !s_axi_awvalid;
assign s_axi_wready = state_reg == W_DATA;
assign s_axi_bvalid = state_reg == W_RESP;
assign s_axi_rvalid = state_reg == R_DATA;
assign s_axi_rdata = rdata_reg;
assign s_axi_rlast = left_reg == 0;

always_ff @(posedge clk) begin
    case (state_reg)
        IDLE: begin
            addr_reg <= s_axi_awvalid ? s_axi_awaddr : s_axi_araddr;
            left_reg <= s_axi_awvalid ? s_axi_awlen : s_axi_arlen;
            if (s_axi_awvalid) state_reg <= W_DATA;
            else if (s_axi_arvalid) state_reg <= R_BUS;
        end
        W_DATA: if (s_axi_wvalid) begin
            wdata_reg <= s_axi_wdata;
            state_reg <= W_BUS;
        end
        W_BUS: if (bus_ack) begin
            addr_reg <= addr_reg + 4;
            left_reg <= left_reg - 1;
            state_reg <= left_reg == 0 ? W_RESP : W_DATA;
        end
        W_RESP: if (s_axi_bready) state_reg <= IDLE;
        R_BUS: if (bus_ack) begin
            rdata_reg <= bus_rdata;
            state_reg <= R_DATA;
        end
        R_DATA: if (s_axi_rready) begin
            addr_reg <= addr_reg + 4;
            left_reg <= left_reg - 1;
            state_reg <= left_reg == 0 ? IDLE : R_BUS;
        end
        default: state_reg <= IDLE;
    endcase
    if (rst) state_reg <= IDLE;
end

wire sel_test = addr_reg[25];
wire sel_mem = !sel_test && addr_reg[23];

// ---------------------------------------------------------------------------
// Registers of the test
// ---------------------------------------------------------------------------

logic        soft_rst_reg = 1'b1;
logic        node_rst_reg = 1'b1;
logic [31:0] fault_reg[2] = '{default: '0};
logic [31:0] late_cfg_reg[2] = '{default: '0};
logic [31:0] mark_cfg_reg[2] = '{default: '0};
logic [31:0] net_ctrl_reg = '0;
logic [15:0] slow_reg[2] = '{default: '0};
logic [15:0] fcs_reg[2] = '{default: '0};
logic [31:0] mem_slow_reg[2] = '{default: '0};
logic [20:0] link_stall_reg[2] = '{default: '0};
logic        clear_reg = 1'b0;
logic [31:0] pat_addr_reg[2] = '{default: '0};
logic [31:0] pat_len_reg[2] = '{default: '0};
logic [31:0] pat_seed_reg[2] = '{default: '0};
logic [1:0]  pat_start_reg = '0;
logic        pat_check_reg = 1'b0;
logic        test_ack_reg = 1'b0;
logic [31:0] test_rdata_reg = '0;

wire [31:0] stat[2][9];
wire [31:0] net_stat[2][10];
wire [1:0]  pat_busy;
wire [31:0] pat_errors[2];
wire [MEM_AW-1:0] pat_first_bad[2];
wire [15:0] bad_access[2];
wire [31:0] mem_stalls[2];
wire [31:0] link_stalls[2];

wire test_we = bus_req && bus_we && sel_test && !test_ack_reg;
wire link_sel = addr_reg[6];        // 20, 40
wire pat_sel = addr_reg[5];         // 80, A0

always_ff @(posedge clk) begin
    clear_reg <= 1'b0;
    pat_start_reg <= '0;
    node_rst_reg <= rst || soft_rst_reg;
    test_ack_reg <= bus_req && sel_test && !test_ack_reg;

    if (test_we) begin
        case (addr_reg[8:0])
            9'h04: soft_rst_reg <= wdata_reg[0];
            9'h08: fault_reg[0] <= wdata_reg;
            9'h0C: fault_reg[1] <= wdata_reg;
            9'h10: clear_reg <= 1'b1;
            9'h64: late_cfg_reg[0] <= wdata_reg;
            9'h68: late_cfg_reg[1] <= wdata_reg;
            9'h6C: mark_cfg_reg[0] <= wdata_reg;
            9'h70: mark_cfg_reg[1] <= wdata_reg;
            9'hC0: net_ctrl_reg <= wdata_reg;
            9'hC4: slow_reg[0] <= wdata_reg[15:0];
            9'hC8: slow_reg[1] <= wdata_reg[15:0];
            9'hCC: fcs_reg[0] <= wdata_reg[15:0];
            9'hD0: fcs_reg[1] <= wdata_reg[15:0];
            9'hD4: mem_slow_reg[0] <= wdata_reg;
            9'hD8: mem_slow_reg[1] <= wdata_reg;
            9'hDC: link_stall_reg[0] <= wdata_reg[20:0];
            9'hE0: link_stall_reg[1] <= wdata_reg[20:0];
            9'h80, 9'hA0: pat_addr_reg[pat_sel] <= wdata_reg;
            9'h84, 9'hA4: pat_len_reg[pat_sel] <= wdata_reg;
            9'h88, 9'hA8: pat_seed_reg[pat_sel] <= wdata_reg;
            9'h8C, 9'hAC: begin
                pat_start_reg[pat_sel] <= |wdata_reg[1:0];
                pat_check_reg <= wdata_reg[1];
            end
            default: ;
        endcase
    end

    case (addr_reg[7:0])
        8'h00: test_rdata_reg <= 32'h4B374C50;
        8'h04: test_rdata_reg <= {31'd0, soft_rst_reg};
        8'h08: test_rdata_reg <= fault_reg[0];
        8'h0C: test_rdata_reg <= fault_reg[1];
        8'h14: test_rdata_reg <= 32'(CLK_MHZ);
        8'h18: test_rdata_reg <= {bad_access[1], bad_access[0]};
        8'h1C: test_rdata_reg <= BUILD_DATE;
        8'h60: test_rdata_reg <= GIT_HASH;
        8'h20, 8'h40: test_rdata_reg <= stat[link_sel][0];
        8'h24, 8'h44: test_rdata_reg <= stat[link_sel][1];
        8'h28, 8'h48: test_rdata_reg <= stat[link_sel][2];
        8'h2C, 8'h4C: test_rdata_reg <= stat[link_sel][3];
        8'h30, 8'h50: test_rdata_reg <= stat[link_sel][4];
        8'h34, 8'h54: test_rdata_reg <= stat[link_sel][5];
        8'h38, 8'h58: test_rdata_reg <= stat[link_sel][6];
        8'h3C, 8'h5C: test_rdata_reg <= stat[link_sel][7];
        8'h64: test_rdata_reg <= late_cfg_reg[0];
        8'h68: test_rdata_reg <= late_cfg_reg[1];
        8'h6C: test_rdata_reg <= mark_cfg_reg[0];
        8'h70: test_rdata_reg <= mark_cfg_reg[1];
        8'h74: test_rdata_reg <= stat[0][8];
        8'h78: test_rdata_reg <= stat[1][8];
        8'h80, 8'hA0: test_rdata_reg <= pat_addr_reg[pat_sel];
        8'h84, 8'hA4: test_rdata_reg <= pat_len_reg[pat_sel];
        8'h88, 8'hA8: test_rdata_reg <= pat_seed_reg[pat_sel];
        // a start that is still on its way counts as busy
        8'h8C, 8'hAC: test_rdata_reg <= {31'd0, pat_busy[pat_sel] || pat_start_reg[pat_sel]};
        8'h90, 8'hB0: test_rdata_reg <= pat_errors[pat_sel];
        8'h94, 8'hB4: test_rdata_reg <= 32'(pat_first_bad[pat_sel]);
        8'hC0: test_rdata_reg <= net_ctrl_reg;
        8'hC4: test_rdata_reg <= 32'(slow_reg[0]);
        8'hC8: test_rdata_reg <= 32'(slow_reg[1]);
        8'hCC: test_rdata_reg <= 32'(fcs_reg[0]);
        8'hD0: test_rdata_reg <= 32'(fcs_reg[1]);
        8'hD4: test_rdata_reg <= mem_slow_reg[0];
        8'hD8: test_rdata_reg <= mem_slow_reg[1];
        8'hDC: test_rdata_reg <= 32'(link_stall_reg[0]);
        8'hE0: test_rdata_reg <= 32'(link_stall_reg[1]);
        8'hE4: test_rdata_reg <= mem_stalls[0];
        8'hE8: test_rdata_reg <= mem_stalls[1];
        8'hEC: test_rdata_reg <= link_stalls[0];
        8'hF0: test_rdata_reg <= link_stalls[1];
        default: test_rdata_reg <= '0;
    endcase
    if (addr_reg[8]) test_rdata_reg <= addr_reg[5:2] < 10 && !addr_reg[7] ? net_stat[addr_reg[6]][addr_reg[5:2]] : '0;

    if (rst) begin
        soft_rst_reg <= 1'b1;
        test_ack_reg <= 1'b0;
        fault_reg <= '{default: '0};
        late_cfg_reg <= '{default: '0};
        mark_cfg_reg <= '{default: '0};
        net_ctrl_reg <= '0;
        slow_reg <= '{default: '0};
        fcs_reg <= '{default: '0};
        mem_slow_reg <= '{default: '0};
        link_stall_reg <= '{default: '0};
    end
end

// ---------------------------------------------------------------------------
// The two ends
// ---------------------------------------------------------------------------

telconic_axis_if #(.DATA_W(512), .KEEP_EN(1), .LAST_EN(1), .USER_EN(1), .USER_W(1)) tx[2](), rx[2]();
// inputs and outputs of the links, and the network blocks
telconic_axis_if #(.DATA_W(512), .KEEP_EN(1), .LAST_EN(1), .USER_EN(1), .USER_W(1)) link_in[2](), link_out[2]();
telconic_axis_if #(.DATA_W(512), .KEEP_EN(1), .LAST_EN(1), .USER_EN(1), .USER_W(1)) net_tx[2](), net_rx[2]();

wire use_net = net_ctrl_reg[0];
telconic_pkg::net_cfg_t net_cfg[2];
telconic_pkg::neigh_t   neigh[2][8];
wire [1:0] net_rx_pkt, net_rx_overflow, net_rx_bad_frame, net_tx_pkt, net_tx_neigh_miss;

telconic_loop_net
net_inst (
    .clk(clk),
    .rst(node_rst_reg),
    .net_clk(net_clk),
    .s_roce_tx(net_tx),
    .m_roce_rx(net_rx),
    .cfg(net_cfg),
    .neigh(neigh),
    .obey_pause(net_ctrl_reg[1]),
    .nic_enable(net_ctrl_reg[3:2]),
    .nic_gap(net_ctrl_reg[15:8]),
    .bad_p(fcs_reg),
    .stat_rx_pkt(net_rx_pkt),
    .stat_rx_overflow(net_rx_overflow),
    .stat_rx_bad_frame(net_rx_bad_frame),
    .stat_tx_pkt(net_tx_pkt),
    .stat_tx_neigh_miss(net_tx_neigh_miss),
    .stat(net_stat)
);

wire [1:0]  node_ack;
wire [31:0] node_rdata[2];

for (genvar n = 0; n < 2; n++) begin : node

    telconic_axil_if #(.DATA_W(32), .ADDR_W(16)) axil();
    telconic_dma_desc_if #(.SRC_ADDR_W(64), .DST_ADDR_W(16), .DST_SEL_EN(1), .DST_SEL_W(2), .LEN_W(20), .TAG_W(8)) rd_desc();
    telconic_dma_desc_if #(.SRC_ADDR_W(16), .DST_ADDR_W(64), .LEN_W(20), .TAG_W(8)) wr_desc();
    telconic_dma_ram_if #(.SEGS(2), .SEG_ADDR_W(10), .SEG_DATA_W(256)) ram();

    // registers: address and data stay until they are taken, then wait for the answer
    wire         reg_req = bus_req && !sel_test && !sel_mem && addr_reg[24] == n;
    logic        busy_reg = 1'b0, aw_reg = 1'b0, w_reg = 1'b0, ar_reg = 1'b0, ack_reg = 1'b0;
    logic [31:0] reg_rdata_reg = '0;

    assign axil.awaddr  = addr_reg[15:0];
    assign axil.awprot  = '0;
    assign axil.awuser  = '0;
    assign axil.awvalid = aw_reg;
    assign axil.wdata   = wdata_reg;
    assign axil.wstrb   = '1;
    assign axil.wuser   = '0;
    assign axil.wvalid  = w_reg;
    assign axil.bready  = 1'b1;
    assign axil.araddr  = addr_reg[15:0];
    assign axil.arprot  = '0;
    assign axil.aruser  = '0;
    assign axil.arvalid = ar_reg;
    assign axil.rready  = 1'b1;

    always_ff @(posedge clk) begin
        ack_reg <= 1'b0;
        if (axil.awready) aw_reg <= 1'b0;
        if (axil.wready) w_reg <= 1'b0;
        if (axil.arready) ar_reg <= 1'b0;
        if (!busy_reg) begin
            if (reg_req && !ack_reg) begin
                // a block in reset does not answer
                busy_reg <= !node_rst_reg;
                ack_reg <= node_rst_reg;
                aw_reg <= bus_we && !node_rst_reg;
                w_reg <= bus_we && !node_rst_reg;
                ar_reg <= !bus_we && !node_rst_reg;
                reg_rdata_reg <= 32'hDEADDEAD;
            end
        end else if (axil.bvalid || axil.rvalid) begin
            busy_reg <= 1'b0;
            ack_reg <= 1'b1;
            reg_rdata_reg <= axil.rdata;
        end
        if (rst) begin
            busy_reg <= 1'b0;
            {aw_reg, w_reg, ar_reg, ack_reg} <= '0;
        end
    end

    wire        mem_ack;
    wire [31:0] mem_rdata;

    assign node_ack[n] = ack_reg || mem_ack;
    assign node_rdata[n] = sel_mem ? mem_rdata : reg_rdata_reg;

    telconic_loop_host #(
        .MEM_AW(MEM_AW),
        .LFSR_INIT(n == 0 ? 32'h5EED_0001 : 32'hC0FF_EE11)
    )
    host_inst (
        .clk(clk),
        .rst(node_rst_reg),
        .dma_rd_desc_req(rd_desc),
        .dma_rd_desc_sts(rd_desc),
        .dma_wr_desc_req(wr_desc),
        .dma_wr_desc_sts(wr_desc),
        .dma_ram_wr(ram),
        .dma_ram_rd(ram),
        .host_req(bus_req && sel_mem && addr_reg[24] == n),
        .host_we(bus_we),
        .host_addr(addr_reg[A_W-1:0]),
        .host_wdata(wdata_reg),
        .host_ack(mem_ack),
        .host_rdata(mem_rdata),
        .pat_start(pat_start_reg[n]),
        .pat_check(pat_check_reg),
        .pat_addr(pat_addr_reg[n][A_W-1:0]),
        .pat_len(pat_len_reg[n][A_W:0]),
        .pat_seed(pat_seed_reg[n]),
        .pat_busy(pat_busy[n]),
        .pat_errors(pat_errors[n]),
        .pat_first_bad(pat_first_bad[n]),
        .bad_access(bad_access[n]),
        .rd_wait_log2(mem_slow_reg[n][3:0]),
        .wr_wait_log2(mem_slow_reg[n][7:4]),
        .stall_log2(mem_slow_reg[n][12:8]),
        .stall_p(mem_slow_reg[n][31:16]),
        .stat_stalls(mem_stalls[n])
    );

    telconic_rdma #(
        .CLK_CYC_PER_US(CLK_MHZ)
    )
    rdma_inst (
        .clk(clk),
        .rst(node_rst_reg),
        .s_axil_wr(axil),
        .s_axil_rd(axil),
        .dma_rd_desc_req(rd_desc),
        .dma_rd_desc_sts(rd_desc),
        .dma_wr_desc_req(wr_desc),
        .dma_wr_desc_sts(wr_desc),
        .dma_ram_wr(ram),
        .dma_ram_rd(ram),
        .s_axis_net_rx(rx[n]),
        .m_axis_net_tx(tx[n]),
        .net_cfg(net_cfg[n]),
        .neigh(neigh[n]),
        .stat_rx_roce_pkt(net_rx_pkt[n]),
        .stat_rx_roce_overflow(net_rx_overflow[n]),
        .stat_rx_roce_bad_frame(net_rx_bad_frame[n]),
        .stat_tx_roce_pkt(net_tx_pkt[n]),
        .stat_tx_neigh_miss(net_tx_neigh_miss[n]),
        .cq_irq(),
        .host_irq_num(),
        .host_irq_valid(),
        .host_irq_ready(1'b1)
    );

    // straight to the link, or through the network first
    assign net_tx[n].tdata  = tx[n].tdata;
    assign net_tx[n].tkeep  = tx[n].tkeep;
    assign net_tx[n].tstrb  = tx[n].tkeep;
    assign net_tx[n].tid    = '0;
    assign net_tx[n].tdest  = '0;
    assign net_tx[n].tuser  = tx[n].tuser;
    assign net_tx[n].tlast  = tx[n].tlast;
    assign net_tx[n].tvalid = tx[n].tvalid && use_net;
    assign tx[n].tready = use_net ? net_tx[n].tready : link_in[n].tready;

    assign link_in[n].tdata  = use_net ? net_rx[1-n].tdata : tx[n].tdata;
    assign link_in[n].tkeep  = use_net ? net_rx[1-n].tkeep : tx[n].tkeep;
    assign link_in[n].tstrb  = link_in[n].tkeep;
    assign link_in[n].tid    = '0;
    assign link_in[n].tdest  = '0;
    assign link_in[n].tuser  = '0;
    assign link_in[n].tlast  = use_net ? net_rx[1-n].tlast : tx[n].tlast;
    assign link_in[n].tvalid = use_net ? net_rx[1-n].tvalid : tx[n].tvalid;
    assign net_rx[1-n].tready = use_net && link_in[n].tready;

    // a slow receiver, a link that stops for some time
    logic [15:0] slow_cnt_reg = '0;
    logic [20:0] stall_cnt_reg = '0;
    logic [31:0] stall_lfsr_reg = n == 0 ? 32'h0BAD_CAFE : 32'h7E57_1234;
    logic [31:0] link_stalls_reg = '0;
    wire         open = slow_cnt_reg == 0 && stall_cnt_reg == 0;

    assign link_stalls[n] = link_stalls_reg;

    always_ff @(posedge clk) begin
        if (rx[n].tvalid && rx[n].tready) slow_cnt_reg <= slow_reg[n];
        else if (slow_cnt_reg != 0) slow_cnt_reg <= slow_cnt_reg - 1;

        stall_lfsr_reg <= {stall_lfsr_reg[30:0], stall_lfsr_reg[31] ^ stall_lfsr_reg[21] ^ stall_lfsr_reg[1] ^ stall_lfsr_reg[0]};
        if (stall_cnt_reg != 0) stall_cnt_reg <= stall_cnt_reg - 1;
        else if (rx[n].tvalid && rx[n].tready && stall_lfsr_reg[15:0] < link_stall_reg[n][15:0]) begin
            stall_cnt_reg <= 21'd1 << link_stall_reg[n][20:16];
            link_stalls_reg <= link_stalls_reg + 1;
        end

        if (node_rst_reg) begin
            slow_cnt_reg <= '0;
            stall_cnt_reg <= '0;
            link_stalls_reg <= '0;
        end
    end

    assign rx[n].tdata  = link_out[n].tdata;
    assign rx[n].tkeep  = link_out[n].tkeep;
    assign rx[n].tstrb  = link_out[n].tkeep;
    assign rx[n].tid    = '0;
    assign rx[n].tdest  = '0;
    assign rx[n].tuser  = '0;
    assign rx[n].tlast  = link_out[n].tlast;
    assign rx[n].tvalid = link_out[n].tvalid && open;
    assign link_out[n].tready = rx[n].tready && open;

    // from this end to the other
    telconic_loop_link #(
        .LFSR_INIT(n == 0 ? 32'h1234_5678 : 32'h9ABC_DEF1)
    )
    link_inst (
        .clk(clk),
        .rst(node_rst_reg),
        .s_axis(link_in[n]),
        .m_axis(link_out[1-n]),
        .drop_p(fault_reg[n][15:0]),
        .bad_p(fault_reg[n][31:16]),
        .hold_p(late_cfg_reg[n][15:0]),
        .dup_p(late_cfg_reg[n][31:16]),
        .mark_p(mark_cfg_reg[n][15:0]),
        .delay_log2(mark_cfg_reg[n][19:16]),
        .drop_full(mark_cfg_reg[n][20]),
        .clear(clear_reg),
        .stat_pkts(stat[n][0]),
        .stat_beats(stat[n][1]),
        .stat_dropped(stat[n][2]),
        .stat_damaged(stat[n][3]),
        .stat_cycles(stat[n][4]),
        .stat_held(stat[n][5]),
        .stat_copied(stat[n][6]),
        .stat_marked(stat[n][7]),
        .stat_full(stat[n][8])
    );
end

always_comb begin
    if (sel_test) begin
        bus_ack = test_ack_reg;
        bus_rdata = test_rdata_reg;
    end else begin
        bus_ack = |node_ack;
        bus_rdata = node_rdata[addr_reg[24]];
    end
end

// ---------------------------------------------------------------------------
// LEDs
// ---------------------------------------------------------------------------

logic        error_reg = 1'b0;
logic [22:0] traffic_reg = '0;

always_ff @(posedge clk) begin
    error_reg <= bad_access[0] != 0 || bad_access[1] != 0 || pat_errors[0] != 0 || pat_errors[1] != 0;
    if (traffic_reg != 0) traffic_reg <= traffic_reg - 1;
    if (tx[0].tvalid || tx[1].tvalid) traffic_reg <= '1;
end

assign led_error = error_reg;
assign led_traffic = traffic_reg != 0;

endmodule

`resetall
