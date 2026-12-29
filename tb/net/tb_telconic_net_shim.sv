// SPDX-License-Identifier: CERN-OHL-S-2.0
/*
 * Network shim bench: IP packets of the RoCE engine go out through the MAC side
 * and come back in. Checks the Ethernet header, the neighbor table, VLAN and QoS,
 * and that the packet that comes back is the same. Frames that are not RoCEv2 for
 * this host must go to the NIC core unchanged. IPv4 and IPv6.
 */

`timescale 1ns / 1ps

module tb_telconic_net_shim;

import telconic_pkg::*;

localparam logic [31:0]  IP4 = 32'h0A000001;
localparam logic [127:0] IP6 = 128'h20010DB8_11223344_55667788_99AABBCC;
localparam logic [47:0]  MAC = 48'h02AABBCCDDEE;

logic clk = 1'b0, mac_clk = 1'b0;
logic rst = 1'b1;
always #2 clk = !clk;
always #1.24 mac_clk = !mac_clk;

telconic_axis_if #(.DATA_W(64), .ID_EN(1), .ID_W(8), .USER_EN(1), .USER_W(1)) mac_tx(), core_tx();
telconic_axis_if #(.DATA_W(64), .USER_EN(1), .USER_W(1)) mac_rx(), core_rx();
telconic_axis_if #(.DATA_W(96), .KEEP_EN(0), .KEEP_W(1), .ID_EN(1), .ID_W(8)) mac_cpl(), core_cpl();
telconic_axis_if #(.DATA_W(512), .USER_EN(1), .USER_W(1)) roce_rx(), roce_tx();

net_cfg_t cfg = '0;
neigh_t   neigh[8] = '{default: '0};
wire      miss;
int       misses = 0;
int       errors = 0;

telconic_net_shim
dut (
    .clk(clk), .rst(rst),
    .mac_rx_clk(mac_clk), .mac_rx_rst(rst), .s_mac_axis_rx(mac_rx),
    .mac_tx_clk(mac_clk), .mac_tx_rst(rst), .m_mac_axis_tx(mac_tx), .s_mac_axis_tx_cpl(mac_cpl),
    .m_core_axis_rx(core_rx), .s_core_axis_tx(core_tx), .m_core_axis_tx_cpl(core_cpl),
    .m_roce_axis_rx(roce_rx), .s_roce_axis_tx(roce_tx),
    .cfg(cfg), .neigh(neigh),
    .stat_rx_roce_pkt(), .stat_rx_roce_overflow(), .stat_rx_roce_bad_frame(), .stat_tx_roce_pkt(),
    .stat_tx_neigh_miss(miss), .m_mac_tx_pfc_req()
);

always @(posedge clk) if (!rst && miss) misses++;

assign core_tx.tvalid = 1'b0;
assign mac_cpl.tvalid = 1'b0;
assign core_cpl.tready = 1'b1;
assign core_rx.tready = 1'b1;

typedef byte unsigned pkt_t[$];

pkt_t frame;    // last frame sent to the MAC
pkt_t to_nic;   // last frame for the NIC core
pkt_t back;     // last packet for the RoCE engine
int   n_frame = 0, n_nic = 0, n_back = 0;

function automatic void fail(input string s);
    errors++;
    $display("ERROR at %0t: %s", $realtime, s);
endfunction

// collect the three outputs; the outputs with ready stop at random
pkt_t q_mac, q_nic, q_back;

always @(posedge mac_clk) begin
    mac_tx.tready <= $urandom_range(3) != 0;
    if (!rst && mac_tx.tvalid && mac_tx.tready) begin
        for (int b = 0; b < 8; b++) if (mac_tx.tkeep[b]) q_mac.push_back(mac_tx.tdata[b*8 +: 8]);
        if (mac_tx.tlast) begin
            frame = q_mac;
            q_mac.delete();
            n_frame++;
            if (!mac_tx.tid[7]) fail("frame of the engine without its mark");
        end
    end
    if (!rst && core_rx.tvalid) begin
        for (int b = 0; b < 8; b++) if (core_rx.tkeep[b]) q_nic.push_back(core_rx.tdata[b*8 +: 8]);
        if (core_rx.tlast) begin
            to_nic = q_nic;
            q_nic.delete();
            n_nic++;
        end
    end
end

always @(posedge clk) begin
    roce_rx.tready <= $urandom_range(3) != 0;
    if (!rst && roce_rx.tvalid && roce_rx.tready) begin
        for (int b = 0; b < 64; b++) if (roce_rx.tkeep[b]) q_back.push_back(roce_rx.tdata[b*8 +: 8]);
        if (roce_rx.tlast) begin
            back = q_back;
            q_back.delete();
            n_back++;
        end
    end
end

task automatic send_roce(input pkt_t p, input bit cnp);
    for (int o = 0; o < p.size(); o += 64) begin
        roce_tx.tdata <= '0;
        roce_tx.tkeep <= '0;
        for (int b = 0; b < 64 && o+b < p.size(); b++) begin
            roce_tx.tdata[b*8 +: 8] <= p[o+b];
            roce_tx.tkeep[b] <= 1'b1;
        end
        roce_tx.tlast <= o + 64 >= p.size();
        roce_tx.tuser <= cnp;
        roce_tx.tvalid <= 1'b1;
        do @(posedge clk); while (!roce_tx.tready);
    end
    roce_tx.tvalid <= 1'b0;
endtask

// the MAC makes short frames 60 bytes long
task automatic send_mac(input pkt_t f);
    while (f.size() < 60) f.push_back(8'h00);
    for (int o = 0; o < f.size(); o += 8) begin
        mac_rx.tdata <= '0;
        mac_rx.tkeep <= '0;
        for (int b = 0; b < 8 && o+b < f.size(); b++) begin
            mac_rx.tdata[b*8 +: 8] <= f[o+b];
            mac_rx.tkeep[b] <= 1'b1;
        end
        mac_rx.tlast <= o + 8 >= f.size();
        mac_rx.tuser <= '0;
        mac_rx.tvalid <= 1'b1;
        do @(posedge mac_clk); while (!mac_rx.tready);
    end
    mac_rx.tvalid <= 1'b0;
endtask

function automatic pkt_t packet(input bit v6, input logic [127:0] dst, input int payload);
    pkt_t p;
    int h, u;
    h = v6 ? 40 : 20;
    u = 8 + 12 + payload + 4;
    for (int k = 0; k < h + u; k++) p.push_back(8'($urandom));
    if (v6) begin
        p[0] = 8'h60; p[1] = 8'h20; p[4] = u >> 8; p[5] = u; p[6] = 17; p[7] = 64;
        for (int k = 0; k < 16; k++) p[24+k] = dst[(15-k)*8 +: 8];
    end else begin
        p[0] = 8'h45; p[1] = 8'h02; p[2] = (h+u) >> 8; p[3] = h+u; p[6] = 8'h40; p[7] = 0; p[8] = 64; p[9] = 17;
        for (int k = 0; k < 4; k++) p[16+k] = dst[(3-k)*8 +: 8];
    end
    p[h+2] = 8'h12; p[h+3] = 8'hB7; p[h+4] = u >> 8; p[h+5] = u;
    return p;
endfunction

// out and back; the destination is this host, with its own neighbor entry
task automatic loop(input bit v6, input int payload, input bit cnp = 1'b0);
    pkt_t p, w;
    int n0, n1, n2, h, sum;
    logic [7:0] tos;
    h = cfg.vlan_tx_en ? 18 : 14;
    p = packet(v6, v6 ? IP6 : 128'(IP4), payload);
    n0 = n_frame; n1 = n_back; n2 = n_nic;
    send_roce(p, cnp);
    for (int k = 0; k < 20000 && n_frame == n0; k++) @(posedge clk);
    if (n_frame != n0 + 1) begin
        fail("no frame");
        return;
    end
    // what may differ: QoS and the IPv4 checksum
    w = p;
    if (cfg.qos_en && !cnp) begin
        tos = {cfg.dscp, cfg.ecn};
        if (v6) begin
            w[0] = {4'd6, tos[7:4]};
            w[1] = {tos[3:0], w[1][3:0]};
        end else w[1] = tos;
    end
    if (!v6) begin
        w[10] = 0; w[11] = 0;
        sum = 0;
        for (int k = 0; k < 20; k += 2) sum += w[k]*256 + w[k+1];
        while (sum >> 16) sum = (sum & 'hFFFF) + (sum >> 16);
        w[10] = ~sum[15:8];
        w[11] = ~sum[7:0];
    end
    if (frame.size() != p.size() + h) fail($sformatf("frame of %0d bytes, expected %0d", frame.size(), p.size() + h));
    else begin
        logic [8*18-1:0] f;
        f = '0;
        for (int k = 0; k < 18; k++) f = {f[8*17-1:0], frame[k]};
        if (f[8*12 +: 48] != (v6 ? 48'h060606060606 : 48'h040404040404)) fail("destination MAC");
        if (f[8*6 +: 48] != MAC) fail("source MAC");
        if (h == 18 && f[8*2 +: 32] != {16'h8100, cfg.vlan_pcp, 1'b0, cfg.vlan_vid}) fail("VLAN tag");
        if ((h == 18 ? f[15:0] : f[8*4 +: 16]) != (v6 ? 16'h86DD : 16'h0800)) fail("EtherType");
        for (int k = 0; k < p.size(); k++) if (frame[h+k] != w[k]) begin
            fail($sformatf("frame: byte %0d of the packet is %h, expected %h", k, frame[h+k], w[k]));
            break;
        end
    end
    send_mac(frame);
    for (int k = 0; k < 20000 && n_back == n1 && n_nic == n2; k++) @(posedge clk);
    if (n_back != n1 + 1 || n_nic != n2) begin
        fail($sformatf("IPv%0d packet with %0d bytes did not come back", v6 ? 6 : 4, payload));
        return;
    end
    // the bytes added to a short frame are still there
    if (back.size() != (p.size() + h < 60 ? 60 - h : p.size())) fail($sformatf("%0d bytes came back", back.size()));
    for (int k = 0; k < p.size(); k++) if (back[k] != w[k]) begin
        fail($sformatf("back: byte %0d is %h, expected %h", k, back[k], w[k]));
        break;
    end
endtask

// a frame that Linux must get
task automatic nic(input string what, input pkt_t p, input bit v6);
    pkt_t f;
    int n1, n2;
    for (int k = 0; k < 12; k++) f.push_back(8'(k));
    f.push_back(v6 ? 8'h86 : 8'h08);
    f.push_back(v6 ? 8'hDD : 8'h00);
    for (int k = 0; k < p.size(); k++) f.push_back(p[k]);
    n1 = n_back; n2 = n_nic;
    send_mac(f);
    repeat (400) @(posedge clk);
    if (n_nic != n2 + 1 || n_back != n1) fail({what, ": not given to the NIC core"});
    else for (int k = 0; k < f.size(); k++) if (to_nic[k] != f[k]) begin
        fail({what, ": changed"});
        break;
    end
endtask

function automatic pkt_t changed(input pkt_t p, input int at, input logic [7:0] v);
    p[at] = v;
    return p;
endfunction

task automatic restart();
    rst <= 1'b1;
    repeat (20) @(posedge clk);
    rst <= 1'b0;
    repeat (100) @(posedge clk);
endtask

initial begin
    int e0;
    roce_tx.tvalid = 1'b0;
    mac_rx.tvalid = 1'b0;
    cfg.ipv4_en = 1'b1;
    cfg.ipv6_en = 1'b1;
    cfg.local_ip = IP4;
    cfg.local_ip6 = IP6;
    cfg.local_mac = MAC;
    cfg.vlan_vid = 12'h123;
    cfg.vlan_pcp = 3'd5;
    cfg.dscp = 6'h1A;
    cfg.ecn = 2'b10;
    // the IPv4 entry holds the low half of the IPv6 address, which must not match
    neigh[1] = '{1'b1, 1'b0, 128'(IP6[31:0]), 48'hBADBADBADBAD};
    neigh[3] = '{1'b1, 1'b0, 128'(IP4), 48'h040404040404};
    neigh[5] = '{1'b1, 1'b1, IP6, 48'h060606060606};

    for (int m = 0; m < 4; m++) begin
        cfg.vlan_tx_en = m[0];
        cfg.vlan_rx_filter = m[0];
        cfg.qos_en = m[1];
        restart();
        for (int v = 0; v < 2; v++) begin
            e0 = errors;
            for (int k = 0; k <= 140; k += 4) loop(v[0], k);
            loop(v[0], 1024);
            loop(v[0], 4096 + 20);
            loop(v[0], 16, 1'b1);
            $display("%-4s IPv%0d out and back, VLAN %0d, QoS %0d", errors == e0 ? "ok" : "FAIL", v ? 6 : 4, m[0], m[1]);
        end
    end

    e0 = errors;
    cfg.vlan_tx_en = 1'b0;
    cfg.vlan_rx_filter = 1'b0;
    restart();
    // no neighbor entry: dropped and counted; one byte of the address is different
    for (int k = 0; k < 16; k++) send_roce(packet(1'b1, IP6 ^ (128'h1 << (8*k)), 64), 1'b0);
    send_roce(packet(1'b0, 128'(IP4 ^ 1), 64), 1'b0);
    begin
        int n;
        n = n_frame;
        repeat (400) @(posedge clk);
        if (misses != 17 || n_frame != n) fail($sformatf("%0d of 17 packets without a neighbor counted", misses));
    end
    $display("%-4s packets without a neighbor entry", errors == e0 ? "ok" : "FAIL");

    e0 = errors;
    for (int k = 0; k < 16; k++) nic("IPv6, other address", packet(1'b1, IP6 ^ (128'h80 << (8*k)), 40), 1'b1);
    nic("IPv4, other address", packet(1'b0, 128'(IP4 ^ 1), 40), 1'b0);
    nic("IPv6 TCP", changed(packet(1'b1, IP6, 40), 6, 8'd6), 1'b1);
    nic("IPv6 with an extension header", changed(packet(1'b1, IP6, 40), 6, 8'd0), 1'b1);
    nic("IPv6 ICMP, short", changed(packet(1'b1, IP6, 0), 6, 8'd58), 1'b1);
    nic("IPv6, other UDP port", changed(packet(1'b1, IP6, 40), 43, 8'hB8), 1'b1);
    cfg.ipv6_en = 1'b0;
    repeat (20) @(posedge clk);
    nic("IPv6 not enabled", packet(1'b1, IP6, 40), 1'b1);
    loop(1'b0, 40);
    cfg.ipv6_en = 1'b1;
    cfg.ipv4_en = 1'b0;
    repeat (20) @(posedge clk);
    nic("IPv4 not enabled", packet(1'b0, 128'(IP4), 40), 1'b0);
    loop(1'b1, 40);
    $display("%-4s frames for the NIC core", errors == e0 ? "ok" : "FAIL");

    $display("%s", errors == 0 ? "PASS" : "FAIL");
    $finish;
end

initial begin
    #5ms;
    $display("ERROR: bench timeout");
    $display("FAIL");
    $finish;
end

endmodule
