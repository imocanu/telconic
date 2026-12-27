// SPDX-License-Identifier: GPL
// telconic: derived from taxi/src/cndm/modules/cndm/cndm_eq.c (modified). Original notices kept below.
/*

Copyright (c) 2026 FPGA Ninja, LLC

Authors:
- Alex Forencich

*/

#include "telconic.h"

static void telconic_eq_write_cons_ptr_arm(const struct telconic_eq *eq)
{
	iowrite32((eq->cons_ptr & 0xffff) | TELCONIC_DB_ARM, eq->db_addr);
}

static int telconic_eq_int(struct notifier_block *nb, unsigned long action, void *data)
{
	struct telconic_eq *eq = container_of(nb, struct telconic_eq, irq_nb);
	const struct telconic_event *event;
	struct telconic_cq *cq;
	u32 source;
	u16 type;

	while (1) {
		event = &eq->buf[eq->cons_ptr & eq->size_mask];

		if (!!(READ_ONCE(event->phase) & TELCONIC_PHASE) == !!(eq->cons_ptr & eq->size))
			break;

		/* read the rest of the entry after the phase bit */
		dma_rmb();

		type = le16_to_cpu(event->type);
		source = le32_to_cpu(event->source);

		if (type == TELCONIC_EVENT_TYPE_CPL) {
			/*
			 * An event can still arrive for a CQ that is being
			 * closed; it is no longer in the table then.
			 */
			cq = xa_load(&eq->cq_table, source);
			if (likely(cq))
				napi_schedule(&cq->napi);
		} else {
			dev_err_ratelimited(eq->priv->dev, "EQ %d: unknown event type %d, source %d\n",
					    eq->eqn, type, source);
		}

		eq->cons_ptr++;
	}

	telconic_eq_write_cons_ptr_arm(eq);

	return NOTIFY_DONE;
}

struct telconic_eq *telconic_create_eq(struct telconic_priv *priv, struct telconic_irq *irq,
				       u32 size)
{
	struct telconic_eq *eq;
	int ret;

	eq = kzalloc(sizeof(*eq), GFP_KERNEL);
	if (!eq)
		return ERR_PTR(-ENOMEM);

	eq->priv = priv;
	eq->eqn = -1;
	eq->size = size;
	eq->size_mask = size - 1;
	eq->irq_nb.notifier_call = telconic_eq_int;
	xa_init(&eq->cq_table);

	/* zeroed, so all phase bits start cleared */
	eq->buf_size = size * TELCONIC_QE_SIZE;
	eq->buf = dma_alloc_coherent(priv->dev, eq->buf_size, &eq->buf_dma_addr, GFP_KERNEL);
	if (!eq->buf) {
		ret = -ENOMEM;
		goto fail;
	}

	ret = telconic_create_queue(priv->tdev, TELCONIC_CMD_OP_CREATE_EQ, priv->ndev->dev_port,
				    irq->index, size, eq->buf_dma_addr, &eq->eqn, &eq->db_addr);
	if (ret) {
		dev_err(priv->dev, "failed to create EQ\n");
		goto fail;
	}

	/* the queue is not armed yet, so the handler can only find it empty */
	ret = atomic_notifier_chain_register(&irq->nh, &eq->irq_nb);
	if (ret)
		goto fail;

	eq->irq = irq;

	telconic_eq_write_cons_ptr_arm(eq);

	return eq;

fail:
	telconic_destroy_eq(eq);
	return ERR_PTR(ret);
}

void telconic_destroy_eq(struct telconic_eq *eq)
{
	struct telconic_priv *priv = eq->priv;

	/* waits for a running handler */
	if (eq->irq)
		atomic_notifier_chain_unregister(&eq->irq->nh, &eq->irq_nb);

	if (eq->eqn != -1)
		telconic_destroy_queue(priv->tdev, TELCONIC_CMD_OP_DESTROY_EQ,
				       priv->ndev->dev_port, eq->eqn);

	if (eq->buf)
		dma_free_coherent(priv->dev, eq->buf_size, eq->buf, eq->buf_dma_addr);

	xa_destroy(&eq->cq_table);
	kfree(eq);
}
