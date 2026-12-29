// SPDX-License-Identifier: CERN-OHL-S-2.0
/*
 * RDMA bench: two telconic_rdma blocks with the RoCE core, connected back to
 * back (IP packets, below the Ethernet shim). Work requests go through the
 * registers; the data is checked in the host memories.
 *
 * The link can drop or damage one packet. Each packet is also checked on the
 * link, with an ICRC computed here.
 *
 * +part=N selects the tests: 0 WRITE, 1 READ, 2 several requests, refused
 * requests and SEND, 3 to 6 WRITE and 7, 8 READ with a lost or damaged packet,
 * 9 memory regions, 10 to 15 incoming SEND (receive queue), 16 to 22 and 26
 * lost connections, lost and unusual answers, 23 to 25 and 27 READs mixed with other
 * requests. run.sh runs them all at the same time.
 * 28 to 31 immediate data and requests without data, 32 reset with requests in flight.
 * 33 to 36 completion queues in host memory.
 * 37 to 41 work queues in host memory.
 * 42 packets of every length, 43 congestion marks and notifications.
 * +ip=1: all connections over IPv6, +ip=2: QP 1 over IPv6 and QP 2 over IPv4.
 * +stall stops the link at random. SEG_B = 32: staging RAM as with 256-bit PCIe.
 */

`timescale 1ns / 1ps

module tb_telconic_rdma #(
    parameter int SEG_B = 64
);

import telconic_pkg::*;

localparam logic [31:0] IP0 = 32'h0A000001, IP1 = 32'h0A000002;

logic clk = 1'b0;
logic rst = 1'b1;
always #2 clk = !clk;

telconic_axis_if #(.DATA_W(512), .KEEP_EN(1), .LAST_EN(1), .USER_EN(1), .USER_W(1)) tx[2](), rx[2]();

tb_node #(.ID(0), .SEG_B(SEG_B)) n0(.clk(clk), .rst(rst), .s_axis_net_rx(rx[0]), .m_axis_net_tx(tx[0]));
tb_node #(.ID(1), .SEG_B(SEG_B)) n1(.clk(clk), .rst(rst), .s_axis_net_rx(rx[1]), .m_axis_net_tx(tx[1]));

int errors = 0;
int pkts[2] = '{0, 0};
// index of the packet to drop / damage, counted by pkts; -1: none
int drop_at[2] = '{-1, -1};
int bad_at[2] = '{-1, -1};
// change the opcode of a packet, with a correct ICRC
int op_at[2] = '{-1, -1};
logic [7:0] op_new = 8'h17;
// the same for the syndrome of an ACK
int syn_at[2] = '{-1, -1};
// drop all packets to this QP
logic [23:0] dead_qp[2] = '{0, 0};
// drop all READ data
bit drop_read[2] = '{0, 0};
// stop the link for a while
bit hold[2] = '{0, 0};
// mark packets like a congested switch
bit mark_ce[2] = '{0, 0};
bit show = 1'b0;
bit stall = 1'b0;

logic [31:0] crc_table[256];

initial begin
    for (int i = 0; i < 256; i++) begin
        crc_table[i] = i;
        repeat (8) crc_table[i] = crc_table[i][0] ? (crc_table[i] >> 1) ^ 32'hEDB88320 : crc_table[i] >> 1;
    end
end

// link: tx[i] -> rx[1-i]
for (genvar i = 0; i < 2; i++) begin : link
    logic go = 1'b1;
    byte unsigned q[$];

    logic first = 1'b1;
    logic dead_reg = 1'b0;
    // the BTH follows the UDP header
    wire       v6 = tx[i].tdata[7:4] == 4'd6;
    wire [7:0] op = v6 ? tx[i].tdata[48*8 +: 8] : tx[i].tdata[28*8 +: 8];
    wire [23:0] dqp = v6 ? {tx[i].tdata[53*8 +: 8], tx[i].tdata[54*8 +: 8], tx[i].tdata[55*8 +: 8]}
            : {tx[i].tdata[33*8 +: 8], tx[i].tdata[34*8 +: 8], tx[i].tdata[35*8 +: 8]};
    wire  read_data = op >= 8'h0D && op <= 8'h10;
    wire  dead = first ? (drop_read[i] && read_data) || dead_qp[i] != 0 && dqp == dead_qp[i] : dead_reg;
    always @(posedge clk) if (!rst && tx[i].tvalid && tx[i].tready) begin
        first <= tx[i].tlast;
        dead_reg <= dead;
    end

    wire drop = pkts[i] == drop_at[i] || dead;
    wire bad = pkts[i] == bad_at[i] && tx[i].tlast;

    // Change one byte of the first beat. The ICRC changes by the CRC of the difference,
    // with zeros up to its end; it may be in the next beat.
    wire       chg = pkts[i] == op_at[i] || pkts[i] == syn_at[i];
    wire [7:0] chg_val = pkts[i] == op_at[i] ? op_new : 8'h62;
    int          chg_at, chg_end;
    logic [31:0] delta, delta_reg = '0;
    logic [511:0] d;

    always_comb begin
        chg_at = (pkts[i] == op_at[i] ? 28 : 40) + (v6 ? 20 : 0);
        chg_end = tx[i].tlast ? $countones(tx[i].tkeep) - 4 : 64;
        d = tx[i].tdata ^ 512'(bad);
        delta = first ? crc_table[d[chg_at*8 +: 8] ^ chg_val] : delta_reg;
        for (int k = first ? chg_at+1 : 0; k < chg_end; k++) delta = (delta >> 8) ^ crc_table[delta[7:0]];
        if (chg && first) d[chg_at*8 +: 8] = chg_val;
        if (chg && tx[i].tlast) d[chg_end*8 +: 32] ^= delta;
        // what routers change; the ICRC must not notice. A flow label of 44 looks like the
        // length of an IPv4 packet without data.
        if (first && v6) begin
            {d[1*8 +: 4], d[2*8 +: 8], d[3*8 +: 8]} = tx[i].tlast || pkts[i] % 3 == 0 ? 20'd44 : 20'(pkts[i] * 'h13579);
            d[7*8 +: 8] = 8'd61;
            if (mark_ce[i]) d[1*8+4 +: 2] = 2'b11;
        end else if (first && mark_ce[i]) d[1*8 +: 2] = 2'b11;
    end

    always @(posedge clk) if (tx[i].tvalid && tx[i].tready) delta_reg <= delta;

    assign rx[1-i].tdata  = d;
    // the Ethernet MAC makes the shortest frame longer: 60 - 14 bytes
    assign rx[1-i].tkeep  = tx[i].tkeep | (first ? 64'h3FFFFFFFFFFF : 64'h0);
    assign rx[1-i].tstrb  = rx[1-i].tkeep;
    assign rx[1-i].tid    = '0;
    assign rx[1-i].tdest  = '0;
    assign rx[1-i].tuser  = '0;
    assign rx[1-i].tlast  = tx[i].tlast;
    assign rx[1-i].tvalid = tx[i].tvalid && !drop && go;
    assign tx[i].tready   = (rx[1-i].tready || drop) && go;

    // never take back an offered beat
    always @(posedge clk) begin
        if (!(rx[1-i].tvalid && !rx[1-i].tready)) go <= !hold[i] && (!stall || $urandom_range(3) == 0);
    end

    always @(posedge clk) begin
        if (!rst && tx[i].tvalid && tx[i].tready) begin
            for (int b = 0; b < 64; b++) if (tx[i].tkeep[b]) q.push_back(tx[i].tdata[b*8 +: 8]);
            if (tx[i].tlast) begin
                check_packet(i, q);
                q.delete();
                pkts[i] <= pkts[i] + 1;
            end
        end
    end
end

function automatic void fail(input string s);
    errors++;
    $display("ERROR at %0t: %s", $realtime, s);
    if (errors == 5) begin
        $display("FAIL");
        $finish;
    end
endfunction

// IP, UDP and BTH fields, and the ICRC (RoCEv2 annex A17)
// immediate data on the link: of the last packet of node 0 that had some
logic [31:0] wire_imm = 0;
int zero_pkts = 0;
int v6_pkts = 0;
int cnps = 0;

function automatic void check_packet(input int i, ref byte unsigned p[$]);
    int n, h, ulen;
    bit v6;
    logic [31:0] crc, got, me, other;
    logic [127:0] src, dst;
    n = p.size();
    v6 = n > 0 && p[0][7:4] == 4'd6;
    h = v6 ? 40 : 20;
    if (n < h + 24) begin
        fail($sformatf("node %0d sent %0d bytes", i, n));
        return;
    end
    ulen = {p[h+4], p[h+5]};
    if (show) $display("  %0d->%0d IPv%0d op %h qp %h psn %h, %0d bytes", i, 1-i, p[0][7:4], p[h+8],
        {p[h+13], p[h+14], p[h+15]}, {p[h+17], p[h+18], p[h+19]}, n);
    me = i ? IP1 : IP0;
    other = i ? IP0 : IP1;
    if (v6 != n0.qp_v6(int'({p[h+13], p[h+14], p[h+15]}))) fail($sformatf("node %0d: IPv%0d packet to QP %0d", i, p[0][7:4], p[h+15]));
    if (ulen != n-h || {p[h+2], p[h+3]} != ROCE_UDP_PORT)
        fail($sformatf("node %0d: bad UDP header: length %0d, port %0d, sent %0d", i, ulen, {p[h+2], p[h+3]}, n));
    src = '0;
    dst = '0;
    if (v6) begin
        v6_pkts++;
        if (p[0] != 8'h60 && p[h+8] != 8'h81 || {p[4], p[5]} != 16'(n-40) || p[6] != 8'd17 || p[7] < 8'd2 || {p[1][3:0], p[2], p[3]} != 0
                || {p[46], p[47]} != 0)
            fail($sformatf("node %0d: bad IPv6 header: %h%h%h%h length %0d next %0d hops %0d UDP checksum %h", i, p[0], p[1], p[2], p[3],
                {p[4], p[5]}, p[6], p[7], {p[46], p[47]}));
        for (int k = 0; k < 16; k++) begin
            src = {src[119:0], p[8+k]};
            dst = {dst[119:0], p[24+k]};
        end
        if (src != n0.ip6(me) || dst != n0.ip6(other)) fail($sformatf("node %0d: bad IPv6 addresses %h -> %h", i, src, dst));
    end else begin
        if (p[0] != 8'h45 || p[9] != 8'd17 || {p[2], p[3]} != 16'(n))
            fail($sformatf("node %0d: bad header: %h, IP length %0d, sent %0d", i, p[0], {p[2], p[3]}, n));
        if ({p[12], p[13], p[14], p[15]} != me || {p[16], p[17], p[18], p[19]} != other)
            fail($sformatf("node %0d: bad IP addresses %h -> %h", i, {p[12], p[13], p[14], p[15]}, {p[16], p[17], p[18], p[19]}));
    end
    crc = 32'hFFFFFFFF;
    for (int k = -8; k < n-4; k++) begin
        logic [7:0] b;
        // masked: TOS, TTL, IP and UDP checksums, or traffic class, flow label, hop limit
        // and UDP checksum; BTH resv8a
        b = k < 0 ? 8'hFF : p[k];
        if (k == h+6 || k == h+7 || k == h+12) b = 8'hFF;
        if (v6) begin
            if (k == 0) b = 8'h6F;
            if (k inside {1, 2, 3, 7}) b = 8'hFF;
        end else if (k inside {1, 8, 10, 11}) b = 8'hFF;
        crc = (crc >> 8) ^ crc_table[8'(crc) ^ b];
    end
    if (i == 0 && p[h+8] inside {8'h03, 8'h05, 8'h09}) wire_imm = {p[h+20], p[h+21], p[h+22], p[h+23]};
    if (i == 0 && p[h+8] == 8'h0B) wire_imm = {p[h+36], p[h+37], p[h+38], p[h+39]};
    if (n == h + 24) zero_pkts++;
    if (p[h+8] == 8'h81) cnps++;
    crc = ~crc;
    got = {p[n-1], p[n-2], p[n-3], p[n-4]};
    if (crc != got) fail($sformatf("node %0d: ICRC %h, expected %h", i, got, crc));
endfunction

function automatic byte unsigned pat(input int seed, input int k);
    return 8'((k * 7 + (k >> 8) * 13 + seed * 31) & 255);
endfunction

// WRITE or READ started by node 0; checks data, the bytes around it and the completion
task automatic xfer(input string name, input bit is_read, input logic [15:0] qpn, input int len,
        input int src_off = 0, input int dst_off = 0, input int timeout_us = 50);
    static int seed = 1;
    longint unsigned s, d;
    cqe_t e;
    bit ok;
    int bad, e0;
    e0 = errors;
    seed++;
    s = 'h20000 + src_off;
    d = 'h80000 + dst_off;
    for (int k = 0; k < len; k++) if (is_read) n1.mem[s+k] = pat(seed, k); else n0.mem[s+k] = pat(seed, k);
    for (int k = -64; k < len+64; k++) if (is_read) n0.mem[d+k] = 8'hEE; else n1.mem[d+k] = 8'hEE;

    if (is_read) n0.post(SQ_OP_READ, qpn, d, s, len);
    else         n0.post(SQ_OP_WRITE, qpn, s, d, len);
    n0.poll_cq(e, ok, timeout_us);
    if (!ok) fail("no completion");
    else if (e.error || e.qpn != qpn) fail($sformatf("completion %h: qpn %0d error %b", e, e.qpn, e.error));

    // the ACK of a WRITE can arrive before the data is in the remote host memory
    if (!is_read) #4us;

    bad = 0;
    for (int k = -64; k < len+64; k++) begin
        byte unsigned want, got;
        want = k < 0 || k >= len ? 8'hEE : pat(seed, k);
        got = is_read ? n0.mem[d+k] : n1.mem[d+k];
        if (got != want) begin
            if (bad == 0) $display("  first difference at byte %0d: %h, expected %h", k, got, want);
            bad++;
        end
    end
    if (bad != 0) fail($sformatf("%0d bytes differ", bad));
    // one completion only
    n0.poll_cq(e, ok, 2);
    if (ok) fail("more than one completion");
    $display("%-4s %s, %0d bytes (%0t)", errors == e0 ? "ok" : "FAIL", name, len, $realtime);
endtask

task automatic fill(input longint unsigned s, input int len, input int seed);
    for (int k = 0; k < len; k++) n0.mem[s+k] = pat(seed, k);
endtask

task automatic clear(input longint unsigned d, input int len);
    for (int k = -64; k < len+64; k++) n1.mem[d+k] = 8'hEE;
endtask

// data as sent, and nothing written around it; len 0: nothing written at all
task automatic check_data(input longint unsigned d, input int len, input int seed, input int size);
    int bad;
    bad = 0;
    for (int k = -64; k < size+64; k++)
        if (n1.mem[d+k] != (k < 0 || k >= len ? 8'hEE : pat(seed, k))) bad++;
    if (bad != 0) fail($sformatf("%0d bytes differ at %h", bad, d));
endtask

// next completion of node 1: a received message
task automatic expect_recv(input logic [15:0] qpn, input int len, input bit error = 1'b0, input int timeout_us = 50);
    cqe_t e;
    bit ok;
    n1.poll_cq(e, ok, timeout_us);
    if (!ok) fail("nothing received");
    else if (!e.recv || e.qpn != qpn || e.len != len || e.error != error)
        fail($sformatf("receive completion %h: qpn %0d, %0d bytes, error %b", e, e.qpn, e.len, e.error));
endtask

task automatic expect_sent(input int timeout_us = 50);
    cqe_t e;
    bit ok;
    n0.poll_cq(e, ok, timeout_us);
    if (!ok || e.error || e.recv) fail("SEND did not complete");
endtask

task automatic expect_quiet();
    cqe_t e;
    bit ok;
    n0.poll_cq(e, ok, 2);
    if (ok) fail("sender: more than one completion");
    n1.poll_cq(e, ok, 2);
    if (ok) fail("receiver: more than one completion");
endtask

// one SEND into a posted buffer. The data is checked as soon as the receive
// completion is there.
task automatic send(input string name, input logic [15:0] qpn, input int len,
        input int src_off = 0, input int dst_off = 0, input int timeout_us = 50);
    static int seed = 40;
    int e0;
    e0 = errors;
    seed++;
    fill('h20000 + src_off, len, seed);
    clear('h80000 + dst_off, len);
    n1.post_recv(qpn, 'h80000 + dst_off, len);
    n0.post(SQ_OP_SEND, qpn, 'h20000 + src_off, 0, len);
    expect_recv(qpn, len, 1'b0, timeout_us);
    check_data('h80000 + dst_off, len, seed, len);
    expect_sent(timeout_us);
    expect_quiet();
    $display("%-4s %s, %0d bytes (%0t)", errors == e0 ? "ok" : "FAIL", name, len, $realtime);
endtask

task automatic expect_error(input string name, input logic [4:0] op, input int len);
    cqe_t e;
    bit ok;
    int e0;
    e0 = errors;
    n0.post(op, 1, 'h20000, 'h80000, len);
    n0.poll_cq(e, ok);
    if (!ok || !e.error) fail("request was not refused");
    $display("%-4s %s", errors == e0 ? "ok" : "FAIL", name);
endtask

// next completion of node 0; status 0: no error
task automatic expect_cq(input string what, input logic [15:0] qpn, input logic [7:0] status, input bit is_read = 1'b0,
        input int timeout_us = 500);
    cqe_t e;
    bit ok;
    n0.poll_cq(e, ok, timeout_us);
    if (!ok) fail({what, ": no completion"});
    else if (e.recv || e.qpn != qpn || e.error != (status != 0) || e.status != status
            || (is_read ? e.opcode < 5'h0D || e.opcode > 5'h10 : e.opcode != 5'h11))
        fail($sformatf("%s: completion %h: opcode %h qpn %0d error %b status %0d, expected status %0d", what, e[31:0], e.opcode,
            e.qpn, e.error, e.status, status));
endtask

task automatic expect_err_state(input logic [31:0] qps, input int failed);
    logic [31:0] v;
    int c;
    n0.rd(16'h0080, v);
    if (v != qps) fail($sformatf("QP_ERR %h, expected %h", v, qps));
    n0.rd(16'h0020, v);
    if (v[10] != (qps != 0)) fail("STATUS bit 10");
    n0.counter(23, c);
    if (c != failed) fail($sformatf("%0d failed QPs counted, expected %0d", c, failed));
endtask

// new connection on QP 1, then everything must work again
task automatic recover(input logic [23:0] psn);
    int c;
    n0.setup_qp(1, IP1, psn, psn + 24'h800);
    n1.setup_qp(1, IP0, psn + 24'h800, psn);
    repeat (300) @(posedge clk);
    n0.counter(23, c);
    expect_err_state(0, c);
    xfer("WRITE after a new QP setup", 0, 1, 20000);
    xfer("READ after a new QP setup", 1, 1, 20000);
    send("SEND after a new QP setup", 1, 9000);
    xfer("WRITE, more packets than the window", 0, 1, 100000);
    xfer("WRITE on the other QP", 0, 2, 5000);
endtask

// n READs of rlen bytes and n WRITEs of wlen bytes on QP 1, one after the other
task automatic mixed(input string name, input int rlen, input int wlen, input int n);
    static int seed = 120;
    int bad, e0;
    e0 = errors;
    seed++;
    for (int k = 0; k < n*rlen; k++) begin
        n1.mem['h20000+k] = pat(seed, k);
        n0.mem['h60000+k] = 8'hEE;
    end
    fill('h20000, n*wlen, seed+1);
    clear('h80000, n*wlen);
    for (int j = 0; j < n; j++) begin
        n0.post(SQ_OP_READ, 1, 'h60000 + j*rlen, 'h20000 + j*rlen, rlen);
        n0.post(SQ_OP_WRITE, 1, 'h20000 + j*wlen, 'h80000 + j*wlen, wlen);
    end
    for (int j = 0; j < n; j++) begin
        expect_cq("READ", 1, 0, 1, 1500);
        expect_cq("WRITE", 1, 0, 0, 1500);
    end
    expect_quiet();
    #4us;
    bad = 0;
    for (int k = 0; k < n*rlen; k++) if (n0.mem['h60000+k] != pat(seed, k)) bad++;
    if (bad != 0) fail($sformatf("READ: %0d bytes differ", bad));
    check_data('h80000, n*wlen, seed+1, n*wlen);
    $display("%-4s %s, %0d times (%0t)", errors == e0 ? "ok" : "FAIL", name, n, $realtime);
endtask

// WRITE or SEND with immediate; the receive completion comes after the data
task automatic imm(input string name, input bit is_send, input logic [15:0] qpn, input int len,
        input int src_off = 0, input int dst_off = 0, input int timeout_us = 50);
    static int seed = 10;
    logic [31:0] v;
    cqe_t e;
    bit ok;
    int e0;
    e0 = errors;
    seed++;
    v = $urandom;
    fill('h20000 + src_off, len, seed);
    clear('h80000 + dst_off, len);
    // the buffer of a WRITE stays empty
    clear('hC0000, 128);
    n1.post_recv(qpn, is_send ? 'h80000 + dst_off : 'hC0000, is_send ? len : 128);
    n0.post(is_send ? SQ_OP_SEND_IMM : SQ_OP_WRITE_IMM, qpn, 'h20000 + src_off, is_send ? 0 : 'h80000 + dst_off, len, 1, v);
    n1.poll_cq(e, ok, timeout_us);
    if (!ok) fail("nothing received");
    else if (!e.recv || e.error || e.qpn != qpn || e.len != len || e.imm != v
            || e.opcode != (len > PMTU_BYTES ? (is_send ? 5'h03 : 5'h09) : (is_send ? 5'h05 : 5'h0B)))
        fail($sformatf("receive completion %h: opcode %h, %0d bytes, immediate %h, expected %h", e, e.opcode, e.len, e.imm, v));
    if (wire_imm != v) fail($sformatf("immediate %h on the link, expected %h", wire_imm, v));
    check_data('h80000 + dst_off, len, seed, len);
    check_data('hC0000, 0, 0, 128);
    expect_sent(timeout_us);
    expect_quiet();
    $display("%-4s %s with immediate%s, %0d bytes (%0t)", errors == e0 ? "ok" : "FAIL", is_send ? "SEND" : "WRITE", name, len, $realtime);
endtask

// requests without data; the addresses must not be used
task automatic no_data(input string name, input int timeout_us = 50);
    int e0;
    e0 = errors;
    clear('h80000, 256);
    n0.post(SQ_OP_WRITE, 1, 0, 0, 0);
    expect_cq("WRITE", 1, 0, 0, timeout_us);
    n0.post(SQ_OP_READ, 1, 0, 0, 0);
    expect_cq("READ", 1, 0, 1, timeout_us);
    n1.post_recv(1, 'h80000, 256);
    n0.post(SQ_OP_SEND, 1, 0, 0, 0);
    expect_recv(1, 0, 0, timeout_us);
    expect_cq("SEND", 1, 0, 0, timeout_us);
    expect_quiet();
    check_data('h80000, 0, 0, 256);
    $display("%-4s WRITE, READ and SEND without data%s (%0t)", errors == e0 ? "ok" : "FAIL", name, $realtime);
endtask

// everything at once on both QPs, posted without waiting
task automatic medley(input string name, input int rounds, input int timeout_us = 100);
    static int seed = 160;
    logic [4:0] op;
    int len, e0, qp;
    int rd_len[14], wr_len[14];
    bit gets;
    e0 = errors;
    seed++;
    fill('h20000, 16*'h1800, seed);
    for (int r = 0; r < rounds; r++) begin
        // expected messages by QP; requests to complete: READs and others
        cqe_t want[48];
        cqe_t e, w;
        bit ok;
        int n_want[3], n_got[3], reads[3], others[3];
        for (int q = 0; q < 3; q++) begin
            n_want[q] = 0; n_got[q] = 0; reads[q] = 0; others[q] = 0;
        end
        clear('h80000, 16*'h1800);
        for (int b = 0; b < 16*'h1800; b++) n0.mem['h60000 + b] = 8'hEE;
        for (int j = 0; j < 14; j++) begin
            op = 5'($urandom_range(4));
            qp = 1 + $urandom_range(1);
            case ($urandom_range(4))
                0: len = 0;
                1: len = $urandom_range(80);
                2: len = 4096;
                3: len = 4090 + $urandom_range(20);
                default: len = $urandom_range('h1700);
            endcase
            rd_len[j] = op == SQ_OP_READ ? len : -1;
            wr_len[j] = len;
            gets = op inside {SQ_OP_SEND, SQ_OP_SEND_IMM, SQ_OP_WRITE_IMM};
            w = '0;
            w.len = len;
            w.imm = op inside {SQ_OP_SEND_IMM, SQ_OP_WRITE_IMM} ? $urandom : 0;
            w.opcode = op;
            // where the data must arrive, for the check
            if (gets) begin
                n1.post_recv(16'(qp), op == SQ_OP_WRITE_IMM ? 'hC0000 : 'h80000 + j*'h1800, 'h1800);
                want[qp*16 + n_want[qp]] = w;
                n_want[qp]++;
            end
            if (op == SQ_OP_READ) begin
                for (int b = 0; b < len; b++) n1.mem['h20000 + j*'h1800 + b] = n0.mem['h20000 + j*'h1800 + b];
                n0.post(op, 16'(qp), 'h60000 + j*'h1800, 'h20000 + j*'h1800, len);
                reads[qp]++;
            end else begin
                n0.post(op, 16'(qp), 'h20000 + j*'h1800, 'h80000 + j*'h1800, len, 1, w.imm);
                others[qp]++;
            end
        end
        // of one QP, messages arrive in order
        repeat (n_want[1] + n_want[2]) begin
            n1.poll_cq(e, ok, timeout_us);
            if (!ok || !e.recv || e.error || (e.qpn != 1 && e.qpn != 2) || n_got[e.qpn[1:0]] == n_want[e.qpn[1:0]]) fail("receive completion");
            else begin
                w = want[e.qpn*16 + n_got[e.qpn[1:0]]];
                n_got[e.qpn[1:0]]++;
                if (e.len != w.len || e.imm != w.imm || (w.opcode == SQ_OP_WRITE_IMM) != (e.opcode inside {5'h09, 5'h0B}))
                    fail($sformatf("opcode %h, %0d bytes, immediate %h; expected request %0d, %0d bytes, %h", e.opcode, e.len, e.imm,
                        w.opcode, w.len, w.imm));
            end
        end
        repeat (14) begin
            n0.poll_cq(e, ok, timeout_us);
            if (!ok || e.error || e.recv) fail("request did not complete");
            else if (e.opcode == 5'h11) others[e.qpn[1:0]]--;
            else reads[e.qpn[1:0]]--;
        end
        if (reads[1] != 0 || reads[2] != 0 || others[1] != 0 || others[2] != 0) fail("wrong completions");
        expect_quiet();
        // the ACK of a WRITE can come before the data is in the host memory
        #4us;
        for (int j = 0; j < 14; j++) begin
            int bad;
            bad = 0;
            for (int b = 0; b < 'h1800; b++) begin
                byte unsigned src;
                src = pat(seed, j*'h1800 + b);
                if (rd_len[j] >= 0) begin
                    if (n0.mem['h60000 + j*'h1800 + b] != (b < rd_len[j] ? src : 8'hEE)) bad++;
                end else if (n1.mem['h80000 + j*'h1800 + b] != (b < wr_len[j] ? src : 8'hEE)) bad++;
            end
            if (bad != 0) fail($sformatf("request %0d: %0d bytes differ", j, bad));
        end
    end
    $display("%-4s %s, %0d times 14 requests (%0t)", errors == e0 ? "ok" : "FAIL", name, rounds, $realtime);
endtask

// next entry of queue n of node 0: a finished WRITE
task automatic expect_host(input string what, input int n, input int qpn, input logic [7:0] status = 0, input int timeout_us = 50);
    cqe_t e;
    bit ok;
    n0.poll_host(n, e, ok, timeout_us);
    if (!ok) fail({what, ": no entry"});
    else if (e.recv || e.qpn != qpn || !e.last || e.error != (status != 0) || e.status != status)
        fail($sformatf("%s: entry %h: qpn %0d status %0d", what, e, e.qpn, e.status));
endtask

task automatic check_stat(input string what, input int n, input int done, input bit ovf, input bit armed, input bit en = 1'b1);
    logic [31:0] v;
    // software can see an entry before the DMA reports it: busy
    v = '1;
    while (v[29]) begin
        n0.rd(16'h0C10 + 16'(32*n), v);
    end
    if (v != {ovf, armed, 1'b0, en, 12'd0, 16'(done)}) fail($sformatf("%s: STATUS %h of queue %0d", what, v, n));
endtask

// all bytes around the ring still have this value
task automatic ring_guard(input longint unsigned base, input int bytes, input bit check);
    int bad;
    bad = 0;
    for (int k = -256; k < bytes+256; k++) if (k < 0 || k >= bytes) begin
        if (!check) n0.mem[base+k] = 8'hEE;
        else if (n0.mem[base+k] != 8'hEE) bad++;
    end
    if (bad != 0) fail($sformatf("%0d bytes around the queue changed", bad));
endtask

// STATUS of a work queue of node i, when it is not busy
task automatic check_wq(input string what, input int i, input int t, input int qpn, input int done, input bit err = 1'b0, input bit en = 1'b1);
    logic [31:0] v;
    v = '1;
    while (v[30]) begin
        if (i == 0) n0.wq_stat(t, qpn, v);
        else n1.wq_stat(t, qpn, v);
    end
    if (v != {err, 1'b0, en, 13'd0, 16'(done)}) fail($sformatf("%s: STATUS %h of queue %0d.%0d, expected %0d entries", what, v, t, qpn, done));
endtask

initial begin
    #20ms;
    $display("ERROR: bench timeout");
    $display("FAIL");
    $finish;
end

initial begin
    cqe_t e;
    bit ok;
    int c, c2, e0, p0, part;
    logic [31:0] v;
    show = $test$plusargs("show");
    stall = $test$plusargs("stall");
    if (!$value$plusargs("part=%d", part)) part = 0;
    if (!$value$plusargs("ip=%d", n0.ip_mode)) n0.ip_mode = 0;
    n1.ip_mode = n0.ip_mode;
    repeat (50) @(posedge clk);
    rst <= 1'b0;
    repeat (300) @(posedge clk);

    n0.rd(16'h0008, v);
    if (!v[8]) fail("the RoCE engine is missing");
    n0.set_ip(IP0);
    n1.set_ip(IP1);
    // QP 2 wraps around the largest PSN
    n0.setup_qp(1, IP1, 24'h001000, 24'h002000);
    n1.setup_qp(1, IP0, 24'h002000, 24'h001000);
    n0.setup_qp(2, IP1, 24'hFFFFFD, 24'hFFFFFE);
    n1.setup_qp(2, IP0, 24'hFFFFFE, 24'hFFFFFD);
    repeat (300) @(posedge clk);

    for (int r = 0; r < 2; r++) if (part == r) begin
        string op;
        op = r ? "READ" : "WRITE";
        xfer(op, r, 1, 64);
        xfer(op, r, 1, 4);
        xfer(op, r, 1, 1000);
        xfer(op, r, 1, 4096);
        xfer(op, r, 1, 4100);
        xfer(op, r, 1, 40000);
        xfer({op, ", unaligned"}, r, 1, 9000, 13, 7);
        xfer({op, ", odd length"}, r, 1, 61);
        xfer({op, ", odd length"}, r, 1, 4097);
        xfer({op, ", more packets than the window"}, r, 1, 100000);
        xfer({op, ", second QP, PSN wraps"}, r, 2, 20000);
    end

    if (part == 2) begin
    // several requests at once, on two QPs; only the last ones are signaled
    e0 = errors;
    for (int k = 0; k < 60000; k++) begin
        n0.mem['h20000+k] = pat(99, k);
        n1.mem['h80000+k] = 0;
    end
    for (int j = 0; j < 12; j++) n0.post(SQ_OP_WRITE, 16'(1 + j%2), 'h20000 + j*5000, 'h80000 + j*5000, 5000, j >= 10);
    c = 0;
    repeat (2) begin
        n0.poll_cq(e, ok);
        if (ok && !e.error) c++;
    end
    if (c != 2) fail($sformatf("%0d of 2 completions", c));
    #4us;
    c = 0;
    for (int k = 0; k < 60000; k++) if (n1.mem['h80000+k] != pat(99, k)) c++;
    if (c != 0) fail($sformatf("%0d bytes differ", c));
    $display("%-4s 12 WRITEs on two QPs", errors == e0 ? "ok" : "FAIL");

    // refused requests must not disturb the next one
    expect_error("unknown request is refused", 5'd5, 64);
    expect_error("unknown request without data is refused", 5'd31, 0);
    xfer("WRITE after refused requests", 0, 1, 5000);

    end

    if (part == 3) begin
    // lost and damaged packets
    p0 = pkts[0]; drop_at[0] = p0 + 1;
    xfer("WRITE, second packet lost", 0, 1, 20000, 0, 0, 3000);
    xfer("WRITE after errors", 0, 1, 20000);
    end

    if (part == 4) begin
    p0 = pkts[0]; drop_at[0] = p0;
    xfer("WRITE, only packet lost", 0, 1, 3000, 0, 0, 3000);
    xfer("WRITE after errors", 0, 1, 20000);
    end

    if (part == 5) begin
    p0 = pkts[1]; drop_at[1] = p0;
    xfer("WRITE, ACK lost", 0, 1, 3000, 0, 0, 3000);
    xfer("WRITE after errors", 0, 1, 20000);
    end

    if (part == 6) begin
    p0 = pkts[0]; bad_at[0] = p0 + 1;
    n1.counter(5, c);
    xfer("WRITE, second packet damaged", 0, 1, 20000, 0, 0, 3000);
    n1.counter(5, c2);
    if (c2 != c + 1) fail($sformatf("%0d ICRC errors counted, expected 1", c2 - c));
    p0 = pkts[1]; bad_at[1] = p0;
    xfer("WRITE, ACK damaged", 0, 1, 3000, 0, 0, 3000);
    end

    if (part == 7) begin
    p0 = pkts[0]; drop_at[0] = p0;
    xfer("READ, request lost", 1, 1, 6000, 0, 0, 3000);
    xfer("READ after errors", 1, 1, 20000);
    end

    if (part == 8) begin
    p0 = pkts[1]; drop_at[1] = p0 + 1;
    xfer("READ, second response lost", 1, 1, 12000, 0, 0, 3000);
    n0.counter(7, c);
    if (c == 0) fail("no retransmission counted");
    xfer("WRITE after errors", 0, 1, 20000);
    xfer("READ after errors", 1, 1, 20000);

    end

    if (part == 9) begin
    // memory regions
    n0.set_mr(0, 'h80000, 'h20000, 'h80000, 1, 0);
    n0.wr(16'h0048, 1);
    n1.set_mr(0, 'h20000, 'h20000, 'h20000, 0, 1);
    n1.set_mr(1, 'h80000, 'h8000, 'h80000, 1, 0);
    n1.wr(16'h0048, 1);
    xfer("WRITE into a memory region", 0, 1, 20000);
    xfer("READ from a memory region", 1, 1, 20000);
    e0 = errors;
    n1.counter(17, c);
    n1.mem['h90000] = 8'h5A;
    n0.post(SQ_OP_WRITE, 1, 'h20000, 'h90000, 64);
    n0.poll_cq(e, ok);
    repeat (500) @(posedge clk);
    n1.counter(17, c2);
    if (c2 != c + 1 || n1.mem['h90000] != 8'h5A) fail("WRITE outside of the regions was not blocked");
    $display("%-4s WRITE outside of the regions is blocked", errors == e0 ? "ok" : "FAIL");

    end

    if (part == 10) begin
    send("SEND", 1, 1);
    send("SEND", 1, 20);
    send("SEND", 1, 64);
    send("SEND", 1, 4096);
    send("SEND", 1, 4100);
    send("SEND, unaligned", 1, 9000, 13, 7);
    send("SEND, odd length", 1, 4097);
    send("SEND, more packets than the window", 1, 100000);
    send("SEND, second QP, PSN wraps", 2, 20000);
    xfer("WRITE after SEND", 0, 1, 5000);
    xfer("READ after SEND", 1, 1, 5000);
    // receive buffers have DMA addresses and need no memory region
    n1.wr(16'h0048, 1);
    send("SEND with memory regions on", 1, 5000);
    n1.counter(17, c);
    if (c != 0) fail("memory region violation");
    end

    if (part == 11) begin
    // several messages on two QPs, in larger buffers; used in the order posted
    e0 = errors;
    for (int j = 0; j < 12; j++) begin
        clear('h80000 + j*'h2000, 'h1800);
        n1.post_recv(16'(1 + j%2), 'h80000 + j*'h2000, 'h1800);
        fill('h20000 + j*'h2000, 500*(j+1), 60+j);
    end
    for (int j = 0; j < 12; j++) n0.post(SQ_OP_SEND, 16'(1 + j%2), 'h20000 + j*'h2000, 0, 500*(j+1));
    c = 1; c2 = 2;
    repeat (12) begin
        n1.poll_cq(e, ok);
        // the messages of one QP stay in order
        if (!ok || !e.recv || e.error) fail("nothing received");
        else if (e.qpn == 1 && e.len == 500*c) c += 2;
        else if (e.qpn == 2 && e.len == 500*c2) c2 += 2;
        else fail($sformatf("qpn %0d, %0d bytes", e.qpn, e.len));
    end
    for (int j = 0; j < 12; j++) check_data('h80000 + j*'h2000, 500*(j+1), 60+j, 'h1800);
    repeat (12) expect_sent();
    expect_quiet();
    $display("%-4s 12 SENDs on two QPs", errors == e0 ? "ok" : "FAIL");

    // longer than the buffer: an error, and nothing behind the buffer
    e0 = errors;
    clear('h80000, 9000);
    fill('h20000, 9000, 80);
    n1.post_recv(1, 'h80000, 5000);
    n0.post(SQ_OP_SEND, 1, 'h20000, 0, 9000);
    expect_recv(1, 9000, 1'b1);
    check_data('h80000, 4096, 80, 9000);
    expect_sent();
    n1.counter(22, c);
    if (c != 1) fail($sformatf("%0d length errors counted, expected 1", c));
    $display("%-4s SEND longer than the buffer", errors == e0 ? "ok" : "FAIL");
    send("SEND after a length error", 1, 5000);

    // a queue holds 16 buffers; QP 16 has none
    e0 = errors;
    for (int j = 0; j < 16; j++) n1.post_recv(1, 'h80000 + j*256, 128);
    n1.rd(16'h0020, v);
    if (v[9:8] != 0) fail("buffer refused too early");
    n1.post_recv(1, 'h90000, 128);
    repeat (10) @(posedge clk);
    n1.rd(16'h0020, v);
    if (v[9:8] != 2) fail("buffer 17 was not refused");
    n1.wr(16'h0024, 32'h200);
    n1.rd(16'h0020, v);
    if (v[9:8] != 0) fail("flag was not cleared");
    n1.post_recv(16, 'h90000, 128);
    repeat (10) @(posedge clk);
    n1.rd(16'h0020, v);
    if (v[9:8] != 2) fail("buffer for QP 16 was not refused");
    clear('h80000, 16*256);
    for (int j = 0; j < 16; j++) begin
        fill('h20000 + j*256, 100+j, 90+j);
        n0.post(SQ_OP_SEND, 1, 'h20000 + j*256, 0, 100+j);
    end
    for (int j = 0; j < 16; j++) expect_recv(1, 100+j);
    for (int j = 0; j < 16; j++) check_data('h80000 + j*256, 100+j, 90+j, 128);
    repeat (16) expect_sent();
    expect_quiet();
    $display("%-4s full receive queue", errors == e0 ? "ok" : "FAIL");

    // a new QP context empties the queue
    e0 = errors;
    n1.post_recv(1, 'h90000, 128);
    n0.setup_qp(1, IP1, 24'h005000, 24'h006000);
    n1.setup_qp(1, IP0, 24'h006000, 24'h005000);
    repeat (300) @(posedge clk);
    send("SEND after a new QP setup", 1, 5000);
    end

    if (part == 12) begin
    // buffer posted too late: the sender repeats the message
    e0 = errors;
    clear('h80000, 9000);
    fill('h20000, 9000, 81);
    n0.post(SQ_OP_SEND, 1, 'h20000, 0, 9000);
    n0.post(SQ_OP_WRITE, 1, 'h20000, 'h90000, 3000);
    // the other QP does not wait
    send("SEND on another QP meanwhile", 2, 5000, 'h4000, 'h4000);
    #20us;
    check_data('h80000, 0, 0, 9000);
    n1.counter(20, c);
    if (c == 0) fail("no SEND without a buffer counted");
    n1.post_recv(1, 'h80000, 9000);
    expect_recv(1, 9000, 1'b0, 3000);
    check_data('h80000, 9000, 81, 9000);
    expect_sent(3000);
    expect_sent(3000);
    expect_quiet();
    c = 0;
    for (int k = 0; k < 3000; k++) if (n1.mem['h90000+k] != pat(81, k)) c++;
    if (c != 0) fail($sformatf("WRITE behind it: %0d bytes differ", c));
    $display("%-4s SEND before its buffer was posted", errors == e0 ? "ok" : "FAIL");
    send("SEND afterwards", 1, 5000);
    end

    if (part == 13) begin
    // lost packets: every message must use one buffer
    p0 = pkts[0]; drop_at[0] = p0;
    send("SEND, first packet lost", 1, 9000, 0, 0, 3000);
    p0 = pkts[0]; drop_at[0] = p0 + 2;
    send("SEND, last packet lost", 1, 9000, 0, 0, 3000);
    send("SEND after errors", 1, 5000);
    end

    if (part == 14) begin
    p0 = pkts[1]; drop_at[1] = p0;
    send("SEND, ACK lost", 1, 3000, 0, 0, 3000);
    send("SEND after errors", 1, 9000);
    end

    if (part == 15) begin
    // SEND with invalidate: the core would stop at this opcode
    n1.counter(21, c);
    p0 = pkts[0]; op_at[0] = p0;
    send("SEND, unknown opcode at first", 1, 16, 0, 0, 3000);
    n1.counter(21, c2);
    if (c2 != c + 1) fail($sformatf("%0d unsupported packets counted, expected 1", c2 - c));
    xfer("WRITE after errors", 0, 1, 20000);
    end

    if (part == 16) begin
    // no answer on QP 1. Two attempts, about 20 us each.
    e0 = errors;
    n0.wr(16'h0058, {16'd20, 12'd20, 4'd2});
    n0.rd(16'h0058, v);
    if (v != {16'd20, 12'd20, 4'd2}) fail("RETRY_CFG");
    dead_qp[0] = 1;
    fill('h20000, 100000, 5);
    clear('h80000, 200000);
    n0.post(SQ_OP_WRITE, 1, 'h20000, 'h80000, 100, 0);
    n0.post(SQ_OP_WRITE, 1, 'h20000, 'h80000, 5000);
    n0.post(SQ_OP_READ,  1, 'h60000, 'h20000, 3000);
    n0.post(SQ_OP_WRITE, 1, 'h20000, 'h80000, 200);
    n0.post(SQ_OP_WRITE, 1, 'h20000, 'h80000, 100000);     // more than the window
    n0.post(SQ_OP_READ,  1, 'h60000, 'h20000, 40000);
    n0.post(SQ_OP_SEND,  1, 'h20000, 0, 9000, 0);
    n0.post(SQ_OP_SEND,  1, 'h20000, 0, 61);
    // behind them, on a QP that works
    n0.post(SQ_OP_WRITE, 2, 'h22000, 'hB0000, 5000);
    expect_cq("WRITE", 1, CQE_ST_RETRY);
    expect_cq("READ", 1, CQE_ST_FLUSH, 1);
    expect_cq("WRITE", 1, CQE_ST_FLUSH);
    expect_cq("long WRITE", 1, CQE_ST_FLUSH);
    expect_cq("READ", 1, CQE_ST_FLUSH, 1);
    expect_cq("SEND", 1, CQE_ST_FLUSH);
    expect_cq("WRITE on the other QP", 2, 0);
    #4us;
    c = 0;
    for (int k = 0; k < 5000; k++) if (n1.mem['hB0000+k] != pat(5, 'h2000 + k)) c++;
    if (c != 0) fail($sformatf("WRITE on the other QP: %0d bytes differ", c));
    expect_quiet();
    expect_err_state(32'h2, 1);
    n0.counter(7, c);
    if (c == 0) fail("no attempt to send again");
    $display("%-4s requests on a dead connection", errors == e0 ? "ok" : "FAIL");

    e0 = errors;
    for (int j = 0; j < 20; j++) n0.post(j%3 == 2 ? SQ_OP_READ : SQ_OP_WRITE, 1, 'h20000, 'h80000, 1 + j*1000);
    for (int j = 0; j < 20; j++) expect_cq("later request", 1, CQE_ST_FLUSH, j%3 == 2, 20);
    expect_quiet();
    #100us;
    expect_quiet();
    expect_err_state(32'h2, 1);
    $display("%-4s requests after the failure", errors == e0 ? "ok" : "FAIL");
    xfer("READ on the other QP", 1, 2, 9000);

    // the other side comes back, with old PSNs: nothing is accepted
    dead_qp[0] = 0;
    e0 = errors;
    clear('h80000, 100);
    n1.post(SQ_OP_READ, 1, 'h90000, 'h20000, 64, 0);
    #20us;
    n0.counter(4, c);
    n0.counter(4, c2);
    if (c != c2) fail("a failed QP answers");
    $display("%-4s packets for a failed QP are dropped", errors == e0 ? "ok" : "FAIL");
    recover(24'h030000);
    // a second failure
    e0 = errors;
    dead_qp[0] = 1;
    n0.post(SQ_OP_READ, 1, 'h60000, 'h20000, 3000);
    expect_cq("READ", 1, CQE_ST_RETRY, 1);
    dead_qp[0] = 0;
    expect_err_state(32'h2, 2);
    $display("%-4s second failure", errors == e0 ? "ok" : "FAIL");
    recover(24'hFFFFFE);
    end

    if (part == 17) begin
    // a lost ACK is made up for by the next one
    e0 = errors;
    n0.counter(7, c);
    p0 = pkts[1]; drop_at[1] = p0 + 1;
    for (int j = 0; j < 4; j++) n0.post(SQ_OP_WRITE, 1, 'h20000, 'h80000, 1000);
    for (int j = 0; j < 4; j++) expect_cq("WRITE", 1, 0, 0, 50);
    expect_quiet();
    n0.counter(7, c2);
    if (c2 != c) fail("sent again");
    $display("%-4s WRITEs with a lost ACK between others", errors == e0 ? "ok" : "FAIL");
    xfer("WRITE afterwards", 0, 1, 100000);
    xfer("READ afterwards", 1, 1, 20000);
    end

    if (part == 18) begin
    // answers later than the timeout: many packets and ACKs come twice
    n0.wr(16'h0058, {16'd4, 12'd1, 4'd15});
    fork
        forever begin
            hold[1] = 1; #7us;
            hold[1] = 0; #3us;
        end
    join_none
    for (int j = 0; j < 6; j++) begin
        xfer("WRITE, sent again too early", 0, 1, 100 + j*9000, 0, 0, 500);
        send("SEND, sent again too early", 1, 100 + j*5000, 0, 0, 500);
        xfer("READ, sent again too early", 1, 1, 100 + j*5000, 0, 0, 500);
    end
    disable fork;
    hold[1] = 0;
    // repeated READ data is still on its way
    do begin
        p0 = pkts[0] + pkts[1];
        #10us;
    end while (pkts[0] + pkts[1] != p0);
    n0.counter(7, c);
    if (c == 0) fail("nothing was sent again");
    n0.wr(16'h0058, {16'd40, 12'd40, 4'd5});
    xfer("WRITE afterwards", 0, 1, 100000);
    xfer("READ afterwards", 1, 1, 20000);
    expect_err_state(0, 0);
    end

    if (part == 19) begin
    // the other side refuses the second of three requests
    e0 = errors;
    p0 = pkts[1]; syn_at[1] = p0 + 1;
    for (int j = 0; j < 3; j++) n0.post(SQ_OP_WRITE, 1, 'h20000, 'h80000, 1000);
    expect_cq("first WRITE", 1, 0, 0, 50);
    expect_cq("refused WRITE", 1, CQE_ST_REMOTE, 0, 50);
    expect_cq("third WRITE", 1, CQE_ST_FLUSH, 0, 50);
    expect_quiet();
    expect_err_state(32'h2, 1);
    $display("%-4s request refused by the other side", errors == e0 ? "ok" : "FAIL");
    recover(24'h040000);
    end

    if (part == 20) begin
    // software stops a QP with requests in flight
    e0 = errors;
    dead_qp[0] = 1;
    for (int j = 0; j < 5; j++) n0.post(SQ_OP_WRITE, 1, 'h20000, 'h80000, 5000);
    #5us;
    n0.setup_qp(1, IP1, 0, 0, 32'd5);
    for (int j = 0; j < 3; j++) n0.post(SQ_OP_WRITE, 1, 'h20000, 'h80000, 5000);
    for (int j = 0; j < 8; j++) expect_cq("WRITE", 1, CQE_ST_FLUSH, 0, 20);
    expect_quiet();
    dead_qp[0] = 0;
    expect_err_state(32'h2, 0);
    $display("%-4s QP stopped by software", errors == e0 ? "ok" : "FAIL");
    recover(24'h050000);
    // or sets it up again right away
    e0 = errors;
    dead_qp[0] = 1;
    n0.post(SQ_OP_WRITE, 1, 'h20000, 'h80000, 5000);
    n0.post(SQ_OP_READ, 1, 'h60000, 'h20000, 5000);
    #5us;
    dead_qp[0] = 0;
    n0.setup_qp(1, IP1, 24'h060000, 24'h060800);
    expect_cq("WRITE", 1, CQE_ST_FLUSH, 0, 20);
    expect_cq("READ", 1, CQE_ST_FLUSH, 1, 20);
    expect_quiet();
    expect_err_state(0, 0);
    $display("%-4s new QP setup with requests in flight", errors == e0 ? "ok" : "FAIL");
    recover(24'h060000);
    end

    if (part == 21) begin
    // the connection fails in the middle of a READ response
    n0.wr(16'h0058, {16'd20, 12'd20, 4'd2});
    e0 = errors;
    p0 = pkts[1];
    n0.post(SQ_OP_READ, 1, 'h60000, 'h20000, 30000);
    n0.post(SQ_OP_READ, 1, 'h60000, 'h20000, 30000);
    n0.post(SQ_OP_WRITE, 1, 'h20000, 'h80000, 5000);
    while (pkts[1] < p0 + 3) @(posedge clk);
    dead_qp[1] = 1;
    expect_cq("READ", 1, CQE_ST_RETRY, 1);
    expect_cq("READ", 1, CQE_ST_FLUSH, 1);
    expect_cq("WRITE", 1, CQE_ST_FLUSH);
    expect_quiet();
    dead_qp[1] = 0;
    expect_err_state(32'h2, 1);
    $display("%-4s dead connection in the middle of a READ", errors == e0 ? "ok" : "FAIL");
    recover(24'h070000);
    end

    if (part == 22) begin
    // the answer to a READ is lost, but the WRITE behind it is acknowledged: the
    // READ is sent again at once, without waiting for the timeout
    e0 = errors;
    p0 = pkts[1]; drop_at[1] = p0;
    mixed("READ lost, WRITE behind it", 3000, 1000, 1);
    p0 = pkts[1]; drop_at[1] = p0 + 2;
    mixed("one packet of a READ lost, WRITE behind it", 20000, 1000, 1);
    p0 = pkts[1]; drop_at[1] = p0;
    mixed("first of several READs lost", 3000, 9000, 4);
    p0 = pkts[1]; drop_at[1] = p0 + 4;
    mixed("last packet of a READ lost", 20000, 20000, 3);
    p0 = pkts[0]; drop_at[0] = p0;
    mixed("READ request lost", 9000, 5000, 3);
    n0.counter(7, c);
    if (c == 0) fail("nothing was sent again");
    expect_err_state(0, 0);
    xfer("WRITE afterwards", 0, 1, 100000);
    xfer("READ afterwards", 1, 1, 20000);
    end

    if (part == 23) begin
    // a READ returns what the WRITE or SEND before it wrote, also when the host
    // memory is slow
    e0 = errors;
    for (int j = 0; j < 20; j++) begin
        n1.wr_delay = j < 8 ? 0 : 400;
        c = j % 4 == 0 ? 64 : j % 4 == 1 ? 5000 : 30000;
        fill('h20000, c, 200+j);
        for (int k = 0; k < c; k++) n0.mem['h60000+k] = 8'hEE;
        if (j % 4 == 3) begin
            n1.post_recv(1, 'h80000, c);
            n0.post(SQ_OP_SEND, 1, 'h20000, 0, c, 0);
        end else n0.post(SQ_OP_WRITE, 1, 'h20000, 'h80000, c, 0);
        n0.post(SQ_OP_READ, 1, 'h60000, 'h80000, c);
        expect_cq("READ", 1, 0, 1, 3000);
        if (j % 4 == 3) expect_recv(1, c);
        c2 = 0;
        for (int k = 0; k < c; k++) if (n0.mem['h60000+k] != pat(200+j, k)) c2++;
        if (c2 != 0) fail($sformatf("round %0d: %0d of %0d bytes are old", j, c2, c));
    end
    n1.wr_delay = 0;
    expect_quiet();
    $display("%-4s READ behind WRITE and SEND", errors == e0 ? "ok" : "FAIL");
    end

    if (part == 27) begin
    e0 = errors;
    // many small WRITEs wait for the host memory. How many of them the READ can
    // overtake depends on where they wait, so try different numbers.
    n1.wr_delay = 500;
    for (int w = 8; w < 20; w++) begin
        fill('h20000, w*64, 220+w);
        for (int k = 0; k < w*64; k++) n0.mem['h60000+k] = 8'hEE;
        for (int l = 0; l < w; l++) n0.post(SQ_OP_WRITE, 1, 'h20000 + l*64, 'h80000 + l*64, 64, 0);
        n0.post(SQ_OP_READ, 1, 'h60000, 'h80000, w*64);
        expect_cq("READ", 1, 0, 1, 3000);
        c2 = 0;
        for (int k = 0; k < w*64; k++) if (n0.mem['h60000+k] != pat(220+w, k)) c2++;
        if (c2 != 0) fail($sformatf("%0d small WRITEs: %0d bytes are old", w, c2));
    end
    n1.wr_delay = 0;
    expect_quiet();
    $display("%-4s READ behind many small WRITEs", errors == e0 ? "ok" : "FAIL");
    end

    if (part == 24) begin
    // READs and WRITEs mixed on one QP, nothing lost: nothing may be sent again
    for (int j = 0; j < 4; j++) begin
        mixed("long READ, short WRITE", 60000, 64, 1);
        mixed("READs and WRITEs", 20000, 9000, 4);
        mixed("short READs and WRITEs", 64, 64, 12);
    end
    if (!stall) begin
        n0.counter(7, c);
        if (c != 0) fail($sformatf("%0d packets sent again", c));
    end
    end

    if (part == 25) begin
    // node 1 writes to node 0 on the QP on which node 0 reads
    for (int r = 0; r < 6; r++) begin
        e0 = errors;
        for (int k = 0; k < 60000; k++) begin
            n1.mem['h20000+k] = pat(70+r, k);
            n1.mem['h40000+k] = pat(80+r, k);
            n0.mem['h60000+k] = 8'hEE;
            n0.mem['h90000+k] = 8'hEE;
        end
        fork
            n0.post(SQ_OP_READ, 1, 'h60000, 'h20000, 60000);
            begin #(r * 300ns); n1.post(SQ_OP_WRITE, 1, 'h40000, 'h90000, 60000); end
        join
        expect_cq("READ", 1, 0, 1, 3000);
        n1.poll_cq(e, ok, 3000);
        if (!ok || e.error) fail("WRITE of node 1 did not complete");
        #4us;
        c = 0; c2 = 0;
        for (int k = 0; k < 60000; k++) begin
            if (n0.mem['h60000+k] != pat(70+r, k)) c++;
            if (n0.mem['h90000+k] != pat(80+r, k)) c2++;
        end
        if (c + c2 != 0) fail($sformatf("%0d bytes of the READ and %0d of the WRITE differ", c, c2));
        $display("%-4s READ and WRITE in opposite directions", errors == e0 ? "ok" : "FAIL");
    end
    end

    if (part == 26) begin
    // READ data never arrives, but every WRITE is acknowledged: the QP must fail
    n0.wr(16'h0058, {16'd20, 12'd20, 4'd3});
    e0 = errors;
    drop_read[1] = 1;
    n0.post(SQ_OP_WRITE, 1, 'h20000, 'h80000, 1000);
    n0.post(SQ_OP_READ, 1, 'h60000, 'h20000, 3000);
    n0.post(SQ_OP_WRITE, 1, 'h20000, 'h80000, 1000);
    expect_cq("WRITE", 1, 0);
    expect_cq("READ", 1, CQE_ST_RETRY, 1);
    expect_cq("WRITE", 1, CQE_ST_FLUSH);
    expect_quiet();
    drop_read[1] = 0;
    expect_err_state(32'h2, 1);
    $display("%-4s READ data never arrives", errors == e0 ? "ok" : "FAIL");
    recover(24'h080000);
    end

    if (part == 28) begin
    no_data("");
    xfer("WRITE afterwards", 0, 1, 5000);
    // regions do not matter without data
    n0.wr(16'h0048, 1);
    n1.wr(16'h0048, 1);
    no_data(", memory regions on");
    n0.counter(16, c); n0.counter(17, c2); c += c2;
    n1.counter(16, c2); c += c2; n1.counter(17, c2); c += c2;
    if (c != 0) fail($sformatf("%0d memory region violations", c));
    n0.wr(16'h0048, 0);
    n1.wr(16'h0048, 0);
    // many in a row, more than the window
    e0 = errors;
    for (int j = 0; j < 40; j++) n0.post(j%2 ? SQ_OP_READ : SQ_OP_WRITE, 1, 0, 0, 0);
    for (int j = 0; j < 40; j++) expect_cq("request", 1, 0, j%2);
    expect_quiet();
    $display("%-4s 40 requests without data", errors == e0 ? "ok" : "FAIL");
    n0.counter(7, c);
    if (c != 0) fail($sformatf("%0d packets sent again", c));
    if (zero_pkts == 0) fail("no packet without data was sent");
    xfer("READ afterwards", 1, 1, 20000);
    end

    if (part == 29) begin
    for (int s = 0; s < 2; s++) begin
        imm("", s, 1, 64);
        imm("", s, 1, 0);
        imm("", s, 1, 1);
        // the end of the packet moves through the last beat
        for (int j = 0; j < 9; j++) imm("", s, 1, 4 + j*8);
        imm("", s, 1, 1000);
        imm("", s, 1, 4095);
        imm("", s, 1, 4096);
        imm("", s, 1, 4097);
        imm("", s, 1, 8192);
        imm(", unaligned", s, 1, 9000, 13, 7);
        imm(", more packets than the window", s, 1, 100000);
        imm(", second QP, PSN wraps", s, 2, 20000);
    end
    send("SEND afterwards", 1, 5000);
    xfer("WRITE afterwards", 0, 1, 5000);
    xfer("READ afterwards", 1, 1, 5000);
    n0.counter(7, c);
    if (c != 0) fail($sformatf("%0d packets sent again", c));
    end

    if (part == 30) begin
    // lost packets: the immediate data must come once, and with the right message
    // parts 3 to 8 lose packets with the default timeout; 40 us is enough here
    n0.wr(16'h0058, {16'd40, 12'd40, 4'd7});
    for (int s = 0; s < 2; s++) begin
        p0 = pkts[0]; drop_at[0] = p0;
        imm(", only packet lost", s, 1, 3000, 0, 0, 3000);
        p0 = pkts[0]; drop_at[0] = p0 + 2;
        imm(", last packet lost", s, 1, 9000, 0, 0, 3000);
        p0 = pkts[1]; drop_at[1] = p0;
        imm(", ACK lost", s, 1, 100, 0, 0, 3000);
        p0 = pkts[0]; drop_at[0] = p0;
        imm(", packet without data lost", s, 1, 0, 0, 0, 3000);
    end
    p0 = pkts[0]; drop_at[0] = p0;
    no_data(", WRITE lost", 3000);
    p0 = pkts[1]; drop_at[1] = p0 + 1;
    no_data(", READ response lost", 3000);
    p0 = pkts[0]; drop_at[0] = p0 + 2;
    no_data(", SEND lost", 3000);
    // packets with a length that does not fit the opcode would stop the core:
    // SEND_FIRST, SEND_LAST, WRITE_MIDDLE, WRITE_ONLY, WRITE_ONLY with immediate and
    // READ request, all with the BTH only
    for (int j = 0; j < 6; j++) begin
        e0 = errors;
        case (j)
            0: op_new = 8'h00;
            1: op_new = 8'h02;
            2: op_new = 8'h07;
            3: op_new = 8'h0A;
            4: op_new = 8'h0B;
            default: op_new = 8'h0C;
        endcase
        n1.counter(21, c);
        p0 = pkts[0]; op_at[0] = p0;
        n1.post_recv(1, 'h80000, 256);
        n0.post(SQ_OP_SEND, 1, 0, 0, 0);
        expect_recv(1, 0, 0, 3000);
        expect_sent(3000);
        n1.counter(21, c2);
        if (c2 != c + 1) fail($sformatf("%0d unsupported packets counted, expected 1", c2 - c));
        $display("%-4s opcode %h with a wrong length", errors == e0 ? "ok" : "FAIL", op_new);
    end
    // WRITE with immediate waits for a buffer like a SEND
    e0 = errors;
    n1.counter(20, c);
    fill('h20000, 9000, 33);
    clear('h80000, 9000);
    n0.post(SQ_OP_WRITE_IMM, 1, 'h20000, 'h80000, 9000, 1, 32'hCAFE0001);
    #10us;
    n1.counter(20, c2);
    if (c2 == c) fail("no WRITE without a buffer counted");
    n1.poll_cq(e, ok, 1);
    if (ok) fail("completion without a buffer");
    n1.post_recv(1, 0, 0);
    n1.poll_cq(e, ok, 3000);
    if (!ok || e.error || e.len != 9000 || e.imm != 32'hCAFE0001) fail($sformatf("receive completion %h", e));
    check_data('h80000, 9000, 33, 9000);
    expect_sent(3000);
    expect_quiet();
    $display("%-4s WRITE with immediate before its buffer was posted", errors == e0 ? "ok" : "FAIL");
    end

    if (part == 31) begin
    medley("all kinds of requests on two QPs", 12);
    if (!stall) begin
        n0.counter(7, c);
        if (c != 0) fail($sformatf("%0d packets sent again", c));
    end
    // parts 3 to 8 lose packets with the default timeout; 40 us is enough here
    n0.wr(16'h0058, {16'd40, 12'd40, 4'd7});
    for (int j = 0; j < 6; j++) begin
        p0 = pkts[0]; drop_at[0] = p0 + $urandom_range(12);
        p0 = pkts[1]; drop_at[1] = p0 + $urandom_range(12);
        medley("all kinds of requests, two packets lost", 1, 3000);
    end
    end

    if (part == 32) begin
    // reset with many requests waiting for an answer. Nothing of them may come back.
    // The host memory model of the bench has no reset, so it must be idle.
    for (int j = 0; j < 3; j++) begin
        mixed("before the reset", 3000, 9000, 6);
        dead_qp[0] = 1;
        for (int k = 0; k < 10; k++) n0.post(k%2 ? SQ_OP_READ : SQ_OP_WRITE, 1, k%2 ? 'h60000 : 'h20000, k%2 ? 'h20000 : 'h80000, 6000);
        #(15us + j*700ns);
        rst <= 1'b1;
        repeat (50) @(posedge clk);
        rst <= 1'b0;
        dead_qp[0] = 0;
        // the free list of the core is filled again: one entry per cycle
        repeat (300) @(posedge clk);
        n0.set_ip(IP0);
        n1.set_ip(IP1);
        n0.wr(16'h0058, {16'd40, 12'd40, 4'd7});
        n0.setup_qp(1, IP1, 24'h100000 + j, 24'h200000);
        n1.setup_qp(1, IP0, 24'h200000, 24'h100000 + j);
        n0.setup_qp(2, IP1, 24'h300000, 24'h400000);
        n1.setup_qp(2, IP0, 24'h400000, 24'h300000);
        repeat (300) @(posedge clk);
        p0 = pkts[0]; drop_at[0] = p0;
        xfer("WRITE after a reset, first packet lost", 0, 1, 9000, 0, 0, 300);
        p0 = pkts[1]; drop_at[1] = p0 + 1;
        mixed("after a reset, READ data lost", 9000, 3000, 4);
        send("SEND after a reset", 1, 9000, 0, 0, 300);
        xfer("WRITE on the other QP", 0, 2, 9000);
        expect_quiet();
        expect_err_state(0, 0);
    end
    end

    if (part == 33) begin
    n0.rd(16'h000C, v);
    if (v[23:20] != 4) fail("CAPS2: number of completion queues");
    // the normal tests, with rings of 8 entries that wrap many times
    ring_guard('h8000, 128, 0);
    n0.cq_setup(1, 'h8000, 3);
    n1.cq_setup(2, 'h9000, 3);
    n1.cq_setup(3, 'hA000, 3);
    for (int q = 1; q < 3; q++) begin n0.cq_map(q, 1, 1); n1.cq_map(q, 3, 2); end
    n0.poll_n = 1;
    n1.poll_n = 2;
    xfer("WRITE", 0, 1, 5000);
    xfer("READ", 1, 1, 20000, 13, 7);
    send("SEND", 1, 9000);
    imm("", 0, 1, 5000);
    imm("", 1, 2, 100);
    no_data("");
    xfer("WRITE, more packets than the window", 0, 1, 100000);
    expect_error("unknown request is refused", 5'd5, 64);
    mixed("READs and WRITEs", 3000, 1000, 3);
    ring_guard('h8000, 128, 1);
    // 14 requests before the first entry is read
    n0.cq_setup(1, 'h8000, 4);
    n1.cq_setup(2, 'h9000, 4);
    medley("all kinds of requests on two QPs", 3);
    n0.rd(16'h0300, v);
    if (v != 0) fail("entry in the register queue");
    n1.rd(16'h0300, v);
    if (v != 0) fail("entry in the register queue");
    // an entry comes after its data, also when the host memory is slow
    n1.wr_delay = 400;
    n0.wr_delay = 400;
    for (int j = 0; j < 4; j++) begin
        send("SEND, slow host memory", 1, 100 + j*4000, 0, 0, 200);
        xfer("READ, slow host memory", 1, 1, 100 + j*4000, 0, 0, 200);
    end
    n0.counter(24, c); n1.counter(24, c2);
    if (c + c2 != 0) fail("entries lost");
    n0.counter(9, c); n0.counter(10, c2);
    if (c + c2 != 0) fail("DMA error");
    end

    if (part == 34) begin
    // interrupts
    e0 = errors;
    n0.cq_setup(1, 'h8000, 4, 7);
    n0.cq_setup(15, 'h9000, 4, 30);
    n0.cq_map(1, 1, 1);
    n0.cq_map(2, 15, 15);
    n0.post(SQ_OP_WRITE, 1, 'h20000, 'h80000, 64);
    expect_host("not armed", 1, 1);
    #2us;
    if (n0.irqs.sum() != 0) fail("interrupt of a queue that is not armed");
    check_stat("one entry", 1, 1, 0, 0);
    // armed, nothing new; then several entries: one interrupt
    n0.cq_db(1, 1);
    #2us;
    if (n0.irqs.sum() != 0) fail("interrupt without an entry");
    check_stat("armed", 1, 1, 0, 1);
    for (int j = 0; j < 5; j++) n0.post(SQ_OP_WRITE, 1, 'h20000, 'h80000, 64);
    wait (n0.irqs[7] != 0);
    // the entry is in host memory at that time
    if (!(n0.mem32('h8000 + 16 + 12) >> 31)) fail("interrupt before the entry");
    for (int j = 0; j < 5; j++) expect_host("armed", 1, 1);
    #2us;
    if (n0.irqs[7] != 1 || n0.irqs.sum() != 1) fail($sformatf("%0d interrupts, expected 1", n0.irqs[7]));
    // entries that came before the queue was armed
    n0.hcq_cons[1] = 4;
    n0.cq_db(1, 1);
    #2us;
    if (n0.irqs[7] != 2) fail("no interrupt for entries that were not read");
    n0.hcq_cons[1] = 6;
    // both queues at the same time, each with its own number
    n0.cq_db(1, 1);
    n0.cq_db(15, 1);
    for (int j = 0; j < 4; j++) n0.post(SQ_OP_WRITE, 16'(1 + j%2), 'h20000, 'h80000, 64);
    for (int j = 0; j < 2; j++) begin expect_host("queue 1", 1, 1); expect_host("queue 15", 15, 2); end
    #2us;
    if (n0.irqs[7] != 3 || n0.irqs[30] != 1 || n0.irqs.sum() != 4) fail("interrupts of two queues");
    check_stat("queue 15", 15, 2, 0, 0);
    $display("%-4s interrupts", errors == e0 ? "ok" : "FAIL");
    end

    if (part == 35) begin
    // full queue: 4 entries fit
    e0 = errors;
    n0.wr(16'h0058, {16'd20, 12'd20, 4'd2});
    ring_guard('h8000, 64, 0);
    n0.cq_setup(1, 'h8000, 2, 7);
    n0.cq_setup(2, 'h9000, 4, 8);
    n0.cq_map(1, 1, 1);
    n0.cq_map(2, 2, 2);
    for (int j = 0; j < 7; j++) n0.post(SQ_OP_WRITE, 1, 'h20000, 'h80000, 64);
    for (int j = 0; j < 7; j++) n0.post(SQ_OP_WRITE, 2, 'h20000, 'h80000, 64);
    for (int j = 0; j < 7; j++) expect_host("other queue", 2, 2);
    check_stat("full queue", 1, 4, 1, 0);
    n0.counter(24, c);
    if (c != 3) fail($sformatf("%0d entries lost, expected 3", c));
    for (int j = 0; j < 4; j++) expect_host("full queue", 1, 1);
    // reading does not help: an entry is missing
    n0.cq_db(1);
    n0.post(SQ_OP_WRITE, 1, 'h20000, 'h80000, 64);
    #5us;
    check_stat("after an overflow", 1, 4, 1, 0);
    // not enabled
    n0.wr(16'h0C28, 0);
    check_stat("stopped", 1, 0, 0, 0, 0);
    n0.post(SQ_OP_WRITE, 1, 'h20000, 'h80000, 64);
    #5us;
    check_stat("not enabled", 1, 0, 1, 0, 0);
    n0.counter(24, c);
    if (c != 5) fail($sformatf("%0d entries lost, expected 5", c));
    ring_guard('h8000, 64, 1);
    $display("%-4s full queue", errors == e0 ? "ok" : "FAIL");
    // set up again; exactly full is no overflow
    e0 = errors;
    n0.cq_setup(1, 'h8000, 2, 7);
    for (int k = 0; k < 20; k++) begin
        for (int j = 0; j < 4; j++) n0.post(SQ_OP_WRITE, 1, 'h20000, 'h80000, 64);
        for (int j = 0; j < 4; j++) expect_host("set up again", 1, 1);
        n0.cq_db(1);
    end
    check_stat("set up again", 1, 80, 0, 0);
    ring_guard('h8000, 64, 1);
    $display("%-4s queue set up again, always full", errors == e0 ? "ok" : "FAIL");
    // errors arrive in the same queue
    e0 = errors;
    dead_qp[0] = 1;
    for (int j = 0; j < 4; j++) n0.post(SQ_OP_WRITE, 1, 'h20000, 'h80000, 5000);
    expect_host("dead connection", 1, 1, CQE_ST_RETRY, 500);
    for (int j = 0; j < 3; j++) expect_host("dead connection", 1, 1, CQE_ST_FLUSH, 500);
    dead_qp[0] = 0;
    $display("%-4s errors", errors == e0 ? "ok" : "FAIL");
    // a reset puts every QP back to the register queue
    e0 = errors;
    #15us;
    rst <= 1'b1;
    repeat (50) @(posedge clk);
    rst <= 1'b0;
    repeat (3000) @(posedge clk);
    n0.set_ip(IP0);
    n1.set_ip(IP1);
    n0.setup_qp(1, IP1, 24'h100000, 24'h200000);
    n1.setup_qp(1, IP0, 24'h200000, 24'h100000);
    repeat (300) @(posedge clk);
    check_stat("after a reset", 1, 0, 0, 0, 0);
    xfer("WRITE after a reset", 0, 1, 5000);
    end

    if (part == 36) begin
    // lost packets, retransmission and random requests with queues in host memory
    n0.wr(16'h0058, {16'd40, 12'd40, 4'd7});
    n0.cq_setup(4, 'h8000, 6);
    n1.cq_setup(5, 'h9000, 6);
    for (int q = 1; q < 3; q++) begin n0.cq_map(q, 4, 4); n1.cq_map(q, 5, 5); end
    n0.poll_n = 4;
    n1.poll_n = 5;
    n0.wr_delay = 60;
    n1.wr_delay = 60;
    medley("random requests", 4, 300);
    for (int j = 0; j < 3; j++) begin
        p0 = pkts[0]; drop_at[0] = p0 + $urandom_range(12);
        p0 = pkts[1]; drop_at[1] = p0 + $urandom_range(12);
        medley("random requests, two packets lost", 1, 3000);
    end
    p0 = pkts[1]; drop_at[1] = p0 + 2;
    mixed("READ data lost", 20000, 9000, 3);
    n0.counter(24, c); n1.counter(24, c2);
    if (c + c2 != 0) fail("entries lost");
    end

    if (part == 37) begin
    n0.rd(16'h000C, v);
    if (v[27:24] != 4) fail("CAPS2: number of work queues");
    // the normal tests with everything in host memory, in small rings that wrap
    for (int q = 1; q < 3; q++) begin
        n0.wq_setup(0, q, 'h4000 + q*'h200, 1 + q);
        n1.wq_setup(1, q, 'h4000 + q*'h200, 3);
        n0.cq_map(q, 1, 1);
        n1.cq_map(q, 2, 2);
    end
    n0.cq_setup(1, 'h8000, 4);
    n1.cq_setup(2, 'h9000, 4);
    n0.poll_n = 1;
    n1.poll_n = 2;
    xfer("WRITE", 0, 1, 5000);
    xfer("READ", 1, 1, 20000, 13, 7);
    send("SEND", 1, 9000);
    send("SEND, second QP", 2, 20000);
    imm("", 0, 1, 5000);
    imm("", 1, 2, 100);
    no_data("");
    xfer("WRITE, more packets than the window", 0, 1, 100000);
    expect_error("unknown request is refused", 5'd5, 64);
    mixed("READs and WRITEs", 3000, 1000, 3);
    medley("all kinds of requests on two QPs", 3);
    n1.rd(16'h0020, v);
    if (v[9:8] != 0) fail("receive buffer refused");
    if (n0.wq_reads == 0 || n1.wq_reads == 0) fail("nothing read from the queues");
    end

    if (part == 38) begin
    // 40 receive buffers with one doorbell, the card holds 16; 40 SENDs in a ring of 32
    e0 = errors;
    n1.wq_setup(1, 1, 'h4000, 6);
    n0.wq_setup(0, 1, 'h5000, 5);
    clear('h80000, 40*256);
    for (int j = 0; j < 40; j++) begin
        fill('h20000 + j*256, 100+j, 90+j);
        n1.wq_put(1, 1, n1.rq_entry('h80000 + j*256, 128+16));
    end
    n1.wq_db(1, 1);
    #3us;
    n1.wq_stat(1, 1, v);
    if (v[15:0] < 13 || v[15:0] > 16) fail($sformatf("%0d buffers on the card", v[15:0]));
    for (int j = 0; j < 40; j++) begin
        if (j == 32) n0.wq_db(0, 1);
        n0.wq_put(0, 1, n0.sq_entry(SQ_OP_SEND, 'h20000 + j*256, 0, 100+j));
        if (j == 30) n0.wq_db(0, 1);
        if (j == 31) n0.wq_db(0, 1);
    end
    n0.wq_db(0, 1);
    for (int j = 0; j < 40; j++) expect_recv(1, 100+j);
    for (int j = 0; j < 40; j++) check_data('h80000 + j*256, 100+j, 90+j, 144);
    repeat (40) expect_sent();
    expect_quiet();
    check_wq("receive buffers", 1, 1, 1, 40);
    check_wq("requests", 0, 0, 1, 40);
    n1.rd(16'h0020, v);
    if (v[9:8] != 0) fail("receive buffer refused");
    n1.counter(20, c);
    if (c != 0) fail("SEND dropped");
    // several entries at once, and never more than fit in a slot
    if (n0.wq_max != 128 || n1.wq_max != 64) fail($sformatf("reads of up to %0d and %0d bytes", n0.wq_max, n1.wq_max));
    $display("%-4s 40 SENDs, 40 buffers", errors == e0 ? "ok" : "FAIL");

    // requests of one QP in host memory, of the other through the registers
    e0 = errors;
    for (int j = 0; j < 12; j++) begin
        n0.wq_put(0, 1, n0.sq_entry(SQ_OP_WRITE, 'h20000, 'h80000, 3000));
        if (j % 4 == 3) n0.wq_db(0, 1);
        n0.post(SQ_OP_WRITE, 2, 'h20000, 'h90000, 200);
    end
    c = 0; c2 = 0;
    repeat (24) begin
        n0.poll_cq(e, ok);
        if (!ok || e.error || e.recv) fail("request did not complete");
        else if (e.qpn == 1) c++;
        else c2++;
    end
    if (c != 12 || c2 != 12) fail($sformatf("%0d and %0d completions", c, c2));
    $display("%-4s one QP in host memory, one in registers", errors == e0 ? "ok" : "FAIL");
    end

    if (part == 39) begin
    // errors stop only their queue
    e0 = errors;
    n0.wq_setup(0, 1, 'h4000, 3);
    n0.wq_setup(0, 2, 'h5000, 3);
    // the second read fails: 4 requests of this queue, 6 of the other
    n0.rd_err_addr = 'h4000 + 4*32;
    for (int j = 0; j < 7; j++) n0.wq_put(0, 1, n0.sq_entry(SQ_OP_WRITE, 'h20000, 'h80000, 64));
    for (int j = 0; j < 6; j++) n0.wq_put(0, 2, n0.sq_entry(SQ_OP_WRITE, 'h20000, 'h80000, 64));
    n0.wq_db(0, 1);
    n0.wq_db(0, 2);
    c = 0; c2 = 0;
    repeat (10) begin
        n0.poll_cq(e, ok);
        if (!ok || e.error) fail("request did not complete");
        else if (e.qpn == 1) c++;
        else c2++;
    end
    if (c != 4 || c2 != 6) fail($sformatf("%0d and %0d completions, expected 4 and 6", c, c2));
    expect_quiet();
    check_wq("read error", 0, 0, 1, 4, 1);
    check_wq("other queue", 0, 0, 2, 6);
    n0.counter(25, c);
    if (c != 1) fail($sformatf("%0d errors counted, expected 1", c));
    // a stopped queue takes nothing
    n0.wq_db(0, 1);
    #5us;
    expect_quiet();
    check_wq("stopped by an error", 0, 0, 1, 4, 1);
    n0.rd_err_addr = 0;
    n0.wq_stop(0, 1);
    n0.wq_setup(0, 1, 'h4000, 3);
    xfer("WRITE after a read error", 0, 1, 5000);
    // doorbell ahead of the ring
    n0.wq_prod[1] = 10;
    n0.wq_db(0, 1);
    #5us;
    expect_quiet();
    check_wq("wrong doorbell", 0, 0, 1, 1, 1);
    n0.wq_stop(0, 1);
    n0.wq_setup(0, 1, 'h4000, 3);
    xfer("WRITE after a wrong doorbell", 0, 1, 5000);
    xfer("WRITE on the other QP", 0, 2, 5000);
    // no doorbell before the setup, none after the stop
    n0.wq_stop(0, 2);
    n0.wq_prod[2] = 3;
    n0.wq_db(0, 2);
    #5us;
    expect_quiet();
    check_wq("not enabled", 0, 0, 2, 0, 0, 0);
    n0.counter(25, c);
    if (c != 2) fail($sformatf("%0d errors counted, expected 2", c));
    $display("%-4s errors stop only their queue", errors == e0 ? "ok" : "FAIL");

    // stopped with entries on their way: whole requests or nothing
    e0 = errors;
    for (int k = 0; k < 12; k++) begin
        n0.wq_setup(0, 1, 'h4000, 3);
        for (int j = 0; j < 8; j++) n0.wq_put(0, 1, n0.sq_entry(SQ_OP_WRITE, 'h20000, 'h80000, 64));
        n0.wq_db(0, 1);
        repeat (k*12) @(posedge clk);
        n0.wq_stop(0, 1);
        c = 0;
        ok = 1;
        while (ok) begin
            n0.poll_cq(e, ok, 6);
            if (ok) c++;
            if (ok && (e.error || e.qpn != 1)) fail("completion of a stopped queue");
        end
        if (c > 8) fail("more completions than requests");
    end
    n0.wq_setup(0, 1, 'h4000, 3);
    xfer("WRITE after the queue was stopped", 0, 1, 5000);
    $display("%-4s stopped at different times", errors == e0 ? "ok" : "FAIL");
    end

    if (part == 40) begin
    // the longest way around: all in host memory, slow, with lost packets
    n0.wr(16'h0058, {16'd40, 12'd40, 4'd7});
    for (int q = 1; q < 3; q++) begin
        n0.wq_setup(0, q, 'h4000 + q*'h400, 4);
        n1.wq_setup(1, q, 'h4000 + q*'h400, 4);
        n0.cq_map(q, 4, 4);
        n1.cq_map(q, 5, 5);
    end
    n0.cq_setup(4, 'h8000, 6);
    n1.cq_setup(5, 'h9000, 6);
    n0.poll_n = 4;
    n1.poll_n = 5;
    n0.wr_delay = 60;
    n1.wr_delay = 60;
    medley("random requests", 4, 300);
    for (int j = 0; j < 3; j++) begin
        p0 = pkts[0]; drop_at[0] = p0 + $urandom_range(12);
        p0 = pkts[1]; drop_at[1] = p0 + $urandom_range(12);
        medley("random requests, two packets lost", 1, 3000);
    end
    end

    if (part == 41) begin
    // Requests wait for receive buffers on both sides. The buffers must get past them.
    e0 = errors;
    n0.wr(16'h0058, {16'd40, 12'd40, 4'd15});
    n1.wr(16'h0058, {16'd40, 12'd40, 4'd15});
    n0.wq_setup(0, 1, 'h4000, 5); n0.wq_setup(1, 1, 'h5000, 5);
    n1.wq_setup(0, 1, 'h4000, 5); n1.wq_setup(1, 1, 'h5000, 5);
    for (int j = 0; j < 30; j++) begin
        n0.wq_put(0, 1, n0.sq_entry(SQ_OP_SEND, 'h20000, 0, 4096, 0));
        n1.wq_put(0, 1, n1.sq_entry(SQ_OP_SEND, 'h20000, 0, 4096, 0));
    end
    n0.wq_db(0, 1);
    n1.wq_db(0, 1);
    #30us;
    for (int j = 0; j < 30; j++) begin
        n0.wq_put(1, 1, n0.rq_entry('h80000, 4096));
        n1.wq_put(1, 1, n1.rq_entry('h80000, 4096));
    end
    n0.wq_db(1, 1);
    n1.wq_db(1, 1);
    repeat (30) begin
        expect_recv(1, 4096, 1'b0, 500);
        n0.poll_cq(e, ok, 500);
        if (!ok || !e.recv || e.error || e.len != 4096) fail("nothing received on the other side");
    end
    $display("%-4s SENDs in both directions, buffers later", errors == e0 ? "ok" : "FAIL");

    // new QP setup with a queue of receive buffers
    e0 = errors;
    #20us;
    for (int j = 0; j < 20; j++) n1.wq_put(1, 1, n1.rq_entry('hF0000, 16));
    n1.wq_db(1, 1);
    #3us;
    n1.wq_stop(1, 1);
    n0.wq_stop(0, 1);
    n0.setup_qp(1, IP1, 24'h500000, 24'h600000);
    n1.setup_qp(1, IP0, 24'h600000, 24'h500000);
    n1.wq_setup(1, 1, 'h5000, 5);
    n0.wq_setup(0, 1, 'h4000, 5);
    repeat (300) @(posedge clk);
    send("SEND after a new QP setup", 1, 5000);
    // reset
    #10us;
    rst <= 1'b1;
    repeat (50) @(posedge clk);
    rst <= 1'b0;
    repeat (3000) @(posedge clk);
    check_wq("after a reset", 1, 1, 1, 0, 0, 0);
    check_wq("after a reset", 0, 0, 1, 0, 0, 0);
    n0.wq_log2 = '{default: 0};
    n1.wq_log2 = '{default: 0};
    n0.set_ip(IP0);
    n1.set_ip(IP1);
    n0.setup_qp(1, IP1, 24'h100000, 24'h200000);
    n1.setup_qp(1, IP0, 24'h200000, 24'h100000);
    repeat (300) @(posedge clk);
    send("SEND after a reset", 1, 5000);
    n1.wq_setup(1, 1, 'h5000, 4);
    n0.wq_setup(0, 1, 'h4000, 4);
    send("SEND after a reset, from host memory", 1, 5000);
    end

    if (part == 42) begin
    // the end of the packet moves through all bytes of the last beat, in both directions
    for (int j = 1; j <= 70; j++) xfer("WRITE", 0, 1, 1 + j*2 - j%2);
    for (int j = 1; j <= 70; j++) xfer("READ", 1, 1, 1 + j*2 - j%2);
    for (int j = 0; j <= 34; j++) imm("", j%2, 1, 4*j);
    for (int j = 0; j <= 34; j++) send("SEND", 1, 4*j + 1);
    for (int j = 4028; j <= 4096; j += 4) xfer("WRITE", 0, 1, j);
    n0.counter(7, c);
    n1.counter(7, c2);
    if (c + c2 != 0) fail($sformatf("%0d packets sent again", c + c2));
    n0.counter(5, c);
    n1.counter(5, c2);
    if (c + c2 != 0) fail($sformatf("%0d ICRC errors", c + c2));
    end

    if (part == 43) begin
    // node 1 gets marked packets and answers with CNPs, on both QPs
    for (int q = 1; q <= 2; q++) begin
        int ce0, ce1, tx0, tx1, rx0, rx1;
        e0 = errors;
        n1.wr(16'h0600, 1);
        n1.wr(16'h0624, 1);
        n1.counter(11, ce0); n1.counter(12, tx0); n0.counter(13, rx0);
        c = cnps;
        mark_ce[0] = 1;
        xfer("WRITE, marked", 0, 16'(q), 40000);
        mark_ce[0] = 0;
        #5us;
        n1.counter(11, ce1); n1.counter(12, tx1); n0.counter(13, rx1);
        if (ce1 - ce0 != 10) fail($sformatf("%0d marks counted, expected 10", ce1 - ce0));
        if (tx1 == tx0 || tx1 - tx0 != cnps - c || rx1 - rx0 != tx1 - tx0)
            fail($sformatf("CNPs: %0d sent, %0d on the link, %0d received", tx1 - tx0, cnps - c, rx1 - rx0));
        xfer("WRITE, not marked", 0, 16'(q), 40000);
        #5us;
        if (cnps - c != tx1 - tx0) fail("CNP without a mark");
        $display("%-4s %0d CNPs on QP %0d", errors == e0 ? "ok" : "FAIL", tx1 - tx0, q);
    end
    end

    if ((v6_pkts != 0) != (n0.ip_mode != 0)) fail($sformatf("%0d IPv6 packets", v6_pkts));
    if (n0.bad_access + n1.bad_access != 0) fail("DMA outside of the memory");
    if (n0.null_access + n1.null_access != 0) fail("DMA to address 0");
    $display("%0d and %0d packets sent", pkts[0], pkts[1]);
    $display("%s", errors == 0 ? "PASS" : "FAIL");
    $finish;
end

endmodule
