// SPDX-License-Identifier: CERN-OHL-S-2.0
/*
 * Bench for telconic_tx_pacer: every packet must come out unchanged and in
 * order, a limited QP must send at its rate, others at full speed.
 */

`timescale 1ns / 1ps

module tb_telconic_tx_pacer;

import telconic_pkg::*;

logic clk = 1'b0, rst = 1'b1, tick = 1'b0;
always #2 clk = !clk;
always begin repeat (249) @(posedge clk); tick <= 1'b1; @(posedge clk); tick <= 1'b0; end

telconic_axis_if #(.DATA_W(512), .KEEP_EN(1), .LAST_EN(1), .USER_EN(1), .USER_W(1)) s(), m();

cc_cfg_t           cfg = '0;
cc_qp_t            tbl[16];
logic [RATE_W-1:0] rate[16];
logic              active[16];
wire               sent_valid, stall;
wire [3:0]         sent_idx;
wire [15:0]        sent_len;

telconic_tx_pacer dut (
    .clk(clk), .rst(rst), .s_axis(s), .m_axis(m), .tick_us(tick), .cfg(cfg), .qp_tbl(tbl),
    .rate(rate), .active(active), .sent_valid(sent_valid), .sent_idx(sent_idx), .sent_len(sent_len),
    .stat_stall(stall)
);

int  errors = 0;
bit  slow = 1'b0;               // the output stops at random
logic [577:0] exp_q[$];         // beats: data, keep, last, user
logic [19:0]  sent_q[$];        // index and length of data packets
longint out_bytes[16];
int  out_pkts = 0;

function automatic void fail(input string t);
    errors++;
    $display("ERROR at %0t: %s", $realtime, t);
endfunction

always @(posedge clk) begin
    m.tready <= !slow || $urandom_range(2) == 0;
    if (!rst && m.tvalid && m.tready) begin
        if (exp_q.size() == 0 || {m.tdata, m.tkeep, m.tlast, m.tuser} != exp_q.pop_front()) fail("wrong beat");
        if (m.tlast) out_pkts++;
    end
    if (!rst && sent_valid) begin
        if (sent_q.size() == 0 || {sent_idx, sent_len} != sent_q.pop_front()) fail("wrong sent report");
        out_bytes[sent_idx] += sent_len;
    end
end

task automatic send(input int qp, input int len, input bit ack = 1'b0);
    logic [511:0] d;
    int n;
    n = (len + 63) / 64;
    for (int b = 0; b < n; b++) begin
        for (int w = 0; w < 16; w++) d[w*32 +: 32] = $urandom;
        if (b == 0) begin
            d[0 +: 8] = 8'h45;
            d[16 +: 16] = {len[7:0], len[15:8]};
            d[16*8 +: 32] = {8'(qp), 8'h00, 8'h00, 8'h0A};
            d[28*8 +: 8] = ack ? 8'h11 : 8'h0A;
            d[33*8 +: 24] = {8'(qp), 8'h01, 8'h00};
        end
        s.tdata <= d;
        s.tkeep <= b == n-1 && len % 64 != 0 ? (64'd1 << (len % 64)) - 1 : '1;
        s.tlast <= b == n-1;
        s.tuser <= 1'(b);
        s.tvalid <= 1'b1;
        exp_q.push_back({d, b == n-1 && len % 64 != 0 ? 64'((64'd1 << (len % 64)) - 1) : 64'hFFFFFFFFFFFFFFFF, b == n-1, 1'(b)});
        if (b == 0 && !ack && qp < 16) sent_q.push_back({4'(qp), 16'(len)});
        do @(posedge clk); while (!s.tready);
        s.tvalid <= 1'b0;
    end
endtask

task automatic drain();
    int t;
    t = 0;
    while (exp_q.size() != 0 && t < 200000) begin @(posedge clk); t++; end
    repeat (20) @(posedge clk);
    if (exp_q.size() != 0 || sent_q.size() != 0) fail("packets missing");
endtask

// Mbit/s of 'us' microseconds of packets
task automatic measure(input string name, input int qp, input int len, input int us, input int lo, input int hi);
    realtime t0;
    longint b0;
    int mbps;
    // empty the bucket first (8 KB)
    for (int i = 0; i < 9000; i += len) send(qp, len);
    t0 = $realtime;
    b0 = out_bytes[qp];
    while ($realtime - t0 < us * 1us) send(qp, len);
    mbps = int'((out_bytes[qp] - b0) * 8.0e3 / (($realtime - t0) / 1ns));
    drain();
    if (mbps < lo || mbps > hi) fail($sformatf("%0d Mbit/s, expected %0d to %0d", mbps, lo, hi));
    $display("  %s, %0d bytes: %0d Mbit/s", name, len, mbps);
endtask

initial begin
    realtime t0;
    int p0;
    s.tvalid = 1'b0;
    s.tstrb = '1; s.tid = '0; s.tdest = '0; s.tuser = '0;
    for (int n = 0; n < 16; n++) begin
        tbl[n] = '0;
        tbl[n].valid = 1'b1;
        tbl[n].local_qpn = 16'(n);
        tbl[n].remote_qpn = 24'(256 + n);
        tbl[n].remote_ip = 128'h0A000000 + n;
        rate[n] = RATE_W'(1000);
        active[n] = 1'b0;
        out_bytes[n] = 0;
    end
    cfg.rp_en = 1'b1;
    cfg.burst = 32'd65536;
    repeat (20) @(posedge clk);
    rst <= 1'b0;
    repeat (600) @(posedge clk);

    measure("not limited", 1, 4156, 20, 60000, 130000);
    active[1] <= 1'b1; rate[1] <= RATE_W'(1000);
    measure("limited to 1000", 1, 1000, 600, 960, 1040);
    rate[1] <= RATE_W'(10000);
    measure("limited to 10000", 1, 4156, 200, 9700, 10300);
    active[2] <= 1'b1; rate[2] <= RATE_W'(200);
    measure("limited to 200", 2, 64, 1000, 190, 210);
    active[15] <= 1'b1; rate[15] <= RATE_W'(5000);
    measure("limited to 5000, last index", 15, 1500, 200, 4850, 5150);
    measure("not limited meanwhile", 3, 4156, 20, 60000, 130000);

    // ACKs and unknown QPs never wait, also with an empty bucket
    active[2] <= 1'b0; rate[2] <= RATE_W'(1);
    #3us active[2] <= 1'b1;
    @(posedge clk);
    p0 = out_pkts;
    for (int i = 0; i < 9; i++) send(2, 1000);
    t0 = $realtime;
    for (int i = 0; i < 50; i++) send(2, 64, 1'b1);
    for (int i = 0; i < 50; i++) send(20, 64);
    if ($realtime - t0 > 20us) fail("ACKs were delayed");
    drain();
    if (out_pkts - p0 != 109) fail("packets lost");

    // everything mixed, with a slow output
    slow = 1'b1;
    rate[2] <= RATE_W'(20000);
    rate[15] <= RATE_W'(20000);
    repeat (1500) send($urandom_range(20), $urandom_range(1200, 44), $urandom_range(3) == 0);
    drain();
    $display("%0d packets", out_pkts);
    $display("%s", errors == 0 ? "PASS" : "FAIL");
    $finish;
end

initial begin
    #10ms;
    $display("ERROR: bench timeout");
    $display("FAIL");
    $finish;
end

endmodule
