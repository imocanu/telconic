// SPDX-License-Identifier: GPL
// telconic: derived from taxi/src/cndm/modules/cndm/cndm_sq.c (modified). Original notices kept below.
/*

Copyright (c) 2025-2026 FPGA Ninja, LLC

Authors:
- Alex Forencich

*/

#include "telconic.h"

#include <linux/delay.h>

static bool telconic_sq_full(const struct telconic_ring *sq)
{
	return sq->prod_ptr - READ_ONCE(sq->cons_ptr) >= sq->size;
}

struct telconic_ring *telconic_create_sq(struct telconic_priv *priv, struct telconic_cq *cq,
					 u32 size)
{
	struct telconic_ring *sq;
	int ret;

	sq = kzalloc(sizeof(*sq), GFP_KERNEL);
	if (!sq)
		return ERR_PTR(-ENOMEM);

	sq->priv = priv;
	sq->cq = cq;
	sq->qn = -1;
	sq->size = size;
	sq->size_mask = size - 1;
	sq->tx_queue = netdev_get_tx_queue(priv->ndev, 0);

	sq->tx_info = kvcalloc(size, sizeof(*sq->tx_info), GFP_KERNEL);
	if (!sq->tx_info) {
		ret = -ENOMEM;
		goto fail;
	}

	sq->buf_size = size * TELCONIC_QE_SIZE;
	sq->buf = dma_alloc_coherent(priv->dev, sq->buf_size, &sq->buf_dma_addr, GFP_KERNEL);
	if (!sq->buf) {
		ret = -ENOMEM;
		goto fail;
	}

	ret = telconic_create_queue(priv->tdev, TELCONIC_CMD_OP_CREATE_SQ, priv->ndev->dev_port,
				    cq->cqn, size, sq->buf_dma_addr, &sq->qn, &sq->db_addr);
	if (ret) {
		netdev_err(priv->ndev, "failed to create SQ\n");
		goto fail;
	}

	return sq;

fail:
	telconic_destroy_sq(sq);
	return ERR_PTR(ret);
}

static void telconic_free_tx_desc(struct telconic_ring *sq, u32 index, int napi_budget)
{
	struct telconic_tx_info *tx_info = &sq->tx_info[index];

	dma_unmap_single(sq->priv->dev, tx_info->dma_addr, tx_info->len, DMA_TO_DEVICE);
	napi_consume_skb(tx_info->skb, napi_budget);
	tx_info->skb = NULL;
}

/* Wait until every packet is sent; the queue must be stopped, NAPI running */
void telconic_drain_sq(struct telconic_ring *sq)
{
	int k;

	for (k = 0; k < 100; k++) {
		if (READ_ONCE(sq->cons_ptr) == sq->prod_ptr)
			return;
		usleep_range(1000, 2000);
	}

	netdev_warn(sq->priv->ndev, "%u packets not sent\n",
		    sq->prod_ptr - READ_ONCE(sq->cons_ptr));
}

/* NAPI must be disabled */
void telconic_destroy_sq(struct telconic_ring *sq)
{
	struct telconic_priv *priv = sq->priv;

	if (sq->qn != -1)
		telconic_destroy_queue(priv->tdev, TELCONIC_CMD_OP_DESTROY_SQ,
				       priv->ndev->dev_port, sq->qn);

	for (; sq->cons_ptr != sq->prod_ptr; sq->cons_ptr++)
		telconic_free_tx_desc(sq, sq->cons_ptr & sq->size_mask, 0);

	if (sq->buf)
		dma_free_coherent(priv->dev, sq->buf_size, sq->buf, sq->buf_dma_addr);

	kvfree(sq->tx_info);
	kfree(sq);
}

static int telconic_process_tx_cq(struct telconic_cq *cq, int napi_budget)
{
	struct telconic_ring *sq = cq->ring;
	const struct telconic_cpl *cpl;
	struct telconic_tx_info *tx_info;
	u32 cons_ptr = sq->cons_ptr;
	u32 index;
	int done = 0;

	while (done < napi_budget) {
		cpl = telconic_cq_peek(cq);
		if (!cpl)
			break;

		/* completions come in order, one per packet */
		index = cons_ptr & sq->size_mask;
		tx_info = &sq->tx_info[index];

		if (unlikely(tx_info->ts_requested)) {
			struct skb_shared_hwtstamps hwts = {
				.hwtstamp = telconic_read_cpl_ts(sq, cpl),
			};

			skb_tstamp_tx(tx_info->skb, &hwts);
		}

		telconic_free_tx_desc(sq, index, napi_budget);

		done++;
		cq->cons_ptr++;
		cons_ptr++;
	}

	if (!done)
		return 0;

	telconic_cq_write_cons_ptr(cq);

	WRITE_ONCE(sq->cons_ptr, cons_ptr);

	/* pairs with the barrier in telconic_start_xmit() */
	smp_mb();

	if (unlikely(netif_tx_queue_stopped(sq->tx_queue)) && netif_carrier_ok(sq->priv->ndev))
		netif_tx_wake_queue(sq->tx_queue);

	return done;
}

int telconic_poll_tx_cq(struct napi_struct *napi, int budget)
{
	struct telconic_cq *cq = container_of(napi, struct telconic_cq, napi);
	int done;

	done = telconic_process_tx_cq(cq, budget);

	if (done == budget)
		return done;

	if (napi_complete_done(napi, done))
		telconic_cq_write_cons_ptr_arm(cq);

	return done;
}

/* Returns the checksum command for the descriptor, or a negative error */
static int telconic_tx_csum(struct sk_buff *skb)
{
	int start;
	int offset;

	if (skb->ip_summed != CHECKSUM_PARTIAL)
		return 0;

	start = skb_checksum_start_offset(skb);
	offset = skb->csum_offset;

	if (unlikely(start > TELCONIC_TX_CSUM_START_MAX || offset > TELCONIC_TX_CSUM_OFFSET_MAX))
		return skb_checksum_help(skb);

	return TELCONIC_TX_CSUM_EN | TELCONIC_TX_CSUM_OFFSET(offset) | start;
}

netdev_tx_t telconic_start_xmit(struct sk_buff *skb, struct net_device *ndev)
{
	struct telconic_priv *priv = netdev_priv(ndev);
	struct telconic_ring *sq = priv->txq;
	struct telconic_tx_info *tx_info;
	struct telconic_desc *tx_desc;
	dma_addr_t dma_addr;
	int csum_cmd;
	u32 index;
	u32 len;

	/* no scatter/gather, so the stack only passes linear packets */
	len = skb->len;
	if (unlikely(len < ETH_HLEN || len > TELCONIC_MAX_FRAME))
		goto tx_drop;

	csum_cmd = telconic_tx_csum(skb);
	if (unlikely(csum_cmd < 0))
		goto tx_drop;

	dma_addr = dma_map_single(priv->dev, skb->data, len, DMA_TO_DEVICE);
	if (unlikely(dma_mapping_error(priv->dev, dma_addr)))
		goto tx_drop;

	index = sq->prod_ptr & sq->size_mask;
	tx_desc = &sq->buf[index];
	tx_info = &sq->tx_info[index];

	tx_info->ts_requested = false;
	if (unlikely(skb_shinfo(skb)->tx_flags & SKBTX_HW_TSTAMP &&
		     priv->hwts_config.tx_type == HWTSTAMP_TX_ON)) {
		skb_shinfo(skb)->tx_flags |= SKBTX_IN_PROGRESS;
		tx_info->ts_requested = true;
	}

	tx_desc->rsvd = 0;
	tx_desc->csum_cmd = cpu_to_le16(csum_cmd);
	tx_desc->len = cpu_to_le32(len);
	tx_desc->addr = cpu_to_le64(dma_addr);

	tx_info->skb = skb;
	tx_info->len = len;
	tx_info->dma_addr = dma_addr;

	skb_tx_timestamp(skb);
	dev_sw_netstats_tx_add(ndev, 1, len);

	sq->prod_ptr++;

	if (unlikely(telconic_sq_full(sq))) {
		netif_tx_stop_queue(sq->tx_queue);

		/* completions may have made room before the queue was stopped */
		smp_mb();
		if (!telconic_sq_full(sq))
			netif_tx_start_queue(sq->tx_queue);
	}

	/* iowrite32() orders the descriptor write before the doorbell */
	iowrite32(sq->prod_ptr & 0xffff, sq->db_addr);

	return NETDEV_TX_OK;

tx_drop:
	dev_core_stats_tx_dropped_inc(ndev);
	dev_kfree_skb_any(skb);
	return NETDEV_TX_OK;
}
