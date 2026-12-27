/* SPDX-License-Identifier: GPL */
// telconic: derived from taxi/src/cndm/modules/cndm/cndm.h (modified). Original notices kept below.
/*

Copyright (c) 2025-2026 FPGA Ninja, LLC

Authors:
- Alex Forencich

*/

#ifndef TELCONIC_H
#define TELCONIC_H

#include <linux/etherdevice.h>
#include <linux/ethtool.h>
#include <linux/if_vlan.h>
#include <linux/io.h>
#include <linux/kernel.h>
#include <linux/module.h>
#include <linux/net_tstamp.h>
#include <linux/netdevice.h>
#include <linux/pci.h>
#include <linux/ptp_clock_kernel.h>
#include <net/devlink.h>

#include "telconic_hw.h"

#define TELCONIC_MAX_PORTS 32

/* queue sizes, powers of 2; a CQ holds a completion for every queue entry */
#define TELCONIC_EQ_SIZE 256
#define TELCONIC_SQ_SIZE 256
#define TELCONIC_RQ_SIZE 1024

struct telconic_irq {
	int index;
	int irqn;
	char name[40];
	struct atomic_notifier_head nh;
};

struct telconic_dev {
	struct pci_dev *pdev;
	struct device *dev;

	unsigned int id;
	char name[24];

	int irq_count;
	struct telconic_irq *irq;

	struct net_device *ndev[TELCONIC_MAX_PORTS];

	void __iomem *hw_addr;
	resource_size_t hw_size;

	struct mutex mbox_lock; /* one mailbox command at a time */
	bool mbox_dead;

	u32 port_count;
	u32 wq_count; /* per port, SQs and RQs */
	u32 cq_count; /* per port, CQs and EQs */

	struct ptp_clock *ptp_clock;
	struct ptp_clock_info ptp_clock_info;
	u64 ptp_nom_period;
	spinlock_t ptp_lock; /* snapshot registers */
	atomic_t ptp_step_cnt; /* clock was set, cached seconds are stale */

	/* FW ID */
	u32 fpga_id;
	u32 fw_id;
	u32 fw_ver;
	u32 board_id;
	u32 board_ver;
	u32 build_date;
	u32 git_hash;
	u32 release_info;
	char build_date_str[32];
};

struct telconic_tx_info {
	struct sk_buff *skb;
	dma_addr_t dma_addr;
	u32 len;
	bool ts_requested;
};

struct telconic_rx_info {
	struct page *page;
	dma_addr_t dma_addr;
};

/* send or receive queue */
struct telconic_ring {
	/* written on enqueue */
	u32 prod_ptr;

	/* written from completion */
	u32 cons_ptr ____cacheline_aligned_in_smp;
	u64 ts_s;
	unsigned long ts_jiffies;
	int ts_step_cnt;
	bool ts_valid;

	/* mostly constant */
	u32 size ____cacheline_aligned_in_smp;
	u32 size_mask;

	size_t buf_size;
	struct telconic_desc *buf;
	dma_addr_t buf_dma_addr;

	union {
		struct telconic_tx_info *tx_info;
		struct telconic_rx_info *rx_info;
	};

	struct telconic_priv *priv;
	struct netdev_queue *tx_queue;
	struct telconic_cq *cq;
	int qn; /* -1 if not created */

	void __iomem *db_addr;
};

struct telconic_cq {
	u32 cons_ptr;

	u32 size;
	u32 size_mask;

	size_t buf_size;
	struct telconic_cpl *buf;
	dma_addr_t buf_dma_addr;

	struct telconic_priv *priv;
	struct napi_struct napi;
	int cqn; /* -1 if not created */

	struct telconic_ring *ring;
	struct telconic_eq *eq;

	void __iomem *db_addr;
};

struct telconic_eq {
	u32 cons_ptr;

	u32 size;
	u32 size_mask;

	size_t buf_size;
	struct telconic_event *buf;
	dma_addr_t buf_dma_addr;

	struct telconic_priv *priv;
	int eqn; /* -1 if not created */

	struct telconic_irq *irq;
	struct notifier_block irq_nb;

	struct xarray cq_table;

	void __iomem *db_addr;
};

struct telconic_priv {
	struct device *dev;
	struct net_device *ndev;
	struct telconic_dev *tdev;

	void __iomem *port_addr;

	struct kernel_hwtstamp_config hwts_config;

	struct telconic_eq *eq;
	struct telconic_ring *txq;
	struct telconic_ring *rxq;

	/* hardware counters, extended to 64 bits */
	spinlock_t cnt_lock;
	u32 cnt_last[TELCONIC_CNT_N];
	u64 cnt[TELCONIC_CNT_N];
};

/* telconic_cmd.c */
int telconic_exec_cmd(struct telconic_dev *tdev, const void *cmd, void *rsp);
int telconic_create_queue(struct telconic_dev *tdev, u16 opcode, int port, u32 qn2,
			  u32 size, dma_addr_t addr, int *qn, void __iomem **db_addr);
int telconic_reset_queues(struct telconic_dev *tdev);
void telconic_destroy_queue(struct telconic_dev *tdev, u16 opcode, int port, int qn);

/* telconic_devlink.c */
struct devlink *telconic_devlink_alloc(struct device *dev);

/* telconic_irq.c */
int telconic_irq_init(struct telconic_dev *tdev);
void telconic_irq_deinit(struct telconic_dev *tdev);

/* telconic_netdev.c */
struct net_device *telconic_create_netdev(struct telconic_dev *tdev, int port);
void telconic_destroy_netdev(struct net_device *ndev);

/* telconic_ethtool.c */
extern const struct ethtool_ops telconic_ethtool_ops;

/* telconic_stats.c */
void telconic_update_counters(struct telconic_priv *priv, bool discard);
void telconic_get_stats64(struct net_device *ndev, struct rtnl_link_stats64 *stats);

/* telconic_ptp.c */
ktime_t telconic_read_cpl_ts(struct telconic_ring *ring, const struct telconic_cpl *cpl);
void telconic_register_phc(struct telconic_dev *tdev);
void telconic_unregister_phc(struct telconic_dev *tdev);

/* telconic_eq.c */
struct telconic_eq *telconic_create_eq(struct telconic_priv *priv, struct telconic_irq *irq,
				       u32 size);
void telconic_destroy_eq(struct telconic_eq *eq);

/* telconic_cq.c */
struct telconic_cq *telconic_create_cq(struct telconic_priv *priv, struct telconic_eq *eq,
				       u32 size);
void telconic_destroy_cq(struct telconic_cq *cq);
void telconic_cq_write_cons_ptr(const struct telconic_cq *cq);
void telconic_cq_write_cons_ptr_arm(const struct telconic_cq *cq);

/* next completion, or NULL if the hardware has not written it yet */
static inline const struct telconic_cpl *telconic_cq_peek(const struct telconic_cq *cq)
{
	const struct telconic_cpl *cpl = &cq->buf[cq->cons_ptr & cq->size_mask];

	if (!!(READ_ONCE(cpl->phase) & TELCONIC_PHASE) == !!(cq->cons_ptr & cq->size))
		return NULL;

	/* read the rest of the entry after the phase bit */
	dma_rmb();
	return cpl;
}

/* telconic_sq.c */
struct telconic_ring *telconic_create_sq(struct telconic_priv *priv, struct telconic_cq *cq,
					 u32 size);
void telconic_destroy_sq(struct telconic_ring *sq);
void telconic_drain_sq(struct telconic_ring *sq);
int telconic_poll_tx_cq(struct napi_struct *napi, int budget);
netdev_tx_t telconic_start_xmit(struct sk_buff *skb, struct net_device *ndev);

/* telconic_rq.c */
struct telconic_ring *telconic_create_rq(struct telconic_priv *priv, struct telconic_cq *cq,
					 u32 size);
void telconic_destroy_rq(struct telconic_ring *rq);
int telconic_refill_rx_buffers(struct telconic_ring *rq);
int telconic_poll_rx_cq(struct napi_struct *napi, int budget);

#endif
