/* SPDX-License-Identifier: GPL */
// telconic: derived from taxi/src/cndm/modules/cndm/cndm_hw.h (modified). Original notices kept below.
/*

Copyright (c) 2025 FPGA Ninja, LLC

Authors:
- Alex Forencich

*/

#ifndef TELCONIC_HW_H
#define TELCONIC_HW_H

#include <linux/types.h>

/* PCI IDs, set in boards/<board>/ip */
#define TELCONIC_PCI_VENDOR_ID 0x1234
#define TELCONIC_PCI_DEVICE_ID 0xC001

/* Registers in BAR 0 */
#define TELCONIC_REG_MBOX_CTRL 0x0200
#define TELCONIC_MBOX_BUSY     0x00000001

#define TELCONIC_REG_PTP_CUR_SEC_L  0x0308
#define TELCONIC_REG_PTP_CUR_SEC_H  0x030C
/* reading SNAP_FNS latches the time for the registers after it */
#define TELCONIC_REG_PTP_SNAP_FNS   0x0320
#define TELCONIC_REG_PTP_SNAP_NS    0x0324
#define TELCONIC_REG_PTP_SNAP_SEC_L 0x0328
#define TELCONIC_REG_PTP_SNAP_SEC_H 0x032C

#define TELCONIC_REG_MBOX_CMD 0x10000
#define TELCONIC_REG_MBOX_RSP 0x10040

/* one 64 KB window per port */
#define TELCONIC_REG_PORT(p) (0x20000 + (p) * 0x10000)

/* drop and error counters in the port window, see telconic_nic_drop_cnt.sv */
#define TELCONIC_PORT_REG_CNT(k)   (0x8000 + (k) * 4)
#define TELCONIC_PORT_REG_FEATURES 0x8080

#define TELCONIC_PORT_FEATURE_RX_CSUM 0x00000001
#define TELCONIC_PORT_FEATURE_TX_CSUM 0x00000002

enum {
	TELCONIC_CNT_RX_OVERFLOW,
	TELCONIC_CNT_RX_BAD_FRAME,
	TELCONIC_CNT_RX_NO_DESC,
	TELCONIC_CNT_RX_OVERSIZE,
	TELCONIC_CNT_RX_BUF_SHORT,
	TELCONIC_CNT_TX_OVERSIZE,
	TELCONIC_CNT_CPL_DROP,
	TELCONIC_CNT_EVENT_DROP,
	TELCONIC_CNT_DMA_RD_ERR,
	TELCONIC_CNT_DMA_WR_ERR,
	TELCONIC_CNT_N
};

/* packet buffer per frame in the FPGA; longer frames are truncated */
#define TELCONIC_MAX_FRAME 4096

/* Commands */
#define TELCONIC_CMD_OP_CFG        0x0100
#define TELCONIC_CMD_OP_PTP        0x0190

#define TELCONIC_CMD_OP_CREATE_EQ  0x0200
#define TELCONIC_CMD_OP_DESTROY_EQ 0x0203
#define TELCONIC_CMD_OP_CREATE_CQ  0x0210
#define TELCONIC_CMD_OP_DESTROY_CQ 0x0213
#define TELCONIC_CMD_OP_CREATE_SQ  0x0220
#define TELCONIC_CMD_OP_DESTROY_SQ 0x0223
#define TELCONIC_CMD_OP_CREATE_RQ  0x0230
#define TELCONIC_CMD_OP_DESTROY_RQ 0x0233

/* every command and response is 64 bytes and starts like this */
struct telconic_cmd_hdr {
	__le16 rsvd;
	union {
		__le16 opcode;
		__le16 status;
	};
	__le32 flags;
};

#define TELCONIC_CMD_SIZE 64

struct telconic_cmd_cfg {
	struct telconic_cmd_hdr hdr;
	__le16 cfg_page;
	__le16 cfg_page_max;
	__le32 cmd_ver;

	__le32 fw_ver;
	__u8 port_count;
	__u8 rsvd2[3];
	__le32 rsvd3[2];

	union {
		struct {
			/* Page 0: FW ID */
			__le32 fpga_id;
			__le32 fw_id;
			__le32 fw_ver;
			__le32 board_id;
			__le32 board_ver;
			__le32 build_date;
			__le32 git_hash;
			__le32 release_info;
		} p0;
		struct {
			/* Page 1: HW config */
			__le16 port_count;
			__le16 rsvd1;
			__le32 rsvd2[3];
			__le16 sys_clk_per_ns_den;
			__le16 sys_clk_per_ns_num;
			__le16 ptp_clk_per_ns_den;
			__le16 ptp_clk_per_ns_num;
			__le32 rsvd3[2];
		} p1;
		struct {
			/* Page 2: Resources */
			__u8 log_max_eq;
			__u8 log_max_eq_sz;
			__u8 eq_pool;
			__u8 eqe_ver;
			__u8 log_max_cq;
			__u8 log_max_cq_sz;
			__u8 cq_pool;
			__u8 cqe_ver;
			__u8 log_max_sq;
			__u8 log_max_sq_sz;
			__u8 sq_pool;
			__u8 sqe_ver;
			__u8 log_max_rq;
			__u8 log_max_rq_sz;
			__u8 rq_pool;
			__u8 rqe_ver;
			__le32 rsvd[4];
		} p2;
	};
};

#define TELCONIC_CMD_PTP_FLG_SET_TOD    0x00000001
#define TELCONIC_CMD_PTP_FLG_OFFSET_TOD 0x00000002
#define TELCONIC_CMD_PTP_FLG_SET_PERIOD 0x00000080

struct telconic_cmd_ptp {
	struct telconic_cmd_hdr hdr;
	__le32 fns;
	__le32 tod_ns;

	__le64 tod_sec;
	__le64 rel_ns;

	__le64 ptm;
	__le64 nom_period;

	__le64 period;
	__le32 rsvd2[2];
};

/* qn2 of CREATE_CQ: the CQ raises interrupts itself, without an EQ */
#define TELCONIC_CQ_DEST_IRQ 0x80000000

struct telconic_cmd_queue {
	struct telconic_cmd_hdr hdr;
	__le32 port;
	__le32 qn;

	__le32 qn2;
	__le32 pd;
	__le32 size;
	__le32 dboffs;

	__le64 ptr1;
	__le64 ptr2;

	__le32 prod;
	__le32 cons;
	__le32 dw14;
	__le32 dw15;
};

/* Doorbells: 16-bit pointer; EQ and CQ doorbells can also arm the queue */
#define TELCONIC_DB_ARM 0x80000000

/* Every queue entry is 16 bytes */
#define TELCONIC_QE_SIZE 16

/* TX checksum command, see telconic_nic_tx_csum.sv */
#define TELCONIC_TX_CSUM_EN         0x8000
#define TELCONIC_TX_CSUM_OFFSET(x)  ((x) << 8)
#define TELCONIC_TX_CSUM_OFFSET_MAX 127
#define TELCONIC_TX_CSUM_START_MAX  255

struct telconic_desc {
	__le16 rsvd;
	__le16 csum_cmd; /* TX only */
	__le32 len;
	__le64 addr;
};

#define TELCONIC_CPL_CSUM_VALID 0x0001

/* top bit of the last byte toggles each time the queue wraps */
#define TELCONIC_PHASE 0x80

struct telconic_cpl {
	__le16 flags; /* RX only */
	__le16 csum;  /* RX only: sum of the frame after the Ethernet header */
	__le32 len;
	__le32 ts_ns;
	__le16 ts_fns;
	__u8 ts_s;
	__u8 phase;
};

#define TELCONIC_EVENT_TYPE_CPL 0x0000

struct telconic_event {
	__le16 rsvd0;
	__le16 type;
	__le32 source;
	__le32 rsvd1;
	__u8 rsvd2[3];
	__u8 phase;
};

#endif
