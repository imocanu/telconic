// SPDX-License-Identifier: GPL
// telconic: derived from taxi/src/cndm/modules/cndm/cndm_ptp.c (modified). Original notices kept below.
/*

Copyright (c) 2025 FPGA Ninja, LLC

Authors:
- Alex Forencich

*/

#include "telconic.h"

#include <linux/delay.h>

/* offsets up to this are applied without reading the clock first */
#define PTP_MAX_OFFSET_NS 536000000

/* limit for the frequency adjustment, in parts per billion */
#define PTP_MAX_ADJ_PPB 100000000

/* read the seconds again before the 8 bits in a completion become ambiguous */
#define PTP_SEC_CACHE_TIME (32 * HZ)

/* a step reaches the registers and the timestamps in about 10 us */
static void telconic_ptp_stepped(struct telconic_dev *tdev)
{
	usleep_range(50, 100);
	atomic_inc(&tdev->ptp_step_cnt);
}

static u64 telconic_read_ptp_sec(struct telconic_dev *tdev)
{
	u32 hi, lo;

	hi = ioread32(tdev->hw_addr + TELCONIC_REG_PTP_CUR_SEC_H);
	lo = ioread32(tdev->hw_addr + TELCONIC_REG_PTP_CUR_SEC_L);
	return (u64)hi << 32 | lo;
}

/*
 * Completions carry the low 8 bits of the seconds. The rest comes from the
 * clock, at most 128 seconds away from the timestamp in either direction.
 */
ktime_t telconic_read_cpl_ts(struct telconic_ring *ring, const struct telconic_cpl *cpl)
{
	struct telconic_dev *tdev = ring->priv->tdev;
	int step_cnt = atomic_read(&tdev->ptp_step_cnt);

	if (unlikely(!ring->ts_valid || ring->ts_step_cnt != step_cnt ||
		     time_after(jiffies, ring->ts_jiffies + PTP_SEC_CACHE_TIME))) {
		ring->ts_s = telconic_read_ptp_sec(tdev);
		ring->ts_jiffies = jiffies;
		ring->ts_step_cnt = step_cnt;
		ring->ts_valid = true;
	}

	return ktime_set(ring->ts_s + (s8)(cpl->ts_s - (u8)ring->ts_s), le32_to_cpu(cpl->ts_ns));
}

static int telconic_phc_adjfine(struct ptp_clock_info *ptp, long scaled_ppm)
{
	struct telconic_dev *tdev = container_of(ptp, struct telconic_dev, ptp_clock_info);
	struct telconic_cmd_ptp cmd = {};
	struct telconic_cmd_ptp rsp;

	cmd.hdr.opcode = cpu_to_le16(TELCONIC_CMD_OP_PTP);
	cmd.hdr.flags = cpu_to_le32(TELCONIC_CMD_PTP_FLG_SET_PERIOD);
	cmd.period = cpu_to_le64(adjust_by_scaled_ppm(tdev->ptp_nom_period, scaled_ppm));

	return telconic_exec_cmd(tdev, &cmd, &rsp);
}

static int telconic_phc_gettimex(struct ptp_clock_info *ptp, struct timespec64 *ts,
				 struct ptp_system_timestamp *sts)
{
	struct telconic_dev *tdev = container_of(ptp, struct telconic_dev, ptp_clock_info);
	unsigned long flags;
	u32 lo;

	spin_lock_irqsave(&tdev->ptp_lock, flags);
	ptp_read_system_prets(sts);
	ioread32(tdev->hw_addr + TELCONIC_REG_PTP_SNAP_FNS);
	ptp_read_system_postts(sts);
	ts->tv_nsec = ioread32(tdev->hw_addr + TELCONIC_REG_PTP_SNAP_NS);
	lo = ioread32(tdev->hw_addr + TELCONIC_REG_PTP_SNAP_SEC_L);
	ts->tv_sec = (u64)ioread32(tdev->hw_addr + TELCONIC_REG_PTP_SNAP_SEC_H) << 32 | lo;
	spin_unlock_irqrestore(&tdev->ptp_lock, flags);

	return 0;
}

static int telconic_phc_settime(struct ptp_clock_info *ptp, const struct timespec64 *ts)
{
	struct telconic_dev *tdev = container_of(ptp, struct telconic_dev, ptp_clock_info);
	struct telconic_cmd_ptp cmd = {};
	struct telconic_cmd_ptp rsp;
	int ret;

	cmd.hdr.opcode = cpu_to_le16(TELCONIC_CMD_OP_PTP);
	cmd.hdr.flags = cpu_to_le32(TELCONIC_CMD_PTP_FLG_SET_TOD);
	cmd.tod_ns = cpu_to_le32(ts->tv_nsec);
	cmd.tod_sec = cpu_to_le64(ts->tv_sec);

	ret = telconic_exec_cmd(tdev, &cmd, &rsp);
	telconic_ptp_stepped(tdev);
	return ret;
}

static int telconic_phc_adjtime(struct ptp_clock_info *ptp, s64 delta)
{
	struct telconic_dev *tdev = container_of(ptp, struct telconic_dev, ptp_clock_info);
	struct telconic_cmd_ptp cmd = {};
	struct telconic_cmd_ptp rsp;
	struct timespec64 ts;
	int ret;

	if (delta > PTP_MAX_OFFSET_NS || delta < -PTP_MAX_OFFSET_NS) {
		/* a step this large does not need to be exact */
		telconic_phc_gettimex(ptp, &ts, NULL);
		ts = timespec64_add(ts, ns_to_timespec64(delta));
		return telconic_phc_settime(ptp, &ts);
	}

	cmd.hdr.opcode = cpu_to_le16(TELCONIC_CMD_OP_PTP);
	cmd.hdr.flags = cpu_to_le32(TELCONIC_CMD_PTP_FLG_OFFSET_TOD);
	cmd.tod_ns = cpu_to_le32((u32)(s32)delta);

	ret = telconic_exec_cmd(tdev, &cmd, &rsp);
	telconic_ptp_stepped(tdev);
	return ret;
}

/* The device works without a clock, so errors are only reported */
void telconic_register_phc(struct telconic_dev *tdev)
{
	struct ptp_clock_info *info = &tdev->ptp_clock_info;
	struct telconic_cmd_ptp cmd = {};
	struct telconic_cmd_ptp rsp;
	struct ptp_clock *clock;
	struct timespec64 ts;

	cmd.hdr.opcode = cpu_to_le16(TELCONIC_CMD_OP_PTP);

	if (telconic_exec_cmd(tdev, &cmd, &rsp) || !rsp.nom_period) {
		dev_info(tdev->dev, "no PTP clock\n");
		return;
	}

	tdev->ptp_nom_period = le64_to_cpu(rsp.nom_period);

	info->owner = THIS_MODULE;
	snprintf(info->name, sizeof(info->name), "%s_phc", tdev->name);
	info->max_adj = PTP_MAX_ADJ_PPB;
	info->adjfine = telconic_phc_adjfine;
	info->adjtime = telconic_phc_adjtime;
	info->gettimex64 = telconic_phc_gettimex;
	info->settime64 = telconic_phc_settime;

	/* start from the system time (TAI, as PTP uses) */
	ts = ktime_to_timespec64(ktime_get_clocktai());
	telconic_phc_settime(info, &ts);

	clock = ptp_clock_register(info, tdev->dev);
	if (IS_ERR_OR_NULL(clock)) {
		dev_err(tdev->dev, "failed to register PTP clock\n");
		return;
	}

	tdev->ptp_clock = clock;
}

void telconic_unregister_phc(struct telconic_dev *tdev)
{
	if (tdev->ptp_clock)
		ptp_clock_unregister(tdev->ptp_clock);
	tdev->ptp_clock = NULL;
}
