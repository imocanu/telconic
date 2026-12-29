// SPDX-License-Identifier: CERN-OHL-S-2.0
/*
 * One end of the RDMA bench: telconic_rdma with 1 MB of host memory behind a
 * simple DMA model, and tasks to use it like a driver through its registers.
 */

`timescale 1ns / 1ps

module tb_node #(
    parameter int ID = 0
)
(
    input  wire logic   clk,
    input  wire logic   rst,

    telconic_axis_if.snk    s_axis_net_rx,
    telconic_axis_if.src    m_axis_net_tx
);

import telconic_pkg::*;

localparam int MEM_BYTES = 1 << 20;
localparam int SEGS = 2;
localparam int SEG_B = 64;
localparam int ROW_B = SEGS*SEG_B;
localparam int SEG_AW = 16 - $clog2(ROW_B);

byte unsigned mem[MEM_BYTES];

// accesses outside of the memory: must stay 0
int bad_access = 0;
// accesses to the first page, where nothing is ever placed
int null_access = 0;
// extra time for every host write, in clock cycles
int wr_delay = 0;

telconic_axil_if #(.DATA_W(32), .ADDR_W(16)) axil();
telconic_dma_desc_if #(.SRC_ADDR_W(64), .DST_ADDR_W(16), .LEN_W(20), .TAG_W(8)) rd_desc();
telconic_dma_desc_if #(.SRC_ADDR_W(16), .DST_ADDR_W(64), .LEN_W(20), .TAG_W(8)) wr_desc();
telconic_dma_ram_if #(.SEGS(SEGS), .SEG_ADDR_W(SEG_AW), .SEG_DATA_W(SEG_B*8)) ram();

net_cfg_t net_cfg;
neigh_t   neigh[8];
wire      cq_irq;
wire [4:0] host_irq_num;
wire       host_irq_valid;
// interrupts of the completion queues in host memory, by number
int        irqs[32] = '{default: 0};

always @(posedge clk) if (!rst && host_irq_valid) irqs[host_irq_num]++;

telconic_rdma
dut (
    .clk(clk),
    .rst(rst),
    .s_axil_wr(axil),
    .s_axil_rd(axil),
    .dma_rd_desc_req(rd_desc),
    .dma_rd_desc_sts(rd_desc),
    .dma_wr_desc_req(wr_desc),
    .dma_wr_desc_sts(wr_desc),
    .dma_ram_wr(ram),
    .dma_ram_rd(ram),
    .s_axis_net_rx(s_axis_net_rx),
    .m_axis_net_tx(m_axis_net_tx),
    .net_cfg(net_cfg),
    .neigh(neigh),
    .stat_rx_roce_pkt(1'b0),
    .stat_rx_roce_overflow(1'b0),
    .stat_rx_roce_bad_frame(1'b0),
    .stat_tx_roce_pkt(1'b0),
    .stat_tx_neigh_miss(1'b0),
    .cq_irq(cq_irq),
    .host_irq_num(host_irq_num),
    .host_irq_valid(host_irq_valid),
    .host_irq_ready(1'b1)
);

function automatic bit in_mem(input longint unsigned a, input int len);
    if (a < 4096) null_access++;
    if (a + len > MEM_BYTES) begin
        bad_access++;
        $display("ERROR node %0d: DMA outside of the memory: %h + %0d", ID, a, len);
        return 1'b0;
    end
    return 1'b1;
endfunction

// host -> card, one descriptor at a time
initial begin
    longint unsigned a;
    int len, off, n;
    logic [7:0] tag;
    bit ok;
    rd_desc.req_ready = 1'b0;
    rd_desc.sts_valid = 1'b0;
    ram.wr_cmd_valid = '0;
    ram.wr_cmd_sel = '0;
    forever begin
        rd_desc.req_ready <= 1'b1;
        do @(posedge clk); while (!(rd_desc.req_valid && rd_desc.req_ready) || rst);
        rd_desc.req_ready <= 1'b0;
        a = rd_desc.req_src_addr;
        len = rd_desc.req_len;
        off = rd_desc.req_dst_addr;
        tag = rd_desc.req_tag;
        ok = in_mem(a, len);
        repeat (20) @(posedge clk);
        for (int row = 0; row < len; row += ROW_B) begin
            for (int s = 0; s < SEGS; s++) begin
                logic [SEG_B*8-1:0] d;
                logic [SEG_B-1:0]   be;
                d = '0;
                be = '0;
                for (int b = 0; b < SEG_B; b++) begin
                    n = row + s*SEG_B + b;
                    if (n < len) begin
                        d[b*8 +: 8] = ok ? mem[a+n] : 8'h00;
                        be[b] = 1'b1;
                    end
                end
                ram.wr_cmd_data[s] <= d;
                ram.wr_cmd_be[s] <= be;
                ram.wr_cmd_addr[s] <= SEG_AW'((off + row)/ROW_B);
                ram.wr_cmd_valid[s] <= |be;
            end
            do begin
                @(posedge clk);
                for (int s = 0; s < SEGS; s++)
                    if (ram.wr_cmd_ready[s]) ram.wr_cmd_valid[s] <= 1'b0;
                #1;
            end while (|ram.wr_cmd_valid);
        end
        repeat (8) @(posedge clk);
        rd_desc.sts_tag <= tag;
        rd_desc.sts_len <= 20'(len);
        rd_desc.sts_error <= '0;
        rd_desc.sts_valid <= 1'b1;
        @(posedge clk);
        rd_desc.sts_valid <= 1'b0;
    end
end

// card -> host
initial begin
    longint unsigned a;
    int len, off, n;
    logic [7:0] tag;
    bit ok;
    logic [SEGS-1:0] got;
    wr_desc.req_ready = 1'b0;
    wr_desc.sts_valid = 1'b0;
    ram.rd_cmd_valid = '0;
    ram.rd_cmd_sel = '0;
    ram.rd_resp_ready = '1;
    forever begin
        wr_desc.req_ready <= 1'b1;
        do @(posedge clk); while (!(wr_desc.req_valid && wr_desc.req_ready) || rst);
        wr_desc.req_ready <= 1'b0;
        a = wr_desc.req_dst_addr;
        len = wr_desc.req_len;
        off = wr_desc.req_src_addr;
        tag = wr_desc.req_tag;
        ok = in_mem(a, len);
        repeat (wr_delay) @(posedge clk);
        for (int row = 0; row < len; row += ROW_B) begin
            for (int s = 0; s < SEGS; s++) ram.rd_cmd_addr[s] <= SEG_AW'((off + row)/ROW_B);
            ram.rd_cmd_valid <= '1;
            got = '0;
            while (got != '1) begin
                @(posedge clk);
                for (int s = 0; s < SEGS; s++) begin
                    if (ram.rd_cmd_ready[s]) ram.rd_cmd_valid[s] <= 1'b0;
                    if (ram.rd_resp_valid[s] && !got[s]) begin
                        got[s] = 1'b1;
                        for (int b = 0; b < SEG_B; b++) begin
                            n = row + s*SEG_B + b;
                            if (n < len && ok) mem[a+n] = ram.rd_resp_data[s][b*8 +: 8];
                        end
                    end
                end
            end
        end
        repeat (20) @(posedge clk);
        wr_desc.sts_tag <= tag;
        wr_desc.sts_len <= 20'(len);
        wr_desc.sts_error <= '0;
        wr_desc.sts_valid <= 1'b1;
        @(posedge clk);
        wr_desc.sts_valid <= 1'b0;
    end
end

// registers
initial begin
    axil.awvalid = 1'b0;
    axil.wvalid = 1'b0;
    axil.bready = 1'b1;
    axil.arvalid = 1'b0;
    axil.rready = 1'b1;
    axil.awprot = '0;
    axil.arprot = '0;
    axil.wstrb = '1;
end

task automatic wr(input logic [15:0] a, input logic [31:0] d);
    axil.awaddr <= a;
    axil.wdata <= d;
    axil.awvalid <= 1'b1;
    axil.wvalid <= 1'b1;
    do @(posedge clk); while (!axil.awready);
    axil.awvalid <= 1'b0;
    axil.wvalid <= 1'b0;
    repeat (2) @(posedge clk);
endtask

task automatic rd(input logic [15:0] a, output logic [31:0] d);
    axil.araddr <= a;
    axil.arvalid <= 1'b1;
    do @(posedge clk); while (!axil.arready);
    axil.arvalid <= 1'b0;
    while (!axil.rvalid) @(posedge clk);
    d = axil.rdata;
    repeat (2) @(posedge clk);
endtask

task automatic counter(input int k, output int v);
    logic [31:0] d;
    rd(16'h0800 + 16'(4*k), d);
    v = d;
endtask

// queue pair 'qpn' on both ends; PSNs as in a connection set up by software
task automatic setup_qp(input logic [15:0] qpn, input logic [31:0] remote_ip,
        input logic [23:0] tx_psn, input logic [23:0] rx_psn, input logic [31:0] state = 32'd3);
    qp_ctx_t  c;
    qp_conn_t n;
    logic [191:0] w;
    c = '0;
    c.new_state = state;
    c.qp_num = 24'(qpn);
    // the core sends with remote_psn and expects local_psn
    c.remote_psn = tx_psn;
    c.local_psn = rx_psn;
    w = 192'(c);
    for (int i = 0; i < 6; i++) wr(16'h0100 + 16'(4*i), w[i*32 +: 32]);
    wr(16'h0118, 0);
    n = '0;
    n.local_qpn = qpn;
    n.remote_qpn = 24'(qpn);
    n.remote_ip_address = 128'(remote_ip);
    n.remote_udp_port = 16'd4791;
    w = 192'(n);
    for (int i = 0; i < 6; i++) wr(16'h0140 + 16'(4*i), w[i*32 +: 32]);
    wr(16'h0158, 0);
endtask

task automatic set_mr(input int n, input longint unsigned va, input longint unsigned len,
        input longint unsigned dma, input bit w, input bit r);
    logic [15:0] b;
    b = 16'h0A00 + 16'(32*n);
    wr(b + 0, va[31:0]);
    wr(b + 4, va[63:32]);
    wr(b + 8, len[31:0]);
    wr(b + 12, len[63:32]);
    wr(b + 16, dma[31:0]);
    wr(b + 20, dma[63:32]);
    wr(b + 24, {29'd0, r, w, 1'b1});
endtask

task automatic post(input logic [4:0] op, input logic [15:0] qpn, input longint unsigned laddr,
        input longint unsigned raddr, input int len, input bit signal = 1'b1,
        input logic [31:0] imm = 0);
    sq_wqe_t q;
    logic [223:0] w;
    logic [31:0] st;
    q = '0;
    q.opcode = op;
    q.qpn = qpn;
    q.signal = signal;
    q.local_addr = laddr;
    q.remote_addr = raddr;
    q.len = len;
    q.imm = imm;
    w = 224'(q);
    do rd(16'h0020, st); while (!st[2]);
    for (int i = 0; i < 7; i++) wr(16'h0200 + 16'(4*i), w[i*32 +: 32]);
    wr(16'h021C, 0);
endtask

// buffer for one incoming SEND
task automatic post_recv(input logic [15:0] qpn, input longint unsigned addr, input int len);
    rq_wqe_t r;
    logic [127:0] w;
    logic [31:0] st;
    r.qpn = qpn;
    r.addr = addr;
    r.len = len;
    w = 128'(r);
    do rd(16'h0020, st); while (!st[3]);
    for (int i = 0; i < 4; i++) wr(16'h0240 + 16'(4*i), w[i*32 +: 32]);
    wr(16'h0250, 0);
endtask

// Completion queues in host memory
longint unsigned hcq_base[16];
int hcq_log2[16];
int hcq_cons[16];
// poll_cq reads this queue; 0: the registers
int poll_n = 0;

task automatic cq_setup(input int n, input longint unsigned base, input int log2, input int irq = 0);
    logic [15:0] b;
    b = 16'h0C00 + 16'(32*n);
    for (int k = 0; k < (16 << log2); k++) mem[base+k] = 8'h00;
    hcq_base[n] = base;
    hcq_log2[n] = log2;
    hcq_cons[n] = 0;
    wr(b + 0, base[31:0]);
    wr(b + 4, base[63:32]);
    wr(b + 8, {1'b1, 18'd0, 5'(irq), 4'd0, 4'(log2)});
endtask

// queue for the requests of a QP, and for its received messages
task automatic cq_map(input int qpn, input int n_send, input int n_recv);
    wr(16'h0310, {16'd0, 4'(n_recv), 4'(n_send), 8'(qpn)});
endtask

// tell the card what was read; arm: one interrupt when there is more
task automatic cq_db(input int n, input bit arm = 1'b0);
    wr(16'h0C0C + 16'(32*n), {arm, 15'd0, 16'(hcq_cons[n])});
endtask

function automatic logic [31:0] mem32(input longint unsigned a);
    return {mem[a+3], mem[a+2], mem[a+1], mem[a]};
endfunction

// next entry, from memory only. The consumer index is not reported here.
task automatic poll_host(input int n, output cqe_t e, output bit ok, input int timeout_us = 50);
    longint unsigned a;
    logic [31:0] w;
    bit phase;
    realtime t0;
    t0 = $realtime;
    ok = 1'b0;
    e = '0;
    a = hcq_base[n] + 16*(hcq_cons[n] % (1 << hcq_log2[n]));
    phase = !hcq_cons[n][hcq_log2[n]];
    while (!ok && $realtime - t0 < timeout_us * 1us) begin
        w = mem32(a + 12);
        if (w[31] == phase) begin
            if (w[30:0] != 31'(16'(hcq_cons[n]))) $display("ERROR node %0d: queue %0d entry %h, expected number %0d", ID, n, w, hcq_cons[n]);
            e = cqe_t'({mem32(a + 8), mem32(a + 4), mem32(a)});
            ok = w[30:0] == 31'(16'(hcq_cons[n]));
            hcq_cons[n]++;
            break;
        end
        @(posedge clk);
    end
endtask

task automatic poll_cq(output cqe_t e, output bit ok, input int timeout_us = 50);
    if (poll_n != 0) begin
        poll_host(poll_n, e, ok, timeout_us);
        if (ok) cq_db(poll_n);
    end else poll_regs(e, ok, timeout_us);
endtask

task automatic poll_regs(output cqe_t e, output bit ok, input int timeout_us = 50);
    logic [31:0] d;
    realtime t0;
    t0 = $realtime;
    ok = 1'b0;
    e = '0;
    while (!ok && $realtime - t0 < timeout_us * 1us) begin
        rd(16'h0300, d);
        if (d != 0) begin
            rd(16'h0304, d);
            e = cqe_t'(d);
            rd(16'h0308, d);
            e.len = d;
            rd(16'h030C, d);
            e.imm = d;
            ok = 1'b1;
        end
    end
endtask

endmodule
