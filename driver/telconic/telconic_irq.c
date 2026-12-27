// SPDX-License-Identifier: GPL
// telconic: derived from taxi/src/cndm/modules/cndm/cndm_irq.c (modified). Original notices kept below.
/*

Copyright (c) 2025 FPGA Ninja, LLC

Authors:
- Alex Forencich

*/

#include "telconic.h"

static irqreturn_t telconic_irq_handler(int irqn, void *data)
{
	struct telconic_irq *irq = data;

	atomic_notifier_call_chain(&irq->nh, 0, NULL);

	return IRQ_HANDLED;
}

int telconic_irq_init(struct telconic_dev *tdev)
{
	struct pci_dev *pdev = tdev->pdev;
	int irq_count;
	int ret;
	int k;

	/*
	 * One vector per port. Without interrupt remapping the kernel grants a
	 * single MSI vector; the ports then share it.
	 */
	irq_count = pci_alloc_irq_vectors(pdev, 1, roundup_pow_of_two(tdev->port_count),
					  PCI_IRQ_MSI);
	if (irq_count < 0) {
		dev_err(tdev->dev, "failed to allocate interrupts\n");
		return irq_count;
	}

	tdev->irq = kcalloc(irq_count, sizeof(*tdev->irq), GFP_KERNEL);
	if (!tdev->irq) {
		ret = -ENOMEM;
		goto fail;
	}

	for (k = 0; k < irq_count; k++) {
		struct telconic_irq *irq = &tdev->irq[k];

		ATOMIC_INIT_NOTIFIER_HEAD(&irq->nh);
		snprintf(irq->name, sizeof(irq->name), "%s-%d", tdev->name, k);
		irq->index = k;
		irq->irqn = pci_irq_vector(pdev, k);

		ret = request_irq(irq->irqn, telconic_irq_handler, 0, irq->name, irq);
		if (ret) {
			dev_err(tdev->dev, "failed to request interrupt %d\n", k);
			goto fail;
		}

		tdev->irq_count++;
	}

	return 0;

fail:
	telconic_irq_deinit(tdev);
	return ret;
}

void telconic_irq_deinit(struct telconic_dev *tdev)
{
	int k;

	for (k = 0; k < tdev->irq_count; k++)
		free_irq(tdev->irq[k].irqn, &tdev->irq[k]);

	tdev->irq_count = 0;

	kfree(tdev->irq);
	tdev->irq = NULL;

	pci_free_irq_vectors(tdev->pdev);
}
