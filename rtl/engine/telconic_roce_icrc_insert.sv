// SPDX-License-Identifier: CERN-OHL-S-2.0
/*
 * telconic: append the ICRC to transmitted RoCEv2 packets (clk)
 *
 * Beats pass through while the CRC follows them, 16 bytes per cycle
 * (32 Gbit/s at 250 MHz); only the last beat waits for the result. The output
 * may be stalled at any time. Packets are a multiple of 4 bytes long.
 */

`resetall
`timescale 1ns / 1ps
`default_nettype none

module telconic_roce_icrc_insert
(
    input  wire logic           clk,
    input  wire logic           rst,

    input  wire logic [511:0]   s_tdata,
    input  wire logic [63:0]    s_tkeep,
    input  wire logic           s_tlast,
    input  wire logic           s_tvalid,
    output wire logic           s_tready,

    output wire logic [511:0]   m_tdata,
    output wire logic [63:0]    m_tkeep,
    output wire logic           m_tlast,
    output wire logic           m_tvalid,
    input  wire logic           m_tready
);

import telconic_icrc_pkg::*;

typedef enum logic [1:0] {
    ST_RUN,
    ST_LAST,    // last beat: wait for the CRC
    ST_EXTRA    // the last beat was full: the ICRC gets its own
} state_t;

state_t       state_reg = ST_RUN;

logic [511:0] sh_data_reg = '0;     // what the CRC still has to cover
logic [4:0]   sh_cnt_reg = '0;      // in words
logic         first_reg = 1'b1;
logic [31:0]  crc_reg = ICRC_SEED;

logic [511:0] hold_data_reg = '0;
logic [4:0]   hold_words_reg = '0;

logic [511:0] m_tdata_reg = '0;
logic [63:0]  m_tkeep_reg = '0;
logic         m_tlast_reg = 1'b0;
logic         m_tvalid_reg = 1'b0;

wire out_free = !m_tvalid_reg || m_tready;

// a full beat takes four cycles, so the next one can load in the fourth
assign s_tready = state_reg == ST_RUN && (sh_cnt_reg == 0 || sh_cnt_reg == 4) && out_free;

assign m_tdata  = m_tdata_reg;
assign m_tkeep  = m_tkeep_reg;
assign m_tlast  = m_tlast_reg;
assign m_tvalid = m_tvalid_reg;

logic [4:0] in_words;

always_comb begin
    in_words = '0;
    for (int i = 0; i < 16; i++) begin
        in_words = in_words + 5'(s_tkeep[i*4]);
    end
end

always_ff @(posedge clk) begin
    if (m_tready) begin
        m_tvalid_reg <= 1'b0;
    end

    if (sh_cnt_reg >= 4) begin
        crc_reg <= icrc_128(crc_reg, sh_data_reg[127:0]);
        sh_data_reg <= sh_data_reg >> 128;
        sh_cnt_reg <= sh_cnt_reg - 4;
    end else if (sh_cnt_reg != 0) begin
        crc_reg <= icrc_32(crc_reg, sh_data_reg[31:0]);
        sh_data_reg <= sh_data_reg >> 32;
        sh_cnt_reg <= sh_cnt_reg - 1;
    end

    case (state_reg)
        ST_RUN: begin
            if (s_tvalid && s_tready) begin
                sh_data_reg <= s_tdata | (first_reg ? icrc_mask(s_tdata) : '0);
                sh_cnt_reg <= in_words;
                first_reg <= s_tlast;
                if (first_reg) begin
                    crc_reg <= ICRC_SEED;
                end

                hold_data_reg <= s_tdata;
                hold_words_reg <= in_words;

                if (s_tlast) begin
                    state_reg <= ST_LAST;
                end else begin
                    m_tdata_reg <= s_tdata;
                    m_tkeep_reg <= '1;
                    m_tlast_reg <= 1'b0;
                    m_tvalid_reg <= 1'b1;
                end
            end
        end
        ST_LAST: begin
            if (sh_cnt_reg == 0 && out_free) begin
                for (int i = 0; i < 16; i++) begin
                    m_tdata_reg[i*32 +: 32] <= i < int'(hold_words_reg) ? hold_data_reg[i*32 +: 32]
                            : i == int'(hold_words_reg) ? ~crc_reg : 32'd0;
                    m_tkeep_reg[i*4 +: 4] <= {4{i <= int'(hold_words_reg)}};
                end
                m_tlast_reg <= !hold_words_reg[4];
                m_tvalid_reg <= 1'b1;
                state_reg <= hold_words_reg[4] ? ST_EXTRA : ST_RUN;
            end
        end
        ST_EXTRA: begin
            if (out_free) begin
                m_tdata_reg <= 512'(~crc_reg);
                m_tkeep_reg <= 64'hF;
                m_tlast_reg <= 1'b1;
                m_tvalid_reg <= 1'b1;
                state_reg <= ST_RUN;
            end
        end
        default: begin
            state_reg <= ST_RUN;
        end
    endcase

    if (rst) begin
        state_reg <= ST_RUN;
        sh_cnt_reg <= '0;
        first_reg <= 1'b1;
        m_tvalid_reg <= 1'b0;
    end
end

endmodule

`resetall
