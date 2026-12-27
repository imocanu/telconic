// SPDX-License-Identifier: CERN-OHL-S-2.0
/*
 * Self-checking bench of the completion credit limits of telconic_dma_if_pcie_us_rd
 *
 * A model of the PCIe core and host answers the read requests with split, reordered
 * and failing completions. The credits in flight are worked out here from the TLP
 * headers, apart from the counters of the module, and nothing in the module is forced.
 * Run with tb/dma/run.sh.
 */

`timescale 1ns / 1ps
`default_nettype none

module tb_telconic_dma_if_pcie_us_rd #(
    parameter DATA_W = 512,
    parameter CPLH_FC_LIMIT = 512,
    parameter CPLD_FC_LIMIT = CPLH_FC_LIMIT*4
);

localparam TAG_CNT = 64;
localparam RAM_ADDR_W = 16;
localparam SEL_W = 4;
localparam SEG_BE_W = DATA_W/8;
localparam SEG_ADDR_W = RAM_ADDR_W-$clog2(2*SEG_BE_W);
localparam KEEP_W = DATA_W/32;
localparam SLOTS = 64;
localparam SLOT_SIZE = 16384;
localparam GUARD = 128;    // bytes checked for stray writes on both sides of the data

logic clk = 1'b0;
logic rst = 1'b1;
always #2 clk = !clk;

telconic_axis_if #(.DATA_W(DATA_W), .KEEP_EN(1), .KEEP_W(KEEP_W), .USER_EN(1), .USER_W(DATA_W == 512 ? 137 : 62)) rq();
telconic_axis_if #(.DATA_W(DATA_W), .KEEP_EN(1), .KEEP_W(KEEP_W), .USER_EN(1), .USER_W(DATA_W == 512 ? 161 : 75)) rc();
telconic_dma_desc_if #(.SRC_ADDR_W(64), .DST_ADDR_W(RAM_ADDR_W), .DST_SEL_EN(1), .DST_SEL_W(SEL_W), .LEN_W(20), .TAG_W(9)) desc();
telconic_dma_ram_if #(.SEGS(2), .SEG_ADDR_W(SEG_ADDR_W), .SEG_DATA_W(DATA_W), .SEG_BE_W(SEG_BE_W), .SEL_W(SEL_W)) ram();

logic seq_valid = 1'b0;
logic rcb_128b = 1'b0;
logic [2:0] max_rd_req_size = 3'd2;
wire stat_err_cor, stat_err_uncor;

telconic_dma_if_pcie_us_rd #(
    .RQ_SEQ_NUM_W(6),
    .RQ_SEQ_NUM_EN(1'b1),
    .PCIE_TAG_CNT(TAG_CNT),
    .TX_FC_EN(1'b1),
    .CPLH_FC_LIMIT(CPLH_FC_LIMIT),
    .CPLD_FC_LIMIT(CPLD_FC_LIMIT)
) dut (
    .clk(clk),
    .rst(rst),
    .m_axis_rq(rq),
    .s_axis_rc(rc),
    .s_axis_rq_seq_num_0('0),
    .s_axis_rq_seq_num_valid_0(seq_valid),
    .s_axis_rq_seq_num_1('0),
    .s_axis_rq_seq_num_valid_1(1'b0),
    .pcie_tx_fc_nph_av(8'd64),
    .rd_desc_req(desc),
    .rd_desc_sts(desc),
    .dma_ram_wr(ram),
    .enable(1'b1),
    .ext_tag_en(1'b1),
    .rcb_128b(rcb_128b),
    .requester_id('0),
    .requester_id_en(1'b0),
    .max_rd_req_size(max_rd_req_size),
    .stat_busy(),
    .stat_err_cor(stat_err_cor),
    .stat_err_uncor(stat_err_uncor),
    .stat_rd_op_start_tag(),
    .stat_rd_op_start_valid(),
    .stat_rd_op_finish_tag(),
    .stat_rd_op_finish_status(),
    .stat_rd_op_finish_valid(),
    .stat_rd_req_start_tag(),
    .stat_rd_req_start_len(),
    .stat_rd_req_start_valid(),
    .stat_rd_req_finish_tag(),
    .stat_rd_req_finish_status(),
    .stat_rd_req_finish_valid(),
    .stat_rd_req_timeout(),
    .stat_rd_op_tbl_full(),
    .stat_rd_no_tags(),
    .stat_rd_tx_limit(),
    .stat_rd_tx_stall()
);

// ---------------------------------------------------------------- checking

int errors = 0;
string phase = "init";

function void fail(string msg);
    errors++;
    if (errors <= 20) $display("ERROR %0t [%s] %s", $time, phase, msg);
endfunction

// contents of host memory
function automatic logic [7:0] host_byte(longint a);
    return 8'(a) ^ 8'((a >> 8)*3) ^ 8'((a >> 16)*7) ^ 8'h5a;
endfunction

// ---------------------------------------------------------------- operations

typedef struct {
    bit busy;
    longint src;
    int dst;        // offset in the slot
    int len;
    int err;        // expected status, 0 for none
} op_t;

op_t ops[SLOTS];
int ops_busy = 0;
int ops_done = 0, ops_failed = 0;
logic [7:0] mem[SLOTS*SLOT_SIZE];

// host address: slot in [31:20], so a request can be traced to its operation
task automatic start_op(int offset, int len, int dst = 0);
    int s;
    forever begin
        s = $urandom_range(SLOTS-1);
        for (int i = 0; i < SLOTS && ops[s].busy; i++) s = (s+1) % SLOTS;
        if (!ops[s].busy) break;
        @(posedge clk);
    end
    ops[s] = '{busy: 1, src: 64'h12_0000_0000 + (longint'(s) << 20) + offset, dst: dst, len: len, err: 0};
    ops_busy++;
    for (int i = dst-GUARD; i < dst+len+GUARD; i++) if (i >= 0) mem[s*SLOT_SIZE+i] = 8'hxx;
    desc.req_src_addr <= ops[s].src;
    {desc.req_dst_sel, desc.req_dst_addr} <= (SEL_W+RAM_ADDR_W)'(s*SLOT_SIZE + dst);
    desc.req_len <= 20'(len);
    desc.req_tag <= 9'(s);
    desc.req_valid <= 1'b1;
    do @(posedge clk); while (!desc.req_ready);
    desc.req_valid <= 1'b0;
endtask

always @(posedge clk) if (!rst && desc.sts_valid !== 1'b0) begin
    automatic int s = int'(desc.sts_tag);
    automatic int bad = 0;
    if ($isunknown({desc.sts_valid, desc.sts_tag, desc.sts_error}) || s >= SLOTS || !ops[s].busy) begin
        fail($sformatf("unexpected status, tag %0d", s));
    end else begin
        if (int'(desc.sts_error) != ops[s].err) begin
            fail($sformatf("status %0d, expected %0d (addr %0h len %0d)", desc.sts_error, ops[s].err, ops[s].src, ops[s].len));
        end
        if (ops[s].err == 0) begin
            for (int i = ops[s].dst > GUARD ? ops[s].dst-GUARD : 0; i < ops[s].dst+ops[s].len+GUARD; i++) begin
                automatic bit in_op = i >= ops[s].dst && i < ops[s].dst + ops[s].len;
                if (mem[s*SLOT_SIZE+i] !== (in_op ? host_byte(ops[s].src + i - ops[s].dst) : 8'hxx)) bad++;
            end
            if (bad != 0) fail($sformatf("%0d wrong bytes (addr %0h len %0d)", bad, ops[s].src, ops[s].len));
        end else begin
            ops_failed++;
        end
        ops[s].busy = 0;
        ops_busy--;
        ops_done++;
    end
end

// RAM model
always @(posedge clk) begin
    ram.wr_done <= '0;
    for (int n = 0; n < 2; n++) begin
        if (!rst && ram.wr_cmd_valid[n] && ram.wr_cmd_ready[n]) begin
            for (int b = 0; b < SEG_BE_W; b++) begin
                if (ram.wr_cmd_be[n][b]) begin
                    mem[int'({ram.wr_cmd_sel[n], ram.wr_cmd_addr[n]})*2*SEG_BE_W + n*SEG_BE_W + b] = ram.wr_cmd_data[n][b*8 +: 8];
                end
            end
            ram.wr_done[n] <= 1'b1;
        end
        ram.wr_cmd_ready[n] <= $urandom_range(7) != 0;
    end
end

// ---------------------------------------------------------------- requests

typedef enum int {K_NONE, K_UR, K_CA, K_POISON, K_TIMEOUT, K_FLR, K_MISMATCH} kind_t;

typedef struct {
    bit busy;
    longint addr;   // next byte to complete
    int rem;        // bytes left
    int hdr, data;  // worst-case credits
    kind_t kind;
    int good;       // completions to send before the error
    longint start;
} req_t;

req_t reqs[TAG_CNT];
int out_hdr = 0, out_data = 0, out_reqs = 0;
int peak_hdr = 0, peak_data = 0, peak_reqs = 0;
int req_count = 0, error_pct = 0;
int kinds_sent[7];
bit hold = 1'b0;
bit stray = 1'b0;
int latency = 100;
longint cycle = 0;

logic [15:0] seq_pipe = '0;

always @(posedge clk) begin
    cycle++;
    seq_pipe <= {seq_pipe[14:0], rq.tvalid === 1'b1 && rq.tready && !rst};
    seq_valid <= seq_pipe[15] && !rst;
    rq.tready <= $urandom_range(7) != 0;

    if (!rst && rq.tvalid !== 1'b0 && rq.tready) begin
        automatic longint a = {rq.tdata[63:2], 2'b00};
        automatic int dw = int'(rq.tdata[74:64]);
        automatic int t = int'(rq.tdata[103:96]);
        automatic logic [3:0] fbe = rq.tuser[3:0];
        automatic logic [3:0] lbe = DATA_W == 512 ? rq.tuser[11:8] : rq.tuser[7:4];
        automatic int rcb = rcb_128b ? 128 : 64;
        automatic int lead, trail, s;
        automatic longint first, last;
        if ($isunknown({rq.tvalid, rq.tdata[127:0], fbe, lbe})) fail("X in a request");
        else if (dw == 0 || dw > (32 << max_rd_req_size)) fail($sformatf("request of %0d DW, addr %0h", dw, a));
        else if (a[11:0] + dw*4 > 4096) fail("request crosses a 4K boundary");
        else if (t >= TAG_CNT || reqs[t].busy) fail($sformatf("tag %0d is in use", t));
        else begin
            lead = 0; trail = 0;
            if (fbe != 0) begin
                while (!fbe[lead]) lead++;
                if (dw == 1) while (!fbe[3-trail]) trail++;
                else while (!lbe[3-trail]) trail++;
            end
            reqs[t].busy = 1;
            reqs[t].addr = a + lead;
            reqs[t].rem = fbe == 0 ? 1 : dw*4 - lead - trail;
            // worst case: a completion for each RCB block; 16 bytes to a data credit
            first = a; last = a + dw*4 - 1;
            reqs[t].hdr = int'(last/rcb - first/rcb) + 1;
            reqs[t].data = int'(last/16 - first/16) + 1;
            reqs[t].start = cycle + $urandom_range(latency);
            reqs[t].kind = K_NONE;
            reqs[t].good = $urandom_range(2);
            s = int'(a[31:20]);
            // one failing request per operation, so its status is known
            if ($urandom_range(99) < error_pct && ops[s].err == 0) begin
                reqs[t].kind = kind_t'($urandom_range(6, 1));
                case (reqs[t].kind)
                    K_UR:     ops[s].err = 10;
                    K_CA:     ops[s].err = 11;
                    K_POISON: ops[s].err = 9;
                    K_FLR:    ops[s].err = 8;
                    default:  ops[s].err = 1;
                endcase
            end
            req_count++;
            out_reqs++; out_hdr += reqs[t].hdr; out_data += reqs[t].data;
            if (out_reqs > peak_reqs) peak_reqs = out_reqs;
            if (out_hdr > peak_hdr) peak_hdr = out_hdr;
            if (out_data > peak_data) peak_data = out_data;
            if (out_hdr > CPLH_FC_LIMIT) fail($sformatf("%0d header credits in flight", out_hdr));
            if (out_data > CPLD_FC_LIMIT) fail($sformatf("%0d data credits in flight", out_data));
        end
    end
end

// the counters of the module
always @(posedge clk) if (!rst) begin
    if ($isunknown({dut.active_cplh_fc_count_reg, dut.active_cpld_fc_count_reg})) fail("credit counter is X");
    else if (int'(dut.active_cplh_fc_count_reg) > CPLH_FC_LIMIT || int'(dut.active_cpld_fc_count_reg) > CPLD_FC_LIMIT) fail("credit counter over the limit");
end

// ---------------------------------------------------------------- completions

task automatic send_cpl(int t, int code, int status, int n, bit last);
    // n data bytes; n = 0 for a completion without data
    logic [DATA_W-1:0] d;
    longint a = {reqs[t].addr[63:2], 2'b00};
    int dw = n == 0 ? 0 : (int'(reqs[t].addr[1:0]) + n + 3)/4;
    int total = 3 + dw;
    logic [95:0] h = '0;
    h[11:0] = reqs[t].addr[11:0];
    h[15:12] = 4'(code);
    h[28:16] = 13'(reqs[t].rem);
    h[30] = last;
    h[42:32] = 11'(dw);
    h[45:43] = 3'(status);
    h[46] = code == 1;
    h[71:64] = 8'(t);
    for (int w = 0; w < total; w += KEEP_W) begin
        d = '0;
        for (int i = 0; i < KEEP_W && w+i < total; i++) begin
            if (w+i < 3) d[i*32 +: 32] = h[(w+i)*32 +: 32];
            else for (int b = 0; b < 4; b++) d[i*32+b*8 +: 8] = host_byte(a + (w+i-3)*4 + b);
        end
        rc.tdata <= d;
        rc.tkeep <= total-w >= KEEP_W ? '1 : KEEP_W'((1 << (total-w)) - 1);
        rc.tlast <= w + KEEP_W >= total;
        rc.tvalid <= 1'b1;
        do @(posedge clk); while (!rc.tready);
        rc.tvalid <= 1'b0;
        // an error ends the request at the header, the rest of the TLP is dropped
        if (last && code != 0 && w == 0) end_req(t);
    end
endtask

function automatic void end_req(int t);
    reqs[t].busy = 0;
    out_reqs--; out_hdr -= reqs[t].hdr; out_data -= reqs[t].data;
endfunction

task automatic complete_some(int t);
    int rcb = rcb_128b ? 128 : 64;
    int n;
    kind_t k = reqs[t].kind;
    // bytes up to a random RCB boundary
    n = rcb - int'(reqs[t].addr % rcb) + rcb*$urandom_range(3);
    if (n > reqs[t].rem) n = reqs[t].rem;
    if (k != K_NONE && (reqs[t].good == 0 || n == reqs[t].rem)) begin
        case (k)
            K_UR:      send_cpl(t, 2, 1, 0, 1);
            K_CA:      send_cpl(t, 2, 4, 0, 1);
            K_POISON:  send_cpl(t, 1, 0, n, 1);
            K_TIMEOUT: send_cpl(t, 9, 0, 0, 1);
            K_FLR:     send_cpl(t, 8, 0, 0, 1);
            K_MISMATCH: begin
                // dropped, the request then times out
                send_cpl(t, 4, 0, n, 0);
                repeat (20) @(posedge clk);
                send_cpl(t, 9, 0, 0, 1);
            end
        endcase
        kinds_sent[k]++;
    end else begin
        send_cpl(t, 0, 0, n, n == reqs[t].rem);
        reqs[t].addr += n;
        reqs[t].rem -= n;
        reqs[t].good--;
        if (reqs[t].good < 0) reqs[t].good = 0;
        if (reqs[t].rem == 0) end_req(t);
    end
endtask

initial begin
    int t;
    bit found;
    rc.tvalid = 1'b0; rc.tdata = '0; rc.tkeep = '0; rc.tlast = 1'b0; rc.tuser = '0;
    forever begin
        found = 0;
        t = $urandom_range(TAG_CNT-1);
        if (!hold && !rst) for (int i = 0; i < TAG_CNT && !found; i++) begin
            t = (t+1) % TAG_CNT;
            found = reqs[t].busy && reqs[t].start <= cycle;
        end
        if (found) complete_some(t);
        else if (stray) begin
            // completions for requests that do not exist, good and failed
            for (int i = 0; i < TAG_CNT; i++) begin
                reqs[i].addr = 64; reqs[i].rem = 64;
                send_cpl(i, 0, 0, 64, 0);
                send_cpl(i, 9, 0, 0, 0);
            end
            stray = 0;
        end
        else @(posedge clk);
        if ($urandom_range(3) == 0) repeat ($urandom_range(3)) @(posedge clk);
    end
end

// ---------------------------------------------------------------- tests

task automatic wait_idle();
    int last = -1;
    longint t = cycle;
    while (ops_busy != 0) begin
        @(posedge clk);
        if (ops_done != last) begin last = ops_done; t = cycle; end
        if (cycle - t > 20000) begin
            fail($sformatf("stalled, %0d operations open", ops_busy));
            $display("FAIL: %0d errors", errors);
            $fatal(1, "stalled");
        end
    end
    repeat (20) @(posedge clk);
    if (out_reqs != 0 || out_hdr != 0 || out_data != 0) fail("requests left over");
    if (dut.active_cplh_fc_count_reg !== '0) fail($sformatf("header credit counter is %0d when idle", dut.active_cplh_fc_count_reg));
    if (dut.active_cpld_fc_count_reg !== '0) fail($sformatf("data credit counter is %0d when idle", dut.active_cpld_fc_count_reg));
    if (dut.active_tag_count_reg !== '0) fail("tag counter is not 0 when idle");
endtask

task automatic clear_stats();
    peak_hdr = 0; peak_data = 0; peak_reqs = 0; req_count = 0; ops_done = 0; ops_failed = 0;
endtask

task automatic report();
    $display("  %-22s ops %4d (%3d failed)  requests %5d  peak: %2d requests, %4d headers, %4d data",
        phase, ops_done, ops_failed, req_count, peak_reqs, peak_hdr, peak_data);
endtask

function automatic int rand_len();
    case ($urandom_range(5))
        0: return $urandom_range(64);
        1: return $urandom_range(512);
        2: return 512 << $urandom_range(4);
        default: return $urandom_range(8192);
    endcase
endfunction

// no completions until the requests stop: the limit alone has to hold them back
task automatic test_fill(string name, int offset);
    int last;
    phase = name;
    clear_stats();
    hold = 1;
    fork
        repeat (48) start_op(offset, 8192, 0);
        begin
            repeat (3000) @(posedge clk);
            // out of tags, or no room for one more maximum-size request
            if (peak_reqs < TAG_CNT && peak_hdr + (8 << max_rd_req_size)/(rcb_128b ? 4 : 2) + 2 < CPLH_FC_LIMIT
                    && peak_data + (8 << max_rd_req_size) + 2 < CPLD_FC_LIMIT) fail("blocked below the limit");
            last = req_count;
            repeat (200) @(posedge clk);
            if (req_count != last) fail("requests did not stop");
            if (int'(dut.active_cplh_fc_count_reg) != out_hdr) fail($sformatf("header counter %0d, in flight %0d", dut.active_cplh_fc_count_reg, out_hdr));
            if (int'(dut.active_cpld_fc_count_reg) != out_data) fail($sformatf("data counter %0d, in flight %0d", dut.active_cpld_fc_count_reg, out_data));
            hold = 0;
        end
    join
    wait_idle();
    report();
endtask

task automatic test_random(string name, int count, int pct);
    int len;
    phase = name;
    clear_stats();
    error_pct = pct;
    repeat (count) begin
        len = rand_len();
        start_op($urandom_range(1) ? $urandom_range(8191) : 64*$urandom_range(127), len, $urandom_range(4095));
    end
    wait_idle();
    error_pct = 0;
    report();
endtask

task automatic do_reset();
    rst <= 1'b1;
    desc.req_valid <= 1'b0;
    hold = 1;
    repeat (40) @(posedge clk);
    foreach (ops[i]) ops[i].busy = 0;
    foreach (reqs[i]) reqs[i].busy = 0;
    ops_busy = 0; out_reqs = 0; out_hdr = 0; out_data = 0;
    hold = 0;
    rst <= 1'b0;
    repeat (100) @(posedge clk);
endtask

// max read request sizes, 128 << n bytes
int sizes[6] = '{2, 5, 0, 1, 3, 4};

initial begin
    #100ms;
    $display("FAIL: the bench hangs in %s", phase);
    $fatal(1, "timeout");
end

initial begin
    do_reset();
    foreach (sizes[i]) for (int r = 0; r < 2; r++) begin
        max_rd_req_size = 3'(sizes[i]);
        rcb_128b = r[0];
        repeat (10) @(posedge clk);
        $display("max read request %0d bytes, RCB %0d", 128 << max_rd_req_size, r ? 128 : 64);
        phase = "single request";
        clear_stats();
        start_op(0, 128 << max_rd_req_size); wait_idle();
        start_op(60, 0); wait_idle();
        start_op(4095, 1); wait_idle();
        report();
        test_fill("fill, aligned", 0);
        test_fill("fill, unaligned", 45);
        latency = 100;  test_random("random", 300, 0);
        latency = 1500; test_random("random, slow host", 300, 0);
        latency = 300;  test_random("random, errors", 400, 15);
        phase = "stray completions";
        stray = 1;
        while (stray) @(posedge clk);
        wait_idle();
        test_fill("fill, after errors", 0);
    end

    phase = "reset";
    hold = 1;
    start_op(0, 8192);
    repeat (300) @(posedge clk);
    if (out_hdr == 0) fail("nothing in flight at the reset");
    do_reset();
    if (dut.active_cplh_fc_count_reg !== '0 || dut.active_cpld_fc_count_reg !== '0) fail("credits left after reset");
    test_random("after reset", 100, 0);

    for (int k = 1; k < 7; k++) begin
        $display("  %-10s sent %0d times", kind_t'(k), kinds_sent[k]);
        if (kinds_sent[k] == 0) fail("an error kind was not tested");
    end
    if (errors == 0) $display("PASS");
    else $display("FAIL: %0d errors", errors);
    $finish;
end

endmodule

`resetall
