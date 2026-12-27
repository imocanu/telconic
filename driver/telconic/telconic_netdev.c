// SPDX-License-Identifier: GPL
// telconic: derived from taxi/src/cndm/modules/cndm/cndm_netdev.c (modified). Original notices kept below.
/*

Copyright (c) 2025-2026 FPGA Ninja, LLC

Authors:
- Alex Forencich

*/

#include "telconic.h"

static void telconic_close_txq(struct telconic_priv *priv)
{
	struct telconic_ring *sq = priv->txq;
	struct telconic_cq *cq;

	if (!sq)
		return;

	cq = sq->cq;

	telconic_drain_sq(sq);

	napi_disable(&cq->napi);
	netif_napi_del(&cq->napi);

	telconic_destroy_sq(sq);
	telconic_destroy_cq(cq);

	priv->txq = NULL;
}

static int telconic_open_txq(struct telconic_priv *priv)
{
	struct telconic_ring *sq;
	struct telconic_cq *cq;

	cq = telconic_create_cq(priv, priv->eq, TELCONIC_SQ_SIZE);
	if (IS_ERR(cq))
		return PTR_ERR(cq);

	sq = telconic_create_sq(priv, cq, TELCONIC_SQ_SIZE);
	if (IS_ERR(sq)) {
		telconic_destroy_cq(cq);
		return PTR_ERR(sq);
	}

	cq->ring = sq;
	priv->txq = sq;

	netif_napi_add_tx(priv->ndev, &cq->napi, telconic_poll_tx_cq);
	napi_enable(&cq->napi);
	telconic_cq_write_cons_ptr_arm(cq);

	return 0;
}

static void telconic_close_rxq(struct telconic_priv *priv)
{
	struct telconic_ring *rq = priv->rxq;
	struct telconic_cq *cq;

	if (!rq)
		return;

	cq = rq->cq;

	napi_disable(&cq->napi);
	netif_napi_del(&cq->napi);

	telconic_destroy_rq(rq);
	telconic_destroy_cq(cq);

	priv->rxq = NULL;
}

static int telconic_open_rxq(struct telconic_priv *priv)
{
	struct telconic_ring *rq;
	struct telconic_cq *cq;
	int ret;

	cq = telconic_create_cq(priv, priv->eq, TELCONIC_RQ_SIZE);
	if (IS_ERR(cq))
		return PTR_ERR(cq);

	rq = telconic_create_rq(priv, cq, TELCONIC_RQ_SIZE);
	if (IS_ERR(rq)) {
		telconic_destroy_cq(cq);
		return PTR_ERR(rq);
	}

	cq->ring = rq;
	priv->rxq = rq;

	/* before NAPI starts, which also refills the queue */
	ret = telconic_refill_rx_buffers(rq);

	netif_napi_add(priv->ndev, &cq->napi, telconic_poll_rx_cq);
	napi_enable(&cq->napi);

	if (ret) {
		netdev_err(priv->ndev, "failed to allocate receive buffers\n");
		telconic_close_rxq(priv);
		return ret;
	}

	telconic_cq_write_cons_ptr_arm(cq);

	return 0;
}

static int telconic_open(struct net_device *ndev)
{
	struct telconic_priv *priv = netdev_priv(ndev);
	int ret;

	ret = telconic_open_txq(priv);
	if (ret)
		return ret;

	ret = telconic_open_rxq(priv);
	if (ret) {
		telconic_close_txq(priv);
		return ret;
	}

	/* frames received before the queue had buffers are not drops */
	telconic_update_counters(priv, true);

	/* the hardware does not report the link state to the host */
	netif_carrier_on(ndev);
	netif_tx_start_all_queues(ndev);

	return 0;
}

static int telconic_close(struct net_device *ndev)
{
	struct telconic_priv *priv = netdev_priv(ndev);

	/* waits for a running telconic_start_xmit() */
	netif_carrier_off(ndev);
	netif_tx_disable(ndev);

	telconic_close_txq(priv);

	telconic_update_counters(priv, false);
	telconic_close_rxq(priv);

	return 0;
}

static int telconic_hwtstamp_get(struct net_device *ndev, struct kernel_hwtstamp_config *config)
{
	struct telconic_priv *priv = netdev_priv(ndev);

	*config = priv->hwts_config;

	return 0;
}

static int telconic_hwtstamp_set(struct net_device *ndev, struct kernel_hwtstamp_config *config,
				 struct netlink_ext_ack *extack)
{
	struct telconic_priv *priv = netdev_priv(ndev);

	if (!priv->tdev->ptp_clock)
		return -EOPNOTSUPP;

	if (config->tx_type != HWTSTAMP_TX_OFF && config->tx_type != HWTSTAMP_TX_ON)
		return -ERANGE;

	/* the hardware timestamps every packet */
	if (config->rx_filter != HWTSTAMP_FILTER_NONE)
		config->rx_filter = HWTSTAMP_FILTER_ALL;

	priv->hwts_config = *config;

	return 0;
}

static const struct net_device_ops telconic_netdev_ops = {
	.ndo_open = telconic_open,
	.ndo_stop = telconic_close,
	.ndo_start_xmit = telconic_start_xmit,
	.ndo_get_stats64 = telconic_get_stats64,
	.ndo_validate_addr = eth_validate_addr,
	.ndo_set_mac_address = eth_mac_addr,
	.ndo_hwtstamp_get = telconic_hwtstamp_get,
	.ndo_hwtstamp_set = telconic_hwtstamp_set,
};

struct net_device *telconic_create_netdev(struct telconic_dev *tdev, int port)
{
	struct device *dev = tdev->dev;
	struct telconic_priv *priv;
	struct net_device *ndev;
	u32 features;
	int ret;

	ndev = alloc_etherdev(sizeof(*priv));
	if (!ndev)
		return ERR_PTR(-ENOMEM);

	SET_NETDEV_DEV(ndev, dev);
	ndev->dev_port = port;

	priv = netdev_priv(ndev);
	priv->dev = dev;
	priv->ndev = ndev;
	priv->tdev = tdev;
	priv->port_addr = tdev->hw_addr + TELCONIC_REG_PORT(port);
	spin_lock_init(&priv->cnt_lock);

	/* the boards have no MAC address the driver can read */
	eth_hw_addr_random(ndev);

	ndev->netdev_ops = &telconic_netdev_ops;
	ndev->ethtool_ops = &telconic_ethtool_ops;
	ndev->pcpu_stat_type = NETDEV_PCPU_STAT_TSTATS;

	features = ioread32(priv->port_addr + TELCONIC_PORT_REG_FEATURES);
	if (features & TELCONIC_PORT_FEATURE_RX_CSUM)
		ndev->hw_features |= NETIF_F_RXCSUM;
	if (features & TELCONIC_PORT_FEATURE_TX_CSUM)
		ndev->hw_features |= NETIF_F_HW_CSUM;
	ndev->features = ndev->hw_features;
	ndev->vlan_features = ndev->hw_features;

	ndev->min_mtu = ETH_MIN_MTU;
	/* leave room for a VLAN tag */
	ndev->max_mtu = TELCONIC_MAX_FRAME - VLAN_ETH_HLEN;

	/* a baseline for the counters, which run since the last reset */
	telconic_update_counters(priv, true);

	priv->eq = telconic_create_eq(priv, &tdev->irq[port % tdev->irq_count], TELCONIC_EQ_SIZE);
	if (IS_ERR(priv->eq)) {
		ret = PTR_ERR(priv->eq);
		goto fail_eq;
	}

	netif_carrier_off(ndev);

	ret = register_netdev(ndev);
	if (ret) {
		dev_err(dev, "failed to register port %d\n", port);
		goto fail_register;
	}

	return ndev;

fail_register:
	telconic_destroy_eq(priv->eq);
fail_eq:
	free_netdev(ndev);
	return ERR_PTR(ret);
}

void telconic_destroy_netdev(struct net_device *ndev)
{
	struct telconic_priv *priv = netdev_priv(ndev);

	/* closes the port */
	unregister_netdev(ndev);
	telconic_destroy_eq(priv->eq);
	free_netdev(ndev);
}
