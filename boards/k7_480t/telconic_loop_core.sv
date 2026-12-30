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
logic        clear_reg = 1'b0;
logic [31:0] pat_addr_reg[2] = '{default: '0};
logic [31:0] pat_len_reg[2] = '{default: '0};
logic [31:0] pat_seed_reg[2] = '{default: '0};
logic [1:0]  pat_start_reg = '0;
logic        pat_check_reg = 1'b0;
logic        test_ack_reg = 1'b0;
logic [31:0] test_rdata_reg = '0;

wire [31:0] stat[2][9];
wire [1:0]  pat_busy;
wire [31:0] pat_errors[2];
wire [MEM_AW-1:0] pat_first_bad[2];
wire [15:0] bad_access[2];

wire test_we = bus_req && bus_we && sel_test && !test_ack_reg;
wire link_sel = addr_reg[6];        // 20, 40
wire pat_sel = addr_reg[5];         // 80, A0

always_ff @(posedge clk) begin
    clear_reg <= 1'b0;
    pat_start_reg <= '0;
    node_rst_reg <= rst || soft_rst_reg;
    test_ack_reg <= bus_req && sel_test && !test_ack_reg;

    if (test_we) begin
        case (addr_reg[7:0])
            8'h04: soft_rst_reg <= wdata_reg[0];
            8'h08: fault_reg[0] <= wdata_reg;
            8'h0C: fault_reg[1] <= wdata_reg;
            8'h10: clear_reg <= 1'b1;
            8'h64: late_cfg_reg[0] <= wdata_reg;
            8'h68: late_cfg_reg[1] <= wdata_reg;
            8'h6C: mark_cfg_reg[0] <= wdata_reg;
            8'h70: mark_cfg_reg[1] <= wdata_reg;
            8'h80, 8'hA0: pat_addr_reg[pat_sel] <= wdata_reg;
            8'h84, 8'hA4: pat_len_reg[pat_sel] <= wdata_reg;
            8'h88, 8'hA8: pat_seed_reg[pat_sel] <= wdata_reg;
            8'h8C, 8'hAC: begin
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
        default: test_rdata_reg <= '0;
    endcase

    if (rst) begin
        soft_rst_reg <= 1'b1;
        test_ack_reg <= 1'b0;
        fault_reg <= '{default: '0};
        late_cfg_reg <= '{default: '0};
        mark_cfg_reg <= '{default: '0};
    end
end

// ---------------------------------------------------------------------------
// The two ends
// ---------------------------------------------------------------------------

telconic_axis_if #(.DATA_W(512), .KEEP_EN(1), .LAST_EN(1), .USER_EN(1), .USER_W(1)) tx[2](), rx[2]();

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
        .MEM_AW(MEM_AW)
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
        .bad_access(bad_access[n])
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
        .net_cfg(),
        .neigh(),
        .stat_rx_roce_pkt(1'b0),
        .stat_rx_roce_overflow(1'b0),
        .stat_rx_roce_bad_frame(1'b0),
        .stat_tx_roce_pkt(1'b0),
        .stat_tx_neigh_miss(1'b0),
        .cq_irq(),
        .host_irq_num(),
        .host_irq_valid(),
        .host_irq_ready(1'b1)
    );

    // from this end to the other
    telconic_loop_link #(
        .LFSR_INIT(n == 0 ? 32'h1234_5678 : 32'h9ABC_DEF1)
    )
    link_inst (
        .clk(clk),
        .rst(node_rst_reg),
        .s_axis(tx[n]),
        .m_axis(rx[1-n]),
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
