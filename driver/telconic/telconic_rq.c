// SPDX-License-Identifier: GPL
// telconic: derived from taxi/src/cndm/modules/cndm/cndm_rq.c (modified). Original notices kept below.
/*

Copyright (c) 2025-2026 FPGA Ninja, LLC

Authors:
- Alex Forencich

*/

#include "telconic.h"

/* one page per packet; the hardware uses at most TELCONIC_MAX_FRAME bytes */
#define RX_BUF_LEN TELCONIC_MAX_FRAME

/* post new buffers in batches */
#define RX_REFILL_MIN 16

struct telconic_ring *telconic_create_rq(struct telconic_priv *priv, struct telconic_cq *cq,
					 u32 size)
{
	struct telconic_ring *rq;
	int ret;

	BUILD_BUG_ON(RX_BUF_LEN > PAGE_SIZE);

	rq = kzalloc(sizeof(*rq), GFP_KERNEL);
	if (!rq)
		return ERR_PTR(-ENOMEM);

	rq->priv = priv;
	rq->cq = cq;
	rq->qn = -1;
	rq->size = size;
	rq->size_mask = size - 1;

	rq->rx_info = kvcalloc(size, sizeof(*rq->rx_info), GFP_KERNEL);
	if (!rq->rx_info) {
		ret = -ENOMEM;
		goto fail;
	}

	rq->buf_size = size * TELCONIC_QE_SIZE;
	rq->buf = dma_alloc_coherent(priv->dev, rq->buf_size, &rq->buf_dma_addr, GFP_KERNEL);
	if (!rq->buf) {
		ret = -ENOMEM;
		goto fail;
	}

	ret = telconic_create_queue(priv->tdev, TELCONIC_CMD_OP_CREATE_RQ, priv->ndev->dev_port,
				    cq->cqn, size, rq->buf_dma_addr, &rq->qn, &rq->db_addr);
	if (ret) {
		netdev_err(priv->ndev, "failed to create RQ\n");
		goto fail;
	}

	return rq;

fail:
	telconic_destroy_rq(rq);
	return ERR_PTR(ret);
}

/* NAPI must be disabled */
void telconic_destroy_rq(struct telconic_ring *rq)
{
	struct telconic_priv *priv = rq->priv;
	struct telconic_rx_info *rx_info;

	if (rq->qn != -1)
		telconic_destroy_queue(priv->tdev, TELCONIC_CMD_OP_DESTROY_RQ,
				       priv->ndev->dev_port, rq->qn);

	for (; rq->cons_ptr != rq->prod_ptr; rq->cons_ptr++) {
		rx_info = &rq->rx_info[rq->cons_ptr & rq->size_mask];
		dma_unmap_page(priv->dev, rx_info->dma_addr, RX_BUF_LEN, DMA_FROM_DEVICE);
		__free_page(rx_info->page);
	}

	if (rq->buf)
		dma_free_coherent(priv->dev, rq->buf_size, rq->buf, rq->buf_dma_addr);

	kvfree(rq->rx_info);
	kfree(rq);
}

static int telconic_prepare_rx_desc(struct telconic_ring *rq, u32 index)
{
	struct telconic_rx_info *rx_info = &rq->rx_info[index];
	struct telconic_desc *rx_desc = &rq->buf[index];
	struct device *dev = rq->priv->dev;
	dma_addr_t dma_addr;
	struct page *page;

	page = dev_alloc_page();
	if (unlikely(!page))
		return -ENOMEM;

	dma_addr = dma_map_page(dev, page, 0, RX_BUF_LEN, DMA_FROM_DEVICE);
	if (unlikely(dma_mapping_error(dev, dma_addr))) {
		__free_page(page);
		return -ENOMEM;
	}

	rx_desc->len = cpu_to_le32(RX_BUF_LEN);
	rx_desc->addr = cpu_to_le64(dma_addr);

	rx_info->page = page;
	rx_info->dma_addr = dma_addr;

	return 0;
}

int telconic_refill_rx_buffers(struct telconic_ring *rq)
{
	u32 missing = rq->size - (rq->prod_ptr - rq->cons_ptr);
	int ret = 0;

	if (missing < RX_REFILL_MIN)
		return 0;

	for (; missing; missing--) {
		ret = telconic_prepare_rx_desc(rq, rq->prod_ptr & rq->size_mask);
		if (ret)
			break;
		rq->prod_ptr++;
	}

	/* iowrite32() orders the descriptor writes before the doorbell */
	iowrite32(rq->prod_ptr & 0xffff, rq->db_addr);

	return ret;
}

static void telconic_rx_csum(struct sk_buff *skb, const struct telconic_cpl *cpl)
{
	if (!(skb->dev->features & NETIF_F_RXCSUM))
		return;

	if (!(le16_to_cpu(cpl->flags) & TELCONIC_CPL_CSUM_VALID))
		return;

	/* sum of the big-endian words after the Ethernet header */
	skb->csum = csum_unfold((__force __sum16)htons(le16_to_cpu(cpl->csum)));
	skb->ip_summed = CHECKSUM_COMPLETE;
}

static void telconic_rx_packet(struct telconic_ring *rq, const struct telconic_cpl *cpl,
			       struct page *page)
{
	struct telconic_priv *priv = rq->priv;
	struct net_device *ndev = priv->ndev;
	struct napi_struct *napi = &rq->cq->napi;
	u32 len = le32_to_cpu(cpl->len);
	struct sk_buff *skb;

	if (unlikely(len < ETH_HLEN || len > RX_BUF_LEN)) {
		dev_core_stats_rx_dropped_inc(ndev);
		__free_page(page);
		return;
	}

	skb = napi_get_frags(napi);
	if (unlikely(!skb)) {
		dev_core_stats_rx_dropped_inc(ndev);
		__free_page(page);
		return;
	}

	if (priv->hwts_config.rx_filter != HWTSTAMP_FILTER_NONE)
		skb_hwtstamps(skb)->hwtstamp = telconic_read_cpl_ts(rq, cpl);

	telconic_rx_csum(skb, cpl);
	skb_record_rx_queue(skb, 0);
	skb_add_rx_frag(skb, 0, page, 0, len, PAGE_SIZE);

	dev_sw_netstats_rx_add(ndev, len);

	napi_gro_frags(napi);
}

/* Returns the whole budget if it must be called again */
static int telconic_process_rx_cq(struct telconic_cq *cq, int napi_budget)
{
	struct telconic_ring *rq = cq->ring;
	const struct telconic_cpl *cpl;
	struct telconic_rx_info *rx_info;
	int done = 0;

	while (done < napi_budget) {
		cpl = telconic_cq_peek(cq);
		if (!cpl)
			break;

		/* completions come in order, one per buffer */
		rx_info = &rq->rx_info[rq->cons_ptr & rq->size_mask];

		dma_unmap_page(rq->priv->dev, rx_info->dma_addr, RX_BUF_LEN, DMA_FROM_DEVICE);

		telconic_rx_packet(rq, cpl, rx_info->page);
		rx_info->page = NULL;

		done++;
		cq->cons_ptr++;
		rq->cons_ptr++;
	}

	if (done)
		telconic_cq_write_cons_ptr(cq);

	/* out of memory: poll again, an empty queue gets no more interrupts */
	if (telconic_refill_rx_buffers(rq))
		return napi_budget;

	return done;
}

int telconic_poll_rx_cq(struct napi_struct *napi, int budget)
{
	struct telconic_cq *cq = container_of(napi, struct telconic_cq, napi);
	int done;

	/* netpoll, only wants TX work */
	if (unlikely(!budget))
		return 0;

	done = telconic_process_rx_cq(cq, budget);

	if (done == budget)
		return done;

	if (napi_complete_done(napi, done))
		telconic_cq_write_cons_ptr_arm(cq);

	return done;
}
