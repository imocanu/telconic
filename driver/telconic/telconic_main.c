// SPDX-License-Identifier: GPL
// telconic: derived from taxi/src/cndm/modules/cndm/cndm_main.c (modified). Original notices kept below.
/*

Copyright (c) 2025 FPGA Ninja, LLC

Authors:
- Alex Forencich

*/

#include "telconic.h"

#include <linux/rtc.h>

MODULE_DESCRIPTION("telconic FPGA NIC driver");
MODULE_AUTHOR("FPGA Ninja");
MODULE_AUTHOR("telconic contributors");
MODULE_LICENSE("GPL");

static DEFINE_IDA(telconic_instance_ida);

static int telconic_read_cfg(struct telconic_dev *tdev, u16 page, struct telconic_cmd_cfg *rsp)
{
	struct telconic_cmd_cfg cmd = {};
	int ret;

	cmd.hdr.opcode = cpu_to_le16(TELCONIC_CMD_OP_CFG);
	cmd.cfg_page = cpu_to_le16(page);

	ret = telconic_exec_cmd(tdev, &cmd, rsp);
	if (ret)
		dev_err(tdev->dev, "failed to read configuration page %d\n", page);
	return ret;
}

static int telconic_read_config(struct telconic_dev *tdev)
{
	struct telconic_cmd_cfg rsp;
	struct rtc_time tm;
	int ret;

	ret = telconic_read_cfg(tdev, 0, &rsp);
	if (ret)
		return ret;

	tdev->fpga_id = le32_to_cpu(rsp.p0.fpga_id);
	tdev->fw_id = le32_to_cpu(rsp.p0.fw_id);
	tdev->fw_ver = le32_to_cpu(rsp.p0.fw_ver);
	tdev->board_id = le32_to_cpu(rsp.p0.board_id);
	tdev->board_ver = le32_to_cpu(rsp.p0.board_ver);
	tdev->build_date = le32_to_cpu(rsp.p0.build_date);
	tdev->git_hash = le32_to_cpu(rsp.p0.git_hash);
	tdev->release_info = le32_to_cpu(rsp.p0.release_info);

	rtc_time64_to_tm(tdev->build_date, &tm);
	snprintf(tdev->build_date_str, sizeof(tdev->build_date_str), "%ptRd %ptRt", &tm, &tm);

	ret = telconic_read_cfg(tdev, 1, &rsp);
	if (ret)
		return ret;

	tdev->port_count = le16_to_cpu(rsp.p1.port_count);
	if (!tdev->port_count || tdev->port_count > TELCONIC_MAX_PORTS ||
	    TELCONIC_REG_PORT(tdev->port_count) > tdev->hw_size) {
		dev_err(tdev->dev, "invalid port count %u\n", tdev->port_count);
		return -EIO;
	}

	ret = telconic_read_cfg(tdev, 2, &rsp);
	if (ret)
		return ret;

	if (rsp.p2.log_max_eq_sz < ilog2(TELCONIC_EQ_SIZE) ||
	    rsp.p2.log_max_cq_sz < ilog2(TELCONIC_RQ_SIZE) ||
	    rsp.p2.log_max_sq_sz < ilog2(TELCONIC_SQ_SIZE) ||
	    rsp.p2.log_max_rq_sz < ilog2(TELCONIC_RQ_SIZE)) {
		dev_err(tdev->dev, "hardware queues are too small\n");
		return -EIO;
	}

	tdev->wq_count = BIT(min_t(u8, max(rsp.p2.log_max_sq, rsp.p2.log_max_rq), 15));
	tdev->cq_count = BIT(min_t(u8, max(rsp.p2.log_max_cq, rsp.p2.log_max_eq), 15));

	dev_info(tdev->dev, "board %08x, %u ports, FPGA built %s UTC from %08x\n",
		 tdev->board_id, tdev->port_count, tdev->build_date_str, tdev->git_hash);

	return 0;
}

static void telconic_destroy_ports(struct telconic_dev *tdev)
{
	int k;

	for (k = 0; k < TELCONIC_MAX_PORTS; k++) {
		if (tdev->ndev[k])
			telconic_destroy_netdev(tdev->ndev[k]);
		tdev->ndev[k] = NULL;
	}
}

static int telconic_pci_probe(struct pci_dev *pdev, const struct pci_device_id *ent)
{
	struct device *dev = &pdev->dev;
	struct telconic_dev *tdev;
	struct devlink *devlink;
	struct net_device *ndev;
	int ret;
	int k;

	devlink = telconic_devlink_alloc(dev);
	if (!devlink)
		return -ENOMEM;

	tdev = devlink_priv(devlink);
	tdev->pdev = pdev;
	tdev->dev = dev;
	mutex_init(&tdev->mbox_lock);
	spin_lock_init(&tdev->ptp_lock);
	atomic_set(&tdev->ptp_step_cnt, 0);
	pci_set_drvdata(pdev, tdev);

	ret = ida_alloc(&telconic_instance_ida, GFP_KERNEL);
	if (ret < 0)
		goto fail_id;

	tdev->id = ret;
	snprintf(tdev->name, sizeof(tdev->name), KBUILD_MODNAME "%u", tdev->id);

	ret = pci_enable_device_mem(pdev);
	if (ret) {
		dev_err(dev, "failed to enable device\n");
		goto fail_enable;
	}

	ret = dma_set_mask_and_coherent(dev, DMA_BIT_MASK(64));
	if (ret) {
		dev_err(dev, "failed to set DMA mask\n");
		goto fail_regions;
	}

	ret = pci_request_regions(pdev, tdev->name);
	if (ret) {
		dev_err(dev, "failed to reserve regions\n");
		goto fail_regions;
	}

	tdev->hw_size = pci_resource_len(pdev, 0);
	tdev->hw_addr = pci_ioremap_bar(pdev, 0);
	if (!tdev->hw_addr || tdev->hw_size < TELCONIC_REG_PORT(0)) {
		dev_err(dev, "failed to map BAR 0\n");
		ret = -ENOMEM;
		goto fail_map;
	}

	if (ioread32(tdev->hw_addr + TELCONIC_REG_MBOX_CTRL) == ~0U) {
		dev_err(dev, "device does not respond\n");
		ret = -EIO;
		goto fail_map;
	}

	pcie_print_link_status(pdev);

	ret = telconic_read_config(tdev);
	if (ret)
		goto fail_config;

	ret = telconic_reset_queues(tdev);
	if (ret) {
		dev_err(dev, "failed to reset queues\n");
		goto fail_config;
	}

	pci_set_master(pdev);

	ret = telconic_irq_init(tdev);
	if (ret)
		goto fail_config;

	telconic_register_phc(tdev);

	for (k = 0; k < tdev->port_count; k++) {
		ndev = telconic_create_netdev(tdev, k);
		if (IS_ERR(ndev)) {
			ret = PTR_ERR(ndev);
			goto fail_ports;
		}

		tdev->ndev[k] = ndev;
	}

	devlink_register(devlink);

	return 0;

fail_ports:
	telconic_destroy_ports(tdev);
	telconic_unregister_phc(tdev);
	telconic_irq_deinit(tdev);
fail_config:
	pci_clear_master(pdev);
fail_map:
	if (tdev->hw_addr)
		pci_iounmap(pdev, tdev->hw_addr);
	pci_release_regions(pdev);
fail_regions:
	pci_disable_device(pdev);
fail_enable:
	ida_free(&telconic_instance_ida, tdev->id);
fail_id:
	devlink_free(devlink);
	return ret;
}

static void telconic_pci_remove(struct pci_dev *pdev)
{
	struct telconic_dev *tdev = pci_get_drvdata(pdev);
	struct devlink *devlink = priv_to_devlink(tdev);

	devlink_unregister(devlink);
	telconic_destroy_ports(tdev);
	telconic_unregister_phc(tdev);
	telconic_irq_deinit(tdev);
	pci_clear_master(pdev);
	pci_iounmap(pdev, tdev->hw_addr);
	pci_release_regions(pdev);
	pci_disable_device(pdev);
	ida_free(&telconic_instance_ida, tdev->id);
	devlink_free(devlink);
}

static const struct pci_device_id telconic_pci_id_table[] = {
	{ PCI_DEVICE(TELCONIC_PCI_VENDOR_ID, TELCONIC_PCI_DEVICE_ID) },
	{ 0 }
};
MODULE_DEVICE_TABLE(pci, telconic_pci_id_table);

static struct pci_driver telconic_driver = {
	.name = KBUILD_MODNAME,
	.id_table = telconic_pci_id_table,
	.probe = telconic_pci_probe,
	.remove = telconic_pci_remove,
	/* a kernel started with kexec must not find running queues */
	.shutdown = telconic_pci_remove,
};

module_pci_driver(telconic_driver);
