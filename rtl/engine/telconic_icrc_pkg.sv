// SPDX-License-Identifier: CERN-OHL-S-2.0
/*
 * telconic: RoCEv2 ICRC (IBA annex A17) for packets on a 512-bit bus
 *
 * CRC-32 over 8 bytes of ones, then the packet from the IP header on, with the
 * fields that switches may change replaced by ones (IPv4 without options: TOS,
 * TTL, IP and UDP checksum; IPv6 without extension headers: traffic class, flow
 * label, hop limit, UDP checksum; both: BTH resv8a). The inverted CRC is sent least
 * significant byte first.
 */

`timescale 1ns / 1ps

package telconic_icrc_pkg;

    // CRC register after the 8 bytes of ones
    localparam logic [31:0] ICRC_SEED = 32'hDEBB20E3;
    // CRC register after a good packet and its ICRC
    localparam logic [31:0] ICRC_GOOD = 32'hDEBB20E3;

    function automatic logic [31:0] icrc_128(input logic [31:0] crc, input logic [127:0] d);
        for (int i = 0; i < 128; i++) begin
            crc = (crc >> 1) ^ ((crc[0] ^ d[i]) ? 32'hEDB88320 : 32'd0);
        end
        return crc;
    endfunction

    function automatic logic [31:0] icrc_32(input logic [31:0] crc, input logic [31:0] d);
        for (int i = 0; i < 32; i++) begin
            crc = (crc >> 1) ^ ((crc[0] ^ d[i]) ? 32'hEDB88320 : 32'd0);
        end
        return crc;
    endfunction

    // bits of the first beat that count as ones
    // IPv4: bytes 1, 8, 10, 11, 26, 27, 32
    localparam logic [511:0] ICRC_MASK_V4 = (512'hFF << (1*8)) | (512'hFF << (8*8))
            | (512'hFFFF << (10*8)) | (512'hFFFF << (26*8)) | (512'hFF << (32*8));
    // IPv6: bytes 0 (low half), 1, 2, 3, 7, 46, 47, 52
    localparam logic [511:0] ICRC_MASK_V6 = 512'hFFFFFF0F | (512'hFF << (7*8))
            | (512'hFFFF << (46*8)) | (512'hFF << (52*8));

    // by the IP version of the packet
    function automatic logic [511:0] icrc_mask(input logic [511:0] d);
        return d[7:4] == 4'd6 ? ICRC_MASK_V6 : ICRC_MASK_V4;
    endfunction

endpackage
