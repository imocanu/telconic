// SPDX-License-Identifier: GPL
// telconic: derived from taxi/src/cndm/modules/cndm/cndm_cq.c (modified). Original notices kept below.
/*

Copyright (c) 2026 FPGA Ninja, LLC

Authors:
- Alex Forencich

*/

#include "telconic.h"

/* The CQ starts disarmed; no events until telconic_cq_write_cons_ptr_arm() */
struct telconic_cq *telconic_create_cq(struct telconic_priv *priv, struct telconic_eq *eq,
				       u32 size)
{
	struct telconic_cq *cq;
	int ret;

	cq = kzalloc(sizeof(*cq), GFP_KERNEL);
	if (!cq)
		return ERR_PTR(-ENOMEM);

	cq->priv = priv;
	cq->cqn = -1;
	cq->size = size;
	cq->size_mask = size - 1;

	/* zeroed, so all phase bits start cleared */
	cq->buf_size = size * TELCONIC_QE_SIZE;
	cq->buf = dma_alloc_coherent(priv->dev, cq->buf_size, &cq->buf_dma_addr, GFP_KERNEL);
	if (!cq->buf) {
		ret = -ENOMEM;
		goto fail;
	}

	ret = telconic_create_queue(priv->tdev, TELCONIC_CMD_OP_CREATE_CQ, priv->ndev->dev_port,
				    eq->eqn, size, cq->buf_dma_addr, &cq->cqn, &cq->db_addr);
	if (ret) {
		netdev_err(priv->ndev, "failed to create CQ\n");
		goto fail;
	}

	ret = xa_err(xa_store(&eq->cq_table, cq->cqn, cq, GFP_KERNEL));
	if (ret)
		goto fail;

	cq->eq = eq;

	return cq;

fail:
	telconic_destroy_cq(cq);
	return ERR_PTR(ret);
}

/* NAPI must be disabled, and the queue that uses this CQ destroyed */
void telconic_destroy_cq(struct telconic_cq *cq)
{
	struct telconic_priv *priv = cq->priv;

	if (cq->cqn != -1)
		telconic_destroy_queue(priv->tdev, TELCONIC_CMD_OP_DESTROY_CQ,
				       priv->ndev->dev_port, cq->cqn);

	if (cq->eq) {
		xa_erase(&cq->eq->cq_table, cq->cqn);
		/* the interrupt handler may still hold the pointer */
		synchronize_irq(cq->eq->irq->irqn);
	}

	if (cq->buf)
		dma_free_coherent(priv->dev, cq->buf_size, cq->buf, cq->buf_dma_addr);

	kfree(cq);
}

void telconic_cq_write_cons_ptr(const struct telconic_cq *cq)
{
	iowrite32(cq->cons_ptr & 0xffff, cq->db_addr);
}

void telconic_cq_write_cons_ptr_arm(const struct telconic_cq *cq)
{
	iowrite32((cq->cons_ptr & 0xffff) | TELCONIC_DB_ARM, cq->db_addr);
}
