// SPDX-License-Identifier: GPL
// telconic: derived from taxi/src/cndm/modules/cndm/cndm_cmd.c (modified). Original notices kept below.
/*

Copyright (c) 2026 FPGA Ninja, LLC

Authors:
- Alex Forencich

*/

#include "telconic.h"

#include <linux/delay.h>
#include <linux/iopoll.h>

#define MBOX_POLL_US 10
#define MBOX_TIMEOUT_US 1000000

/*
 * Run one command. cmd and rsp are TELCONIC_CMD_SIZE bytes, little endian.
 * Returns 0 only if the hardware also reports success. May sleep.
 */
int telconic_exec_cmd(struct telconic_dev *tdev, const void *cmd, void *rsp)
{
	const __le32 *cmd_dw = cmd;
	const struct telconic_cmd_hdr *cmd_hdr = cmd;
	const struct telconic_cmd_hdr *rsp_hdr = rsp;
	__le32 *rsp_dw = rsp;
	u16 status;
	int ret;
	u32 val;
	int k;

	mutex_lock(&tdev->mbox_lock);

	if (tdev->mbox_dead) {
		ret = -EIO;
		goto out;
	}

	for (k = 0; k < TELCONIC_CMD_SIZE / 4; k++)
		iowrite32(le32_to_cpu(cmd_dw[k]), tdev->hw_addr + TELCONIC_REG_MBOX_CMD + k * 4);

	/* PCIe keeps writes in order, so the command is complete before the start */
	iowrite32(TELCONIC_MBOX_BUSY, tdev->hw_addr + TELCONIC_REG_MBOX_CTRL);

	ret = read_poll_timeout(ioread32, val, !(val & TELCONIC_MBOX_BUSY),
				MBOX_POLL_US, MBOX_TIMEOUT_US, false,
				tdev->hw_addr + TELCONIC_REG_MBOX_CTRL);
	if (ret) {
		/* the mailbox is in an unknown state, or the device is gone */
		dev_err(tdev->dev, "command 0x%04x timed out\n", le16_to_cpu(cmd_hdr->opcode));
		tdev->mbox_dead = true;
		goto out;
	}

	for (k = 0; k < TELCONIC_CMD_SIZE / 4; k++)
		rsp_dw[k] = cpu_to_le32(ioread32(tdev->hw_addr + TELCONIC_REG_MBOX_RSP + k * 4));

	status = le16_to_cpu(rsp_hdr->status);
	if (status) {
		dev_dbg(tdev->dev, "command 0x%04x failed with status %d\n",
			le16_to_cpu(cmd_hdr->opcode), status);
		ret = -EIO;
	}

out:
	mutex_unlock(&tdev->mbox_lock);
	return ret;
}

int telconic_create_queue(struct telconic_dev *tdev, u16 opcode, int port, u32 qn2,
			  u32 size, dma_addr_t addr, int *qn, void __iomem **db_addr)
{
	struct telconic_cmd_queue cmd = {};
	struct telconic_cmd_queue rsp;
	u32 dboffs;
	int ret;

	cmd.hdr.opcode = cpu_to_le16(opcode);
	cmd.port = cpu_to_le32(port);
	cmd.qn2 = cpu_to_le32(qn2);
	cmd.size = cpu_to_le32(ilog2(size));
	cmd.ptr1 = cpu_to_le64(addr);

	ret = telconic_exec_cmd(tdev, &cmd, &rsp);
	if (ret)
		return ret;

	dboffs = le32_to_cpu(rsp.dboffs);
	if (!dboffs || dboffs > tdev->hw_size - 4)
		return -EIO;

	*qn = le32_to_cpu(rsp.qn);
	*db_addr = tdev->hw_addr + dboffs;

	return 0;
}

/*
 * Disable a queue and wait until the hardware no longer uses its memory.
 *
 * The hardware stops fetching new entries at once, but up to 8 packets or
 * completions per direction can be in flight, and it does not report when
 * they are done. They take microseconds; the register read then flushes the
 * last PCIe writes to memory.
 */
void telconic_destroy_queue(struct telconic_dev *tdev, u16 opcode, int port, int qn)
{
	struct telconic_cmd_queue cmd = {};
	struct telconic_cmd_queue rsp;

	cmd.hdr.opcode = cpu_to_le16(opcode);
	cmd.port = cpu_to_le32(port);
	cmd.qn = cpu_to_le32(qn);

	if (telconic_exec_cmd(tdev, &cmd, &rsp)) {
		/* stop all DMA rather than let it hit freed memory */
		dev_err(tdev->dev, "failed to disable queue %d, disabling DMA\n", qn);
		pci_clear_master(tdev->pdev);
	}

	usleep_range(1000, 2000);
	ioread32(tdev->hw_addr + TELCONIC_REG_MBOX_CTRL);
}

/*
 * Disable every queue. After a crash, a kexec or a failed mailbox, the card
 * can still have queues that point to memory of the previous owner. Must run
 * before bus mastering is enabled.
 */
int telconic_reset_queues(struct telconic_dev *tdev)
{
	struct telconic_cmd_queue cmd = {};
	struct telconic_cmd_queue rsp;
	int port, k;
	int ret;

	for (port = 0; port < tdev->port_count; port++) {
		cmd.port = cpu_to_le32(port);

		/* SQs and RQs share one table, CQs and EQs the other */
		for (k = 0; k < tdev->wq_count + tdev->cq_count; k++) {
			bool wq = k < tdev->wq_count;

			cmd.hdr.opcode = cpu_to_le16(wq ? TELCONIC_CMD_OP_DESTROY_RQ :
							  TELCONIC_CMD_OP_DESTROY_CQ);
			cmd.qn = cpu_to_le32(wq ? k : k - tdev->wq_count);

			ret = telconic_exec_cmd(tdev, &cmd, &rsp);
			if (ret)
				return ret;
		}
	}

	/* as in telconic_destroy_queue() */
	usleep_range(1000, 2000);
	ioread32(tdev->hw_addr + TELCONIC_REG_MBOX_CTRL);

	return 0;
}
