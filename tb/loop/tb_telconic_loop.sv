// SPDX-License-Identifier: CERN-OHL-S-2.0
/*
 * Bench of telconic_loop_core: the same steps as boards/k7_480t/loop_test.tcl, through the
 * same AXI4 port. +ip=1: over IPv6. +part=N: 0 memory and single requests, 1 work queues,
 * 2 work queues with a bad link, 3 bad address and reset,
 * 4 WRITE and READ from both ends with a bad link (+seed: which packets are lost),
 * 5 long WRITEs and READs on one QP with a bad link (+seed), 6 packets out of order, sent
 * twice, delayed and marked, congestion control on (+seed; 4 slow memories and a link that
 * stops, 5 all of it), 7 through the network blocks
 * (+seed: 1 bad FCS, 2 slow receiver, 3 the same with flow control). run.sh runs them all.
 *
 * With SHORT_LINK defined the links hold only 128 beats. Part 4 with packets sent twice then
 * fills both of them, which once stopped both ends for good.
 */

`timescale 1ns / 1ps

// +show: every packet on the link
module link_monitor (
    input wire         clk,
    input wire         xfer,
    input wire         last,
    input wire         drop,
    input wire         hold,
    input wire         dup,
    input wire [511:0] d
);
wire v6 = d[7:4] == 4'd6;
wire [127:0] b = v6 ? d[48*8 +: 128] : d[28*8 +: 128];
bit show;
initial show = $test$plusargs("show");
logic first = 1'b1;
always @(posedge clk) if (xfer) begin
    first <= last;
    if (show && first) $display("  %0t -> %0d op %h qp %0d psn %h aeth %h%s%s%s", $realtime, (v6 ? d[39*8 +: 8] : d[19*8 +: 8]) - 1,
        b[0 +: 8], b[7*8 +: 8], {b[9*8 +: 8], b[10*8 +: 8], b[11*8 +: 8]}, {b[12*8 +: 8], b[13*8 +: 8], b[14*8 +: 8], b[15*8 +: 8]},
        drop ? " LOST" : "", hold ? " HELD" : "", dup ? " COPIED" : "");
end
endmodule

bind telconic_loop_link link_monitor mon_inst (.clk(clk), .xfer(xfer), .last(s_axis.tlast), .drop(drop), .hold(hold), .dup(dup), .d(s_axis.tdata));

// the output of the link: a beat that waits does not change, every packet comes out whole
module link_check (
    input wire         clk,
    input wire         rst,
    input wire         s_first,     // a packet that is not dropped comes in
    input wire         s_copy,
    input wire         valid,
    input wire         ready,
    input wire [576:0] m
);
logic         wait_reg = 1'b0;
logic [576:0] m_reg;
logic         first = 1'b1;
int           n_in = 0, n_out = 0;
int           sum_in = 0, sum_out = 0, beats = 0;
always @(posedge clk) begin
    wait_reg <= valid && !ready && !rst;
    m_reg <= m;
    if (wait_reg && !rst && (!valid || m != m_reg)) begin
        $display("ERROR at %0t: the output of the link changed while it waited", $realtime);
        tb_telconic_loop.errors++;
    end
    if (s_first) n_in <= n_in + 1 + int'(s_copy);
    if (valid && ready) begin
        first <= m[576];
        beats <= first ? 1 : beats + 1;
        // the IP length gives the number of beats
        if (first) sum_in <= m[7:4] == 6 ? {m[4*8 +: 8], m[5*8 +: 8]} + 40 : {m[2*8 +: 8], m[3*8 +: 8]};
        if (m[576]) begin
            automatic int len = !first ? sum_in : m[7:4] == 6 ? {m[4*8 +: 8], m[5*8 +: 8]} + 40 : {m[2*8 +: 8], m[3*8 +: 8]};
            n_out <= n_out + 1;
            if ((first ? 1 : beats + 1) != (len + 63)/64) begin
                $display("ERROR at %0t: packet of %0d bytes with %0d beats", $realtime, len, first ? 1 : beats + 1);
                tb_telconic_loop.errors++;
            end
        end
    end
    if (rst) begin
        first <= 1'b1;
        n_in <= 0;
        n_out <= 0;
    end
end
endmodule

bind telconic_loop_link link_check chk_inst (.clk(clk), .rst(rst), .s_first(xfer && first_reg && !drop), .s_copy(dup),
    .valid(m_axis.tvalid), .ready(m_axis.tready), .m(out_data));

module tb_telconic_loop;

import telconic_pkg::*;

localparam logic [31:0] TEST = 32'h0200_0000;
localparam logic [31:0] SRC = 32'h10000, DST = 32'h20000;

logic clk = 1'b0;
logic rst = 1'b1;
always #5 clk = !clk;
logic net_clk = 1'b0;
always #3.2 net_clk = !net_clk;

logic [31:0] awaddr = '0, wdata = '0, araddr = '0;
logic [7:0]  awlen = '0, arlen = '0;
logic        awvalid = 1'b0, wvalid = 1'b0, bready = 1'b0, arvalid = 1'b0, rready = 1'b0;
wire         awready, wready, bvalid, arready, rvalid, rlast;
wire  [31:0] rdata;
wire         led_error, led_traffic;

`ifdef SHORT_LINK
defparam dut.node[0].link_inst.DEPTH = 128;
defparam dut.node[1].link_inst.DEPTH = 128;
`endif

telconic_loop_core dut (
    .clk(clk), .rst(rst), .net_clk(net_clk),
    .s_axi_awaddr(awaddr), .s_axi_awlen(awlen), .s_axi_awvalid(awvalid), .s_axi_awready(awready),
    .s_axi_wdata(wdata), .s_axi_wvalid(wvalid), .s_axi_wready(wready),
    .s_axi_bvalid(bvalid), .s_axi_bready(bready),
    .s_axi_araddr(araddr), .s_axi_arlen(arlen), .s_axi_arvalid(arvalid), .s_axi_arready(arready),
    .s_axi_rdata(rdata), .s_axi_rlast(rlast), .s_axi_rvalid(rvalid), .s_axi_rready(rready),
    .led_error(led_error), .led_traffic(led_traffic)
);

int errors = 0;

int ip_mode = 0, part = 0;
logic [31:0] buf_w[256], buf_r[256];

task automatic fail(input string s);
    errors++;
    $display("ERROR at %0t: %s", $realtime, s);
    if (errors == 8) begin
        $display("FAIL");
        $finish;
    end
endtask

// the first n words of buf_w
task automatic wr_burst(input logic [31:0] a, input int n);
    awaddr <= a; awlen <= 8'(n-1); awvalid <= 1'b1;
    do @(posedge clk); while (!awready);
    awvalid <= 1'b0;
    for (int i = 0; i < n; i++) begin
        wdata <= buf_w[i]; wvalid <= 1'b1;
        do @(posedge clk); while (!wready);
        wvalid <= 1'b0;
    end
    bready <= 1'b1;
    do @(posedge clk); while (!bvalid);
    bready <= 1'b0;
    @(posedge clk);
endtask

task automatic rd_burst(input logic [31:0] a, input int n);
    araddr <= a; arlen <= 8'(n-1); arvalid <= 1'b1;
    do @(posedge clk); while (!arready);
    arvalid <= 1'b0;
    rready <= 1'b1;
    for (int i = 0; i < n; i++) begin
        do @(posedge clk); while (!rvalid);
        buf_r[i] = rdata;
        if (rlast != (i == n-1)) fail("rlast");
    end
    rready <= 1'b0;
    @(posedge clk);
endtask

task automatic wr(input logic [31:0] a, input logic [31:0] d);
    buf_w[0] = d;
    wr_burst(a, 1);
endtask

task automatic rd(input logic [31:0] a, output logic [31:0] d);
    rd_burst(a, 1);
    d = buf_r[0];
endtask

function automatic logic [31:0] node(input int n);
    return 32'(n) << 24;
endfunction

function automatic logic [31:0] memory(input int n, input logic [31:0] a);
    return (32'(n) << 24) + 32'h0080_0000 + a;
endfunction

function automatic logic [31:0] pat_word(input logic [31:0] seed, input logic [31:0] i);
    logic [31:0] x;
    x = seed ^ i;
    x = x ^ (x << 13);
    x = x ^ (x >> 17);
    x = x ^ (x << 5);
    return x;
endfunction

task automatic pattern(input int n, input bit check, input int addr, input int len, input logic [31:0] seed);
    logic [31:0] b, v;
    b = TEST + 32'h80 + 32'(32*n);
    wr(b + 0, addr);
    wr(b + 4, len);
    wr(b + 8, seed);
    wr(b + 12, check ? 2 : 1);
    do rd(b + 12, v); while (v[0]);
endtask

task automatic check(input string what, input int n, input int addr, input int len, input logic [31:0] seed, input int want = 0);
    logic [31:0] v, w;
    pattern(n, 1'b1, addr, len, seed);
    rd(TEST + 32'h90 + 32'(32*n), v);
    rd(TEST + 32'h94 + 32'(32*n), w);
    if (v != want) fail($sformatf("%s: %0d rows differ, expected %0d; first %h", what, v, want, w));
endtask

task automatic set_ip(input int n, output logic [127:0] a);
    a = ip_mode ? {96'h20010DB8_1122334455667788, 32'h0A000001 + 32'(n)} : 128'(32'h0A000001 + 32'(n));
endtask

task automatic setup_qp(input int n, input int qpn, input logic [23:0] tx_psn, input logic [23:0] rx_psn);
    qp_ctx_t  c;
    qp_conn_t q;
    logic [191:0] w;
    logic [127:0] ip;
    c = '0;
    c.new_state = 32'd3;
    c.qp_num = 24'(qpn);
    c.remote_psn = tx_psn;
    c.local_psn = rx_psn;
    w = 192'(c);
    for (int i = 0; i < 6; i++) wr(node(n) + 32'h100 + 32'(4*i), w[i*32 +: 32]);
    wr(node(n) + 32'h118, 0);
    q = '0;
    q.local_qpn = 16'(qpn);
    q.remote_qpn = 24'(qpn);
    set_ip(1-n, ip);
    q.remote_ip_address = ip;
    q.remote_udp_port = 16'd4791;
    w = 192'(q);
    for (int i = 0; i < 6; i++) wr(node(n) + 32'h140 + 32'(4*i), w[i*32 +: 32]);
    wr(node(n) + 32'h158, 0);
endtask

task automatic start_up();
    logic [127:0] ip;
    wr(TEST + 4, 1);
    wr(TEST + 4, 0);
    repeat (1000) @(posedge clk);
    for (int n = 0; n < 2; n++) begin
        set_ip(n, ip);
        wr(node(n) + 32'h10, ip_mode ? 2 : 1);
        if (ip_mode) for (int i = 0; i < 4; i++) wr(node(n) + 32'h30 + 32'(4*i), ip[i*32 +: 32]);
        else wr(node(n) + 32'h14, ip[31:0]);
        // short timeouts: the bench has no time for the normal ones
        wr(node(n) + 32'h58, {16'd400, 12'd40, 4'd12});
        for (int q = 1; q < 5; q++) setup_qp(n, q, n ? 24'h2000 : 24'hFFFFF0, n ? 24'hFFFFF0 : 24'h2000);
    end
    repeat (300) @(posedge clk);
endtask

task automatic post(input int n, input logic [4:0] op, input int qpn, input int laddr, input int raddr, input int len);
    sq_wqe_t q;
    logic [223:0] w;
    q = '0;
    q.opcode = op;
    q.qpn = 16'(qpn);
    q.signal = 1'b1;
    q.local_addr = 64'(laddr);
    q.remote_addr = 64'(raddr);
    q.len = 32'(len);
    w = 224'(q);
    for (int i = 0; i < 7; i++) wr(node(n) + 32'h200 + 32'(4*i), w[i*32 +: 32]);
    wr(node(n) + 32'h21C, 0);
endtask

task automatic post_recv(input int n, input int qpn, input int addr, input int len);
    rq_wqe_t r;
    logic [127:0] w;
    r.qpn = 16'(qpn);
    r.addr = 64'(addr);
    r.len = 32'(len);
    w = 128'(r);
    for (int i = 0; i < 4; i++) wr(node(n) + 32'h240 + 32'(4*i), w[i*32 +: 32]);
    wr(node(n) + 32'h250, 0);
endtask

task automatic completion(input string what, input int n, input int qpn, input bit bad = 1'b0);
    logic [31:0] v;
    cqe_t e;
    for (int t = 0; t < 3000; t++) begin
        rd(node(n) + 32'h300, v);
        if (v != 0) break;
    end
    if (v == 0) begin
        fail({what, ": no completion"});
        return;
    end
    rd(node(n) + 32'h304, v);
    e = '0;
    e[31:0] = v;
    if (e.error != bad || e.qpn != 16'(qpn)) fail($sformatf("%s: completion %h", what, v));
endtask

// a work queue with n_e entries of len bytes, in turn on the 'rows' pieces of SRC and DST
int LOG2 = 6;
task automatic ring(input int n, input int qpn, input logic [4:0] op, input int len);
    logic [31:0] b;
    logic [255:0] e;
    b = node(n) + 32'h1000 + 32'(32*qpn);
    for (int k = 0; k < (1 << LOG2); k++) begin
        e = {32'd0, 32'(len), 64'(op == SQ_OP_READ ? SRC + (k%4)*len : DST + (k%4)*len),
            64'(op == SQ_OP_READ ? DST + (k%4)*len : SRC + (k%4)*len), 32'd0, 23'd0, k == (1 << LOG2)-1, 3'd0, op};
        for (int i = 0; i < 8; i++) buf_w[(k%32)*8 + i] = e[i*32 +: 32];
        if (k%32 == 31) wr_burst(memory(n, 32'(qpn*'h2000 + 32*(k-31))), 256);
    end
    wr(b + 0, 32'(qpn*'h2000));
    wr(b + 4, 0);
    wr(b + 8, {1'b1, 27'd0, 4'(LOG2)});
endtask

logic [31:0] v, w, drops;
int e0, seed, loss, len, packets;
cqe_t e;
logic [2:0] done;

initial begin
    #30ms;
    $display("ERROR: bench timeout");
    $display("FAIL");
    $finish;
end

initial begin
    if (!$value$plusargs("ip=%d", ip_mode)) ip_mode = 0;
    if (!$value$plusargs("part=%d", part)) part = 0;
    repeat (20) @(posedge clk);
    rst <= 1'b0;
    repeat (20) @(posedge clk);

    // a block in reset must still answer, or JTAG would hang
    rd(TEST, v);
    if (v != 32'h4B374C50) fail($sformatf("ID %h", v));
    rd(node(1), v);
    if (v != 32'hDEADDEAD) fail($sformatf("register in reset: %h", v));
    wr(memory(0, 0), 32'h12345678);
    rd(memory(0, 0), v);
    if (v != 32'h12345678) fail($sformatf("memory in reset: %h", v));
    start_up();
    for (int n = 0; n < 2; n++) begin
        rd(node(n), v);
        if (v != 32'h54434E01) fail($sformatf("RDMA block %0d: ID %h", n, v));
    end
    $display("%-4s registers", errors == 0 ? "ok" : "FAIL");

    if (part == 0) begin
    // memory and pattern engine, against each other
    e0 = errors;
    for (int n = 0; n < 2; n++) begin
        for (int i = 0; i < 256; i++) buf_w[i] = pat_word(32'hABCD, i);
        wr_burst(memory(n, 32'h3F000), 256);
        rd_burst(memory(n, 32'h3F000), 256);
        for (int i = 0; i < 256; i++) if (buf_r[i] != pat_word(32'hABCD, i)) fail($sformatf("memory word %0d: %h", i, buf_r[i]));
        check("pattern written by hand", n, 'h3F000, 1024, 32'hABCD);
        check("wrong seed", n, 'h3F000, 1024, 32'hABCE, 16);
        wr(memory(n, 32'h3F104), 0);
        check("one wrong word", n, 'h3F000, 1024, 32'hABCD, 1);
        rd(TEST + 32'h94 + 32'(32*n), v);
        if (v != 32'h3F100/64) fail($sformatf("first bad row %h", v));
        check("wrong word after the end", n, 'h3F000, 'h104, 32'hABCD);
        pattern(n, 0, 'h3E000, 130, 32'h77);
        rd_burst(memory(n, 32'h3E000), 33);
        for (int i = 0; i < 32; i++) if (buf_r[i] != pat_word(32'h77, i)) fail($sformatf("pattern word %0d: %h", i, buf_r[i]));
        if (buf_r[32][15:0] != 16'(pat_word(32'h77, 32))) fail("pattern: last bytes");
    end
    $display("%-4s memory and pattern engine", errors == e0 ? "ok" : "FAIL");

    // every operation, whole rows
    e0 = errors;
    for (int k = 0; k < 6; k++) begin
        automatic int len = k == 0 ? 64 : k == 1 ? 1 : k == 2 ? 4096 : k == 3 ? 4097 : k == 4 ? 20000 : 65535;
        pattern(0, 0, SRC, len, 32'h100 + 32'(k));
        post(0, SQ_OP_WRITE, 1, SRC, DST, len);
        completion("WRITE", 0, 1);
        check($sformatf("WRITE of %0d bytes", len), 1, DST, len, 32'h100 + 32'(k));
        pattern(1, 0, SRC, len, 32'h200 + 32'(k));
        post(0, SQ_OP_READ, 2, DST, SRC, len);
        completion("READ", 0, 2);
        check($sformatf("READ of %0d bytes", len), 0, DST, len, 32'h200 + 32'(k));
        pattern(1, 0, SRC, len, 32'h300 + 32'(k));
        post_recv(0, 3, DST, len);
        repeat (200) @(posedge clk);
        post(1, SQ_OP_SEND, 3, SRC, 0, len);
        completion("SEND", 1, 3);
        completion("receive", 0, 3);
        check($sformatf("SEND of %0d bytes", len), 0, DST, len, 32'h300 + 32'(k));
    end
    $display("%-4s WRITE, READ and SEND", errors == e0 ? "ok" : "FAIL");

    // any alignment: compared byte by byte, with the bytes around it
    e0 = errors;
    for (int k = 0; k < 24; k++) begin
        automatic int so = $urandom_range(63), d_o = $urandom_range(1, 63), len = $urandom_range(1, 150);
        automatic byte unsigned s[256], d[256];
        for (int i = 0; i < 64; i++) begin
            buf_w[i] = $urandom;
            for (int b = 0; b < 4; b++) s[4*i+b] = buf_w[i][8*b +: 8];
        end
        wr_burst(memory(k%2, SRC), 64);
        for (int i = 0; i < 64; i++) buf_w[i] = 32'hEEEEEEEE;
        wr_burst(memory(1-k%2, DST), 64);
        post(k%2, SQ_OP_WRITE, 1, SRC + so, DST + d_o, len);
        completion("unaligned WRITE", k%2, 1);
        rd_burst(memory(1-k%2, DST), 64);
        for (int i = 0; i < 256; i++) begin
            automatic byte unsigned want = i >= d_o && i < d_o+len ? s[so + i - d_o] : 8'hEE;
            if (buf_r[i/4][8*(i%4) +: 8] != want) begin
                fail($sformatf("unaligned WRITE %0d -> %0d, %0d bytes: byte %0d", so, d_o, len, i));
                break;
            end
        end
    end
    $display("%-4s WRITE with any alignment", errors == e0 ? "ok" : "FAIL");

    rd(TEST + 32'h18, v);
    if (v != 0 || led_error) fail($sformatf("accesses outside of the memory: %h", v));
    end

    // work queues on two QPs, without and with a bad link
    for (int f = 0; f < 2; f++) if (part == 1 + f) begin
        e0 = errors;
        wr(TEST + 32'h8, f ? 32'h0800_0800 : 0);
        wr(TEST + 32'hC, f ? 32'h0800_0800 : 0);
        wr(TEST + 32'h10, 0);
        pattern(0, 0, SRC, 4*4096, 32'h5000 + f);
        pattern(1, 0, SRC, 4*4096, 32'h6000 + f);
        pattern(1, 0, DST, 4*4096, 32'h1);
        pattern(0, 0, DST, 4*4096, 32'h1);
        // WRITEs of host 0 fill host 1, READs of host 0 fill host 0
        ring(0, 1, SQ_OP_WRITE, 4096);
        ring(0, 2, SQ_OP_READ, 4096);
        for (int r = 1; r <= 3; r++) begin
            wr(node(0) + 32'h102C, 32'(r << LOG2));
            wr(node(0) + 32'h104C, 32'(r << LOG2));
            done = '0;
            for (int c = 0; c < 2; c++) begin
                v = 0;
                for (int t = 0; t < 60000 && v == 0; t++) rd(node(0) + 32'h300, v);
                if (v == 0) fail("work queues: no completion");
                else begin
                    rd(node(0) + 32'h304, v);
                    e = '0;
                    e[31:0] = v;
                    if (e.error || e.qpn < 1 || e.qpn > 2) fail($sformatf("work queues: completion %h", v));
                    else done[e.qpn] = 1'b1;
                end
            end
            // one of each queue
            if (done != 3'b110) fail($sformatf("completions of the queues: %b", done));
        end
        for (int q = 1; q < 3; q++) begin
            rd(node(0) + 32'h1010 + 32'(32*q), v);
            if (v[15:0] != 16'(3 << LOG2)) fail($sformatf("queue of QP %0d: status %h", q, v));
        end
        rd(node(0) + 32'h80, v);
        if (v != 0) fail($sformatf("failed QPs %h", v));
        check("work queue WRITEs", 1, DST, 4*4096, 32'h5000 + f);
        check("work queue READs", 0, DST, 4*4096, 32'h6000 + f);
        rd(TEST + 32'h28, drops);
        rd(TEST + 32'h2C, w);
        rd(TEST + 32'h20, v);
        if (f == 0 ? (drops != 0 || w != 0) : (drops == 0 || w == 0)) fail($sformatf("%0d packets dropped, %0d damaged", drops, w));
        $display("%-4s work queues%s: 384 requests, %0d packets 0 -> 1, %0d dropped, %0d damaged (%0t)", errors == e0 ? "ok" : "FAIL",
            f ? ", bad link" : "", v, drops, w, $realtime);
        // stop the queues
        wr(node(0) + 32'h1028, 0);
        wr(node(0) + 32'h1048, 0);
        repeat (500) @(posedge clk);
    end
    wr(TEST + 32'h8, 0);
    wr(TEST + 32'hC, 0);

    // WRITE and READ from host 0 and READ (odd seeds: WRITE) from host 1, all at the same time
    if (part == 4) begin
        automatic int n_done = 0, quiet = 0;
        automatic logic [31:0] p = 0, p_old = 0;
        automatic realtime t_last = 0;
        e0 = errors;
        if (!$value$plusargs("seed=%d", seed)) seed = 1;
        dut.node[0].link_inst.lfsr_reg = 32'h1234_5678 ^ (32'(seed) * 32'h9E37_79B1);
        dut.node[1].link_inst.lfsr_reg = 32'h9ABC_DEF1 ^ (32'(seed) * 32'h85EB_CA77);
        dut.node[0].link_inst.lfsr2_reg = ~dut.node[0].link_inst.lfsr_reg;
        dut.node[1].link_inst.lfsr2_reg = ~dut.node[1].link_inst.lfsr_reg;
        if (!$value$plusargs("loss=%d", loss)) loss = 7864;
        if (!$value$plusargs("len=%d", len)) len = 64;
        if (!$value$plusargs("packets=%d", packets)) packets = 12000;
        LOG2 = 8;
        wr(TEST + 32'h8, loss);
        wr(TEST + 32'hC, loss);
        // packets sent twice or held back, probability / 65536
        if (!$value$plusargs("copy=%d", v)) v = 0;
        if (!$value$plusargs("hold=%d", w)) w = 0;
        for (int i = 0; i < 2; i++) wr(TEST + 32'h64 + 32'(4*i), {v[15:0], w[15:0]});
        if (!$value$plusargs("delay=%d", w)) w = 0;
        for (int i = 0; i < 2; i++) wr(TEST + 32'h6C + 32'(4*i), {11'd0, 1'($test$plusargs("full") ? 1 : 0), w[3:0], 16'd0});
        for (int n = 0; n < 2; n++) wr(node(n) + 32'h58, {16'd200, 12'd40, 4'd15});
        ring(0, 1, SQ_OP_WRITE, len);
        ring(0, 2, SQ_OP_READ, len);
        ring(1, 4, SQ_OP_READ, len);
        if ($test$plusargs("both")) ring(1, 3, SQ_OP_WRITE, len);
        // the queues never run empty: a doorbell as soon as there is a free entry
        while (quiet < 200 && errors == e0 && p < packets) begin
            for (int k = 0; k < ($test$plusargs("both") ? 4 : 3); k++) begin
                automatic logic [31:0] b = k == 0 ? node(0) + 32'h1020 : k == 1 ? node(0) + 32'h1040 : k == 2 ? node(1) + 32'h1080 : node(1) + 32'h1060;
                rd(b + 32'h10, v);
                wr(b + 32'h0C, 32'(16'(v[15:0] + 16'(1 << LOG2))));
            end
            for (int n = 0; n < 2; n++) begin
                rd(node(n) + 32'h300, v);
                if (v != 0) begin
                    rd(node(n) + 32'h304, v);
                    e = '0;
                    e[31:0] = v;
                    if (e.error) fail($sformatf("host %0d: completion %h", n, v));
                    n_done++;
                end
            end
            rd(TEST + 32'h20, p);
            rd(TEST + 32'h40, v);
            p += v;
            // longer than the longest timeout
            quiet = p == p_old ? quiet + 1 : 0;
            if (p / 2000 != p_old / 2000) $display("  at %0t: %0d packets", $realtime, p);
            p_old = p;
            if (quiet == 0) t_last = $realtime;
            repeat (300) @(posedge clk);
        end
        if (quiet == 200) fail($sformatf("no packets since %0t, after %0d packets", t_last, p));
        rd(node(0) + 32'h80, v);
        rd(node(1) + 32'h80, w);
        if (v != 0 || w != 0) fail($sformatf("failed QPs %h, %h", v, w));
        $display("%-4s WRITE and READ from both ends, bad link: %0d packets (%0t)", errors == e0 ? "ok" : "FAIL", p, $realtime);
    end

    // WRITEs of three packets and READs, in turn on QP 1 of host 0. A repeated READ often arrives
    // between the packets of a WRITE; the rest of the WRITE must still go to the right place.
    if (part == 5) begin
        automatic logic [255:0] entry;
        automatic logic [31:0] a;
        e0 = errors;
        if (!$value$plusargs("seed=%d", seed)) seed = 1;
        dut.node[0].link_inst.lfsr_reg = 32'h1234_5678 ^ (32'(seed) * 32'h9E37_79B1);
        dut.node[1].link_inst.lfsr_reg = 32'h9ABC_DEF1 ^ (32'(seed) * 32'h85EB_CA77);
        wr(TEST + 32'h8, 32'd3000);
        wr(TEST + 32'hC, 32'd3000);
        for (int n = 0; n < 2; n++) wr(node(n) + 32'h58, {16'd200, 12'd40, 4'd15});
        for (int k = 0; k < 64; k++) begin
            a = 32'((k/2)%4) * (k%2 ? 32'h1000 : 32'h3000);
            entry = k%2 ? {32'd0, 32'h1000, 64'(SRC + a), 64'(DST + a), 32'd0, 23'd0, k == 63, 3'd0, SQ_OP_READ}
                : {32'd0, 32'h3000, 64'(DST + a), 64'(SRC + a), 32'd0, 23'd0, 1'b0, 3'd0, SQ_OP_WRITE};
            for (int i = 0; i < 8; i++) buf_w[(k%32)*8 + i] = entry[i*32 +: 32];
            if (k%32 == 31) wr_burst(memory(0, 32'h2000 + 32'(32*(k-31))), 256);
        end
        wr(node(0) + 32'h1020, 32'h2000);
        wr(node(0) + 32'h1024, 0);
        wr(node(0) + 32'h1028, {1'b1, 27'd0, 4'd6});
        pattern(0, 0, SRC, 'hC000, 32'h7000);
        pattern(1, 0, SRC, 'hC000, 32'h7001);
        // nothing may be written here
        pattern(1, 0, 0, 'h10000, 32'h7002);
        for (int r = 1; r <= 6 && errors == e0; r++) begin
            pattern(1, 0, DST, 'hC000, 32'h1);
            pattern(0, 0, DST, 'hC000, 32'h1);
            wr(node(0) + 32'h102C, 32'(64*r));
            v = 0;
            for (int t = 0; t < 60000 && v == 0; t++) rd(node(0) + 32'h300, v);
            if (v == 0) fail("no completion");
            rd(node(0) + 32'h304, v);
            e = '0;
            e[31:0] = v;
            if (e.error) fail($sformatf("completion %h", v));
            check($sformatf("pass %0d: WRITEs", r), 1, DST, 'hC000, 32'h7000);
            check($sformatf("pass %0d: READs", r), 0, DST, 'h4000, 32'h7001);
            check($sformatf("pass %0d: memory from address 0", r), 1, 0, 'h10000, 32'h7002);
        end
        rd(TEST + 32'h28, drops);
        rd(TEST + 32'h20, v);
        $display("%-4s WRITEs and READs on one QP, bad link: %0d packets, %0d lost (%0t)", errors == e0 ? "ok" : "FAIL", v, drops, $realtime);
    end

    // all queues from both ends and SENDs, over a link that changes the order
    if (part == 6) begin
        automatic int n_in[2], n_out[2];
        e0 = errors;
        if (!$value$plusargs("seed=%d", seed)) seed = 1;
        for (int i = 0; i < 2; i++) begin
            // 1: nothing is overtaken, all wait. 2: many of all kinds. 3: also lost and damaged
            wr(TEST + 32'h64 + 32'(4*i), seed == 1 ? 32'h0000_FFFF : 32'h1000_1000);
            wr(TEST + 32'h6C + 32'(4*i), seed == 1 ? 32'h0018_0000 : 32'h001A_2000);
            wr(TEST + 32'h8 + 32'(4*i), seed == 3 || seed == 5 ? 32'h0400_0400 : 0);
        end
        if (seed == 4) for (int i = 0; i < 2; i++) begin
            wr(TEST + 32'h64 + 32'(4*i), 0);
            wr(TEST + 32'h6C + 32'(4*i), 0);
        end
        if (seed >= 4) for (int n = 0; n < 2; n++) begin
            // reads up to 5 us, writes up to 2.5 us, some of both 41 us; link: 20 us
            wr(TEST + 32'hD4 + 32'(4*n), 32'h0800_0C89);
            wr(TEST + 32'hDC + 32'(4*n), 32'h000B_0100);
        end
        wr(TEST + 32'h10, 0);
        for (int n = 0; n < 2; n++) begin
            wr(node(n) + 32'h58, {16'd200, 12'd40, 4'd15});
            wr(node(n) + 32'h608, 1000);
            wr(node(n) + 32'h600, 3);
            pattern(n, 0, SRC, 4*4096, 32'h8000 + 32'(n));
            pattern(n, 0, DST, 16*4096, 32'h1);
        end
        // READs go to the same place as the WRITEs of the other side, so one of a kind per host
        ring(0, 1, SQ_OP_WRITE, 4096);
        ring(1, 2, SQ_OP_WRITE, 4096);
        for (int r = 1; r <= 3; r++) begin
            wr(node(0) + 32'h102C, 32'(r << LOG2));
            wr(node(1) + 32'h104C, 32'(r << LOG2));
            // SENDs between them, every one must arrive once and in order
            for (int k = 0; k < 6; k++) begin
                for (int n = 0; n < 2; n++) post_recv(1-n, 3, DST + 'h8000 + k*'h1000, 4096);
                for (int n = 0; n < 2; n++) post(n, SQ_OP_SEND, 3, SRC + k*64, 0, 1000 + k);
            end
            for (int n = 0; n < 2; n++) begin
                automatic int n_recv = 0, n_sent = 0, n_ring = 0;
                while (n_recv + n_sent + n_ring < 13 && errors == e0) begin
                    v = 0;
                    for (int t = 0; t < 60000 && v == 0; t++) rd(node(n) + 32'h300, v);
                    if (v == 0) fail($sformatf("host %0d: %0d received, %0d sent, %0d of the queue", n, n_recv, n_sent, n_ring));
                    else begin
                        rd(node(n) + 32'h304, v);
                        rd(node(n) + 32'h308, w);
                        e = '0;
                        e[31:0] = v;
                        if (e.error) fail($sformatf("host %0d: completion %h", n, v));
                        else if (e.recv) begin
                            if (w != 32'(1000 + n_recv)) fail($sformatf("message %0d has %0d bytes", n_recv, w));
                            n_recv++;
                        end
                        else if (e.qpn == 3) n_sent++;
                        else n_ring++;
                    end
                end
                if (n_recv != 6 || n_sent != 6 || n_ring != 1) fail($sformatf("host %0d: %0d received, %0d sent, %0d of the queue", n, n_recv, n_sent, n_ring));
            end
        end
        check("WRITEs to host 1", 1, DST, 4*4096, 32'h8000);
        check("WRITEs to host 0", 0, DST, 4*4096, 32'h8001);
        // everything on the link comes out
        repeat (20000) @(posedge clk);
        n_in[0] = dut.node[0].link_inst.chk_inst.n_in; n_out[0] = dut.node[0].link_inst.chk_inst.n_out;
        n_in[1] = dut.node[1].link_inst.chk_inst.n_in; n_out[1] = dut.node[1].link_inst.chk_inst.n_out;
        for (int i = 0; i < 2; i++) begin
            if (n_in[i] != n_out[i]) fail($sformatf("link %0d: %0d packets in, %0d out", i, n_in[i], n_out[i]));
            rd_burst(TEST + 32'h20 + 32'(32*i), 8);
            $display("     link %0d: %0d packets, %0d lost, %0d damaged, %0d held back, %0d copied, %0d marked", i,
                buf_r[0], buf_r[2], buf_r[3], buf_r[5], buf_r[6], buf_r[7]);
            if (seed != 4 && (buf_r[5] == 0 || seed != 1 && (buf_r[6] == 0 || buf_r[7] == 0))) fail("nothing happened on the link");
            w = buf_r[7];
            rd(node(1-i) + 32'h82C, v);
            // copies count again, damaged ones too: they are inspected before the ICRC check
            if (seed == 1 ? v != 0 : v < w) fail($sformatf("host %0d: %0d marks, %0d on the link", 1-i, v, w));
            rd(node(i) + 32'h80, v);
            if (v != 0) fail($sformatf("failed QPs %h", v));
            rd(TEST + 32'h74 + 32'(4*i), v);
            $display("     link %0d: %0d more lost because it was full", i, v);
            if (seed >= 4) begin
                rd(TEST + 32'hE4 + 32'(4*i), v);
                rd(TEST + 32'hEC + 32'(4*i), w);
                $display("     host %0d: %0d stalls of the memory, %0d of the link to it", i, v, w);
                if (v == 0 || w == 0) fail("nothing stopped");
            end
        end
        $display("%-4s packets out of order, twice, late, marked (%0t)", errors == e0 ? "ok" : "FAIL", $realtime);
    end

    // Ethernet and the network blocks between the two ends, with other frames at the same time
    if (part == 7) begin
        automatic logic [127:0] ip;
        automatic logic [31:0] over[2], paused[2];
        e0 = errors;
        if (!$value$plusargs("seed=%d", seed)) seed = 1;
        wr(TEST + 32'h4, 1);
        wr(TEST + 32'hC0, 32'h0000_040D | (seed == 3 ? 2 : 0));
        start_up();
        for (int n = 0; n < 2; n++) begin
            set_ip(1-n, ip);
            // neighbor 5: the other side
            for (int i = 0; i < 4; i++) wr(node(n) + 32'h4A0 + 32'(4*i), ip[i*32 +: 32]);
            wr(node(n) + 32'h4B0, 32'hC0DE_0000 + 32'(1-n));
            wr(node(n) + 32'h4B4, 32'h8000_0200 | (ip_mode ? 32'h4000_0000 : 0));
            wr(node(n) + 32'h18, 32'hC0DE_0000 + 32'(n));
            wr(node(n) + 32'h1C, 32'h200);
            // slower than JTAG would see it: no timeouts while a receiver is slow
            wr(node(n) + 32'h58, {16'd1000, 12'd400, 4'd15});
            if (seed != 1) begin
                wr(node(n) + 32'h40, 32'h0003_5123);
                wr(node(n) + 32'h44, 32'h0000_019A);
                wr(TEST + 32'hC4 + 32'(4*n), 40);
            end else wr(TEST + 32'hCC + 32'(4*n), 1500);
            if (seed == 3) wr(node(n) + 32'h50, 32'hB);
            pattern(n, 0, SRC, 4*4096, 32'h9000 + 32'(n));
            pattern(n, 0, DST, 4*4096, 32'h1);
        end
        LOG2 = 5;
        // a READ and the WRITE from the other side bring the same data to the same place
        ring(0, 1, SQ_OP_WRITE, 4096);
        ring(0, 2, SQ_OP_READ, 4096);
        ring(1, 3, SQ_OP_WRITE, 4096);
        ring(1, 4, SQ_OP_READ, 4096);
        for (int r = 1; r <= 2; r++) begin
            wr(node(0) + 32'h102C, 32'(r << LOG2));
            wr(node(0) + 32'h104C, 32'(r << LOG2));
            wr(node(1) + 32'h106C, 32'(r << LOG2));
            wr(node(1) + 32'h108C, 32'(r << LOG2));
            for (int k = 0; k < 4 && errors == e0; k++) begin
                v = 0;
                for (int t = 0; t < 200000 && v == 0; t++) rd(node(k/2) + 32'h300, v);
                if (v == 0) fail("no completion");
                rd(node(k/2) + 32'h304, v);
                e = '0;
                e[31:0] = v;
                if (e.error) fail($sformatf("completion %h", v));
            end
        end
        // stop the other frames, let the last ones arrive
        wr(TEST + 32'hC0, 32'h0000_0401 | (seed == 3 ? 2 : 0));
        repeat (20000) @(posedge clk);
        for (int n = 0; n < 2; n++) begin
            check("data through the network", n, DST, 4*4096, 32'h9000 + 32'(1-n));
            rd(node(n) + 32'h848, over[n]);
            rd(node(n) + 32'h84C, w);
            rd_burst(TEST + 32'h100 + 32'(64*n), 10);
            paused[n] = buf_r[5];
            $display("     wire %0d: %0d RoCE frames, %0d bad, %0d others, %0d paused cycles; host %0d lost %0d", n, buf_r[0], buf_r[1], buf_r[2], buf_r[5], n, over[n]);
            if (buf_r[3] != 0) fail($sformatf("a frame with a hole, %0d cycles", buf_r[3]));
            if (buf_r[6] < 20 || buf_r[2] != buf_r[6] || buf_r[7] != buf_r[6] || buf_r[8] != 0 || buf_r[9] != buf_r[6])
                fail($sformatf("other frames: %0d sent, %0d on the wire, %0d received, %0d wrong, %0d completed", buf_r[6], buf_r[2], buf_r[7], buf_r[8], buf_r[9]));
            // bad frames of this wire are counted on the other side
            rd(node(1-n) + 32'h84C, w);
            if (w != buf_r[1] || (seed == 1) != (w != 0)) fail($sformatf("%0d bad frames counted, %0d on the wire", w, buf_r[1]));
            if ((seed == 2) != (over[n] != 0)) fail($sformatf("host %0d: %0d frames lost in the receive FIFO", n, over[n]));
            if ((seed == 3) != (paused[n] != 0)) fail($sformatf("wire %0d: %0d cycles paused", n, paused[n]));
        end
        // no neighbor: nothing is sent
        wr(node(0) + 32'h4B4, 0);
        rd(node(0) + 32'h808, v);
        rd(TEST + 32'h100, w);
        post(0, SQ_OP_WRITE, 1, SRC, DST, 64);
        repeat (3000) @(posedge clk);
        rd(node(0) + 32'h808, e[31:0]);
        if (e[31:0] == v) fail("missing neighbor not counted");
        rd(TEST + 32'h100, v);
        if (v != w) fail("frame without a neighbor");
        $display("%-4s through the network blocks (%0t)", errors == e0 ? "ok" : "FAIL", $realtime);
    end

    if (part == 3) begin
    // an address outside of the memory is noticed
    post(0, SQ_OP_WRITE, 4, SRC, 'h40000, 64);
    repeat (3000) @(posedge clk);
    rd(TEST + 32'h18, v);
    if (v != 32'h0001_0000 || !led_error) fail($sformatf("access outside of the memory: %h", v));
    // the test can start again
    start_up();
    pattern(0, 0, SRC, 5000, 32'h900);
    post(0, SQ_OP_WRITE, 1, SRC, DST, 5000);
    completion("WRITE after a reset", 0, 1);
    check("WRITE after a reset", 1, DST, 5000, 32'h900);
    rd(TEST + 32'h18, v);
    if (v != 0) fail("access counter after a reset");
    $display("%-4s bad address, reset", errors == 0 ? "ok" : "FAIL");
    end
    $display("%s", errors == 0 ? "PASS" : "FAIL");
    $finish;
end

endmodule
