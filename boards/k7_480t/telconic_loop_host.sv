// SPDX-License-Identifier: CERN-OHL-S-2.0
/*
 * telconic: "host" of one RDMA block in the loop test
 *
 * Takes the place of the PCIe DMA engine and the memory of the computer: 2**MEM_AW rows of
 * 64 bytes in block RAM, any byte alignment on the host side. One DMA read and one DMA
 * write run at a time. Accesses outside of the memory are counted and not done. The memory
 * can be slow: every transfer starts after a random time, and some after a long one.
 *
 * Staging RAM of the RDMA block: two segments of 32 bytes. telconic_dma_client is always
 * ready there, and its descriptors start at a row of the staging RAM.
 *
 * The test uses the memory through a 32-bit port, and through a pattern engine that fills
 * a range or compares it. Word i of a range is xorshift(seed ^ i), see pat_word.
 */

`resetall
`timescale 1ns / 1ps
`default_nettype none

module telconic_loop_host #(
    parameter int MEM_AW = 12,
    parameter logic [31:0] LFSR_INIT = 32'h1
)
(
    input  wire logic         clk,
    input  wire logic         rst,

    /*
     * DMA of the RDMA block
     */
    telconic_dma_desc_if.req_snk  dma_rd_desc_req,
    telconic_dma_desc_if.sts_src  dma_rd_desc_sts,
    telconic_dma_desc_if.req_snk  dma_wr_desc_req,
    telconic_dma_desc_if.sts_src  dma_wr_desc_sts,
    telconic_dma_ram_if.wr_mst    dma_ram_wr,
    telconic_dma_ram_if.rd_mst    dma_ram_rd,

    /*
     * 32-bit access; req stays high until ack
     */
    input  wire logic                 host_req,
    input  wire logic                 host_we,
    input  wire logic [MEM_AW+5:0]    host_addr,
    input  wire logic [31:0]          host_wdata,
    output wire logic                 host_ack,
    output wire logic [31:0]          host_rdata,

    /*
     * Pattern engine: start is one cycle, len in bytes. A range starts at a row.
     */
    input  wire logic                 pat_start,
    input  wire logic                 pat_check,
    input  wire logic [MEM_AW+5:0]    pat_addr,
    input  wire logic [MEM_AW+6:0]    pat_len,
    input  wire logic [31:0]          pat_seed,
    output wire logic                 pat_busy,
    // rows that differ, and the first one
    output wire logic [31:0]          pat_errors,
    output wire logic [MEM_AW-1:0]    pat_first_bad,

    output wire logic [15:0]          bad_access,

    /*
     * Slow memory: a read waits less than 2**rd_wait_log2 cycles, a write less than
     * 2**wr_wait_log2 (0: no wait). With the probability stall_p / 65536 a transfer waits
     * 2**stall_log2 cycles instead (up to 2**20).
     */
    input  wire logic [3:0]           rd_wait_log2,
    input  wire logic [3:0]           wr_wait_log2,
    input  wire logic [4:0]           stall_log2,
    input  wire logic [15:0]          stall_p,
    output wire logic [31:0]          stat_stalls
);

localparam int LEN_W = 20;

if (dma_ram_wr.SEGS != 2 || dma_ram_wr.SEG_DATA_W != 256)
    $fatal(0, "Error: the staging RAM must have two segments of 256 bits (instance %m)");

// ---------------------------------------------------------------------------
// Memory: one write port, one read port with an output register
// ---------------------------------------------------------------------------

(* ram_style = "block" *)
logic [511:0] mem[2**MEM_AW];

logic              mem_we;
logic [MEM_AW-1:0] mem_waddr;
logic [511:0]      mem_wdata;
logic [63:0]       mem_wbe;
logic [MEM_AW-1:0] mem_raddr;
logic [511:0]      mem_rdata_reg, mem_q_reg;

always_ff @(posedge clk) begin
    for (int b = 0; b < 64; b++)
        if (mem_we && mem_wbe[b]) mem[mem_waddr][b*8 +: 8] <= mem_wdata[b*8 +: 8];
    mem_rdata_reg <= mem[mem_raddr];
    mem_q_reg <= mem_rdata_reg;
end

function automatic logic outside_mem(input logic [63:0] a, input logic [LEN_W-1:0] len);
    logic [64:0] e;
    e = {1'b0, a} + 65'(len);
    return e > 65'(2**(MEM_AW+6));
endfunction

logic [15:0] bad_access_reg = '0;
assign bad_access = bad_access_reg;

// ---------------------------------------------------------------------------
// Time before a transfer
// ---------------------------------------------------------------------------

logic [31:0] lfsr_reg = LFSR_INIT;
logic [31:0] stat_stalls_reg = '0;
logic [20:0] rd_delay_reg = '0, wr_delay_reg = '0;

wire rd_stall = lfsr_reg[15:0] < stall_p;
wire wr_stall = lfsr_reg[31:16] < stall_p;
wire [20:0] rd_delay = rd_stall ? 21'd1 << stall_log2 : 21'(lfsr_reg[30:16]) & ((21'd1 << rd_wait_log2) - 21'd1);
wire [20:0] wr_delay = wr_stall ? 21'd1 << stall_log2 : 21'(lfsr_reg[14:0]) & ((21'd1 << wr_wait_log2) - 21'd1);

assign stat_stalls = stat_stalls_reg;

always_ff @(posedge clk) begin
    lfsr_reg <= {lfsr_reg[30:0], lfsr_reg[31] ^ lfsr_reg[21] ^ lfsr_reg[1] ^ lfsr_reg[0]};
    stat_stalls_reg <= stat_stalls_reg
        + 32'(rd_stall && dma_rd_desc_req.req_valid && dma_rd_desc_req.req_ready)
        + 32'(wr_stall && dma_wr_desc_req.req_valid && dma_wr_desc_req.req_ready);
    if (rst) stat_stalls_reg <= '0;
end

// ---------------------------------------------------------------------------
// DMA read: memory -> staging RAM. Rows r and r+1 of the memory, shifted, give row r.
// ---------------------------------------------------------------------------

typedef enum logic [2:0] {RD_IDLE, RD_WAIT, RD_RUN, RD_DRAIN, RD_STS} rd_state_t;
rd_state_t         rd_state_reg = RD_IDLE;
logic [MEM_AW-1:0] rd_row_reg = '0;       // next row of the memory
logic [LEN_W-6:0]  rd_left_reg = '0;      // reads to issue, without this one
logic [5:0]        rd_shift_reg = '0;
logic [LEN_W-1:0]  rd_len_reg = '0;
logic [9:0]        rd_dst_reg = '0;       // row of the staging RAM
logic [1:0]        rd_sel_reg = '0;
logic [7:0]        rd_tag_reg = '0;
logic [LEN_W-1:0]  rd_req_len_reg = '0;
logic              rd_bad_reg = 1'b0;
logic [3:0]        rd_wait_reg = '0;
logic              rd_first_reg = 1'b0;
// follows the two cycles of the memory
logic [2:0]        rd_v_reg = '0, rd_f_reg = '0;
logic [511:0]      rd_prev_reg = '0;
logic [1023:0]     rd_pair_reg = '0;
logic [511:0]      rd_out_reg = '0;
logic [63:0]       rd_be_reg = '0;
logic              rd_out_v_reg = 1'b0;
logic [9:0]        rd_out_row_reg = '0;

wire rd_port_busy = rd_state_reg == RD_RUN;
wire rd_req_bad = outside_mem(dma_rd_desc_req.req_src_addr, dma_rd_desc_req.req_len);

assign dma_rd_desc_req.req_ready = rd_state_reg == RD_IDLE;

always_ff @(posedge clk) begin
    rd_v_reg <= {rd_v_reg[1:0], rd_port_busy};
    rd_f_reg <= {rd_f_reg[1:0], rd_first_reg};
    rd_out_v_reg <= 1'b0;

    case (rd_state_reg)
        RD_IDLE: begin
            rd_row_reg <= dma_rd_desc_req.req_src_addr[6 +: MEM_AW];
            rd_shift_reg <= dma_rd_desc_req.req_src_addr[5:0];
            rd_left_reg <= (LEN_W-5)'((21'(dma_rd_desc_req.req_len) + 21'd63) >> 6);
            rd_len_reg <= dma_rd_desc_req.req_len;
            rd_req_len_reg <= dma_rd_desc_req.req_len;
            rd_dst_reg <= dma_rd_desc_req.req_dst_addr[6 +: 10];
            rd_sel_reg <= dma_rd_desc_req.req_dst_sel;
            rd_tag_reg <= dma_rd_desc_req.req_tag;
            rd_bad_reg <= rd_req_bad;
            rd_first_reg <= 1'b1;
            rd_wait_reg <= '0;
            if (dma_rd_desc_req.req_valid)
                rd_state_reg <= rd_req_bad || dma_rd_desc_req.req_len == 0 ? RD_STS : rd_delay != 0 ? RD_WAIT : RD_RUN;
            rd_delay_reg <= rd_delay;
        end
        RD_WAIT: begin
            rd_delay_reg <= rd_delay_reg - 1;
            if (rd_delay_reg == 1) rd_state_reg <= RD_RUN;
        end
        RD_RUN: begin
            rd_first_reg <= 1'b0;
            rd_row_reg <= rd_row_reg + 1;
            rd_left_reg <= rd_left_reg - 1;
            if (rd_left_reg == 0) rd_state_reg <= RD_DRAIN;
        end
        RD_DRAIN: begin
            rd_wait_reg <= rd_wait_reg + 1;
            if (&rd_wait_reg) rd_state_reg <= RD_STS;
        end
        RD_STS: rd_state_reg <= RD_IDLE;
    endcase

    // mem_q_reg is valid with rd_v_reg[1]
    if (rd_v_reg[1]) begin
        rd_prev_reg <= mem_q_reg;
        rd_pair_reg <= {mem_q_reg, rd_prev_reg};
    end
    if (rd_v_reg[2] && !rd_f_reg[2]) begin
        rd_out_reg <= 512'(rd_pair_reg >> {rd_shift_reg, 3'd0});
        rd_be_reg <= rd_len_reg >= 64 ? '1 : ~({64{1'b1}} << rd_len_reg[5:0]);
        rd_out_v_reg <= 1'b1;
        rd_out_row_reg <= rd_dst_reg;
        rd_dst_reg <= rd_dst_reg + 1;
        rd_len_reg <= rd_len_reg >= 64 ? rd_len_reg - 64 : '0;
    end

    if (rst) begin
        rd_state_reg <= RD_IDLE;
        rd_v_reg <= '0;
        rd_out_v_reg <= 1'b0;
    end
end

for (genvar s = 0; s < 2; s++) begin : rd_seg
    assign dma_ram_wr.wr_cmd_sel[s]   = rd_sel_reg;
    assign dma_ram_wr.wr_cmd_addr[s]  = rd_out_row_reg;
    assign dma_ram_wr.wr_cmd_data[s]  = rd_out_reg[s*256 +: 256];
    assign dma_ram_wr.wr_cmd_be[s]    = rd_be_reg[s*32 +: 32];
    assign dma_ram_wr.wr_cmd_valid[s] = rd_out_v_reg && |rd_be_reg[s*32 +: 32];
end

assign dma_rd_desc_sts.sts_len   = rd_req_len_reg;
assign dma_rd_desc_sts.sts_tag   = rd_tag_reg;
assign dma_rd_desc_sts.sts_id    = '0;
assign dma_rd_desc_sts.sts_dest  = '0;
assign dma_rd_desc_sts.sts_user  = '0;
assign dma_rd_desc_sts.sts_error = rd_bad_reg ? 4'd4 : 4'd0;
assign dma_rd_desc_sts.sts_valid = rd_state_reg == RD_STS;

// ---------------------------------------------------------------------------
// DMA write: staging RAM -> memory. Rows k-1 and k of the RAM give row k.
// ---------------------------------------------------------------------------

typedef enum logic [2:0] {WR_IDLE, WR_WAIT, WR_RUN, WR_DRAIN, WR_STS} wr_state_t;
wr_state_t         wr_state_reg = WR_IDLE;
logic [9:0]        wr_src_reg = '0;
logic [LEN_W-6:0]  wr_left_reg = '0;      // RAM rows to read, without this one
logic [MEM_AW-1:0] wr_row_reg = '0;
logic [LEN_W-6:0]  wr_rows_reg = '0;      // memory rows to write
logic [5:0]        wr_shift_reg = '0;
logic [LEN_W:0]    wr_end_reg = '0;       // bytes from the start of the memory row to the end
logic              wr_first_reg = 1'b0;
logic [7:0]        wr_tag_reg = '0;
logic [LEN_W-1:0]  wr_len_reg = '0;
logic              wr_bad_reg = 1'b0;
logic [511:0]      wr_prev_reg = '0;
logic [1023:0]     wr_pair_reg = '0;
logic              wr_pair_v_reg = 1'b0;
logic              wr_resp_seen_reg = 1'b0;
logic              wr_we_reg = 1'b0;
logic [511:0]      wr_data_reg = '0;
logic [63:0]       wr_be_reg = '0;
logic [MEM_AW-1:0] wr_waddr_reg = '0;
logic              wr_flush_reg = 1'b0;
logic [LEN_W-6:0]  wr_got_reg = '0;       // RAM rows still to come

wire wr_req_bad = outside_mem(dma_wr_desc_req.req_dst_addr, dma_wr_desc_req.req_len);
wire wr_resp = dma_ram_rd.rd_resp_valid[0] && dma_ram_rd.rd_resp_valid[1];
wire [LEN_W:0] wr_req_end = (LEN_W+1)'(dma_wr_desc_req.req_dst_addr[5:0]) + (LEN_W+1)'(dma_wr_desc_req.req_len);

assign dma_wr_desc_req.req_ready = wr_state_reg == WR_IDLE;
assign dma_ram_rd.rd_cmd_sel = '0;
assign dma_ram_rd.rd_cmd_addr = {2{wr_src_reg}};
assign dma_ram_rd.rd_cmd_valid = {2{wr_state_reg == WR_RUN && &dma_ram_rd.rd_cmd_ready}};
assign dma_ram_rd.rd_resp_ready = '1;

always_ff @(posedge clk) begin
    wr_pair_v_reg <= 1'b0;
    wr_flush_reg <= 1'b0;
    wr_we_reg <= 1'b0;

    case (wr_state_reg)
        WR_IDLE: begin
            wr_src_reg <= dma_wr_desc_req.req_src_addr[6 +: 10];
            wr_left_reg <= (LEN_W-5)'((21'(dma_wr_desc_req.req_len) - 21'd1) >> 6);
            wr_got_reg <= (LEN_W-5)'((21'(dma_wr_desc_req.req_len) + 21'd63) >> 6);
            wr_row_reg <= dma_wr_desc_req.req_dst_addr[6 +: MEM_AW];
            wr_shift_reg <= dma_wr_desc_req.req_dst_addr[5:0];
            wr_end_reg <= wr_req_end;
            wr_rows_reg <= (LEN_W-5)'((wr_req_end + 21'd63) >> 6);
            wr_first_reg <= 1'b1;
            wr_tag_reg <= dma_wr_desc_req.req_tag;
            wr_len_reg <= dma_wr_desc_req.req_len;
            wr_bad_reg <= wr_req_bad;
            wr_prev_reg <= '0;
            if (dma_wr_desc_req.req_valid)
                wr_state_reg <= wr_req_bad || dma_wr_desc_req.req_len == 0 ? WR_STS : wr_delay != 0 ? WR_WAIT : WR_RUN;
            wr_delay_reg <= wr_delay;
        end
        WR_WAIT: begin
            wr_delay_reg <= wr_delay_reg - 1;
            if (wr_delay_reg == 1) wr_state_reg <= WR_RUN;
        end
        WR_RUN: if (&dma_ram_rd.rd_cmd_ready) begin
            wr_src_reg <= wr_src_reg + 1;
            wr_left_reg <= wr_left_reg - 1;
            if (wr_left_reg == 0) wr_state_reg <= WR_DRAIN;
        end
        // one more cycle than the last write, so that a later read finds the data
        WR_DRAIN: if (wr_rows_reg == 0 && !wr_we_reg) wr_state_reg <= WR_STS;
        WR_STS: wr_state_reg <= WR_IDLE;
    endcase

    if (wr_resp) begin
        wr_prev_reg <= dma_ram_rd.rd_resp_data;
        wr_pair_reg <= {dma_ram_rd.rd_resp_data, wr_prev_reg};
        wr_pair_v_reg <= 1'b1;
        wr_got_reg <= wr_got_reg - 1;
        // the end of the data may be in one more row
        wr_flush_reg <= wr_got_reg == 1;
    end else if (wr_flush_reg) begin
        wr_pair_reg <= {512'd0, wr_prev_reg};
        wr_pair_v_reg <= 1'b1;
    end

    if (wr_pair_v_reg && wr_rows_reg != 0) begin
        wr_data_reg <= 512'((wr_pair_reg << {wr_shift_reg, 3'd0}) >> 512);
        wr_be_reg <= (wr_first_reg ? {64{1'b1}} << wr_shift_reg : '1)
            & (wr_end_reg >= 64 ? '1 : ~({64{1'b1}} << wr_end_reg[5:0]));
        wr_we_reg <= 1'b1;
        wr_waddr_reg <= wr_row_reg;
        wr_row_reg <= wr_row_reg + 1;
        wr_rows_reg <= wr_rows_reg - 1;
        wr_first_reg <= 1'b0;
        wr_end_reg <= wr_end_reg >= 64 ? wr_end_reg - 64 : '0;
    end

    if (rst) begin
        wr_state_reg <= WR_IDLE;
        wr_pair_v_reg <= 1'b0;
        wr_flush_reg <= 1'b0;
        wr_we_reg <= 1'b0;
    end
end

assign dma_wr_desc_sts.sts_len   = wr_len_reg;
assign dma_wr_desc_sts.sts_tag   = wr_tag_reg;
assign dma_wr_desc_sts.sts_id    = '0;
assign dma_wr_desc_sts.sts_dest  = '0;
assign dma_wr_desc_sts.sts_user  = '0;
assign dma_wr_desc_sts.sts_error = wr_bad_reg ? 4'd4 : 4'd0;
assign dma_wr_desc_sts.sts_valid = wr_state_reg == WR_STS;

always_ff @(posedge clk) begin
    if ((dma_rd_desc_sts.sts_valid && rd_bad_reg) || (dma_wr_desc_sts.sts_valid && wr_bad_reg))
        bad_access_reg <= bad_access_reg + 16'(!(&bad_access_reg));
    if (rst) bad_access_reg <= '0;
end

// ---------------------------------------------------------------------------
// Pattern engine
// ---------------------------------------------------------------------------

// xorshift32: every word of a range is different
function automatic logic [31:0] pat_word(input logic [31:0] seed, input logic [31:0] i);
    logic [31:0] x;
    x = seed ^ i;
    x = x ^ (x << 13);
    x = x ^ (x >> 17);
    x = x ^ (x << 5);
    return x;
endfunction

logic              pat_fill_reg = 1'b0, pat_chk_reg = 1'b0;
logic [MEM_AW-1:0] pat_row_reg = '0;
logic [MEM_AW:0]   pat_idx_reg = '0;
logic [MEM_AW+6:0] pat_left_reg = '0;     // bytes
logic [31:0]       pat_seed_reg = '0;
logic [31:0]       pat_errors_reg = '0;
logic [MEM_AW-1:0] pat_first_reg = '0;
logic [511:0]      pat_data;

// checks on their way through the memory and the comparison
logic [3:0]        chk_v_reg = '0;
logic [MEM_AW-1:0] chk_row_reg[4];
logic [63:0]       chk_be_reg[3];
logic [511:0]      chk_exp_reg[2];
logic [63:0]       chk_diff_reg = '0;

always_comb for (int w = 0; w < 16; w++) pat_data[w*32 +: 32] = pat_word(pat_seed_reg, {pat_idx_reg, 4'(w)});

wire [63:0] pat_be = pat_left_reg >= 64 ? '1 : ~({64{1'b1}} << pat_left_reg[5:0]);

// the ports of the memory: DMA first
wire pat_wr_go = pat_fill_reg && !wr_we_reg;
wire pat_rd_go = pat_chk_reg && !rd_port_busy;

assign pat_busy = pat_fill_reg || pat_chk_reg || |chk_v_reg;
assign pat_errors = pat_errors_reg;
assign pat_first_bad = pat_first_reg;

always_ff @(posedge clk) begin
    chk_v_reg <= {chk_v_reg[2:0], pat_rd_go};
    chk_row_reg[0] <= pat_row_reg;
    chk_be_reg[0] <= pat_be;
    chk_exp_reg[0] <= pat_data;
    chk_row_reg[1] <= chk_row_reg[0];
    chk_be_reg[1] <= chk_be_reg[0];
    chk_exp_reg[1] <= chk_exp_reg[0];
    chk_row_reg[2] <= chk_row_reg[1];
    chk_be_reg[2] <= chk_be_reg[1];
    chk_row_reg[3] <= chk_row_reg[2];

    if (pat_wr_go || pat_rd_go) begin
        pat_row_reg <= pat_row_reg + 1;
        pat_idx_reg <= pat_idx_reg + 1;
        pat_left_reg <= pat_left_reg > 64 ? pat_left_reg - 64 : '0;
        if (pat_left_reg <= 64) begin
            pat_fill_reg <= 1'b0;
            pat_chk_reg <= 1'b0;
        end
    end

    // mem_q_reg belongs to chk_v_reg[1]
    for (int b = 0; b < 64; b++)
        chk_diff_reg[b] <= chk_be_reg[1][b] && mem_q_reg[b*8 +: 8] != chk_exp_reg[1][b*8 +: 8];
    if (chk_v_reg[2] && |chk_diff_reg) begin
        if (pat_errors_reg == 0) pat_first_reg <= chk_row_reg[2];
        pat_errors_reg <= pat_errors_reg + 1;
    end

    if (pat_start && !pat_busy && pat_len != 0) begin
        pat_fill_reg <= !pat_check;
        pat_chk_reg <= pat_check;
        pat_row_reg <= pat_addr[6 +: MEM_AW];
        pat_idx_reg <= '0;
        pat_left_reg <= pat_len;
        pat_seed_reg <= pat_seed;
        pat_errors_reg <= '0;
        pat_first_reg <= '0;
    end
    if (rst) begin
        pat_fill_reg <= 1'b0;
        pat_chk_reg <= 1'b0;
        chk_v_reg <= '0;
    end
end

// ---------------------------------------------------------------------------
// 32-bit access, last in the order
// ---------------------------------------------------------------------------

logic [1:0] host_v_reg = '0;
wire host_wr_go = host_req && host_we && !host_ack && !wr_we_reg && !pat_fill_reg;
wire host_rd_go = host_req && !host_we && !host_ack && host_v_reg == 0 && !rd_port_busy && !pat_chk_reg;
logic       host_ack_reg = 1'b0;
logic [31:0] host_rdata_reg = '0;

assign host_ack = host_ack_reg;
assign host_rdata = host_rdata_reg;

always_ff @(posedge clk) begin
    host_v_reg <= {host_v_reg[0], host_rd_go};
    host_ack_reg <= host_wr_go || host_v_reg[1];
    host_rdata_reg <= mem_q_reg[{host_addr[5:2], 5'd0} +: 32];
    // (also works during a reset, or JTAG would wait forever)
end

always_comb begin
    mem_we = wr_we_reg || pat_fill_reg || host_wr_go;
    if (wr_we_reg) begin
        mem_waddr = wr_waddr_reg;
        mem_wdata = wr_data_reg;
        mem_wbe = wr_be_reg;
    end else if (pat_fill_reg) begin
        mem_waddr = pat_row_reg;
        mem_wdata = pat_data;
        mem_wbe = pat_be;
    end else begin
        mem_waddr = host_addr[6 +: MEM_AW];
        mem_wdata = {16{host_wdata}};
        mem_wbe = 64'hF << {host_addr[5:2], 2'd0};
    end
    mem_raddr = rd_port_busy ? rd_row_reg : pat_chk_reg ? pat_row_reg : host_addr[6 +: MEM_AW];
end

endmodule

`resetall
