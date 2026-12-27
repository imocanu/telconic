// SPDX-License-Identifier: GPL
// telconic: derived from taxi/src/cndm/modules/cndm/cndm_ethtool.c (modified). Original notices kept below.
/*

Copyright (c) 2025 FPGA Ninja, LLC

Authors:
- Alex Forencich

*/

#include "telconic.h"

static const char telconic_cnt_names[TELCONIC_CNT_N][ETH_GSTRING_LEN] = {
	[TELCONIC_CNT_RX_OVERFLOW]  = "rx_fifo_overflow",
	[TELCONIC_CNT_RX_BAD_FRAME] = "rx_bad_frame",
	[TELCONIC_CNT_RX_NO_DESC]   = "rx_no_buffer",
	[TELCONIC_CNT_RX_OVERSIZE]  = "rx_oversize",
	[TELCONIC_CNT_RX_BUF_SHORT] = "rx_buffer_short",
	[TELCONIC_CNT_TX_OVERSIZE]  = "tx_oversize",
	[TELCONIC_CNT_CPL_DROP]     = "completion_lost",
	[TELCONIC_CNT_EVENT_DROP]   = "event_lost",
	[TELCONIC_CNT_DMA_RD_ERR]   = "dma_read_errors",
	[TELCONIC_CNT_DMA_WR_ERR]   = "dma_write_errors",
};

static void telconic_get_drvinfo(struct net_device *ndev, struct ethtool_drvinfo *drvinfo)
{
	struct telconic_priv *priv = netdev_priv(ndev);
	u32 ver = priv->tdev->fw_ver;

	strscpy(drvinfo->driver, KBUILD_MODNAME, sizeof(drvinfo->driver));
	snprintf(drvinfo->fw_version, sizeof(drvinfo->fw_version), "%d.%d.%d",
		 ver >> 20, (ver >> 12) & 0xff, ver & 0xfff);
	strscpy(drvinfo->bus_info, dev_name(priv->dev), sizeof(drvinfo->bus_info));
}

static int telconic_get_ts_info(struct net_device *ndev, struct kernel_ethtool_ts_info *info)
{
	struct telconic_priv *priv = netdev_priv(ndev);

	ethtool_op_get_ts_info(ndev, info);

	if (!priv->tdev->ptp_clock)
		return 0;

	info->phc_index = ptp_clock_index(priv->tdev->ptp_clock);
	info->so_timestamping |= SOF_TIMESTAMPING_TX_HARDWARE | SOF_TIMESTAMPING_RX_HARDWARE |
				 SOF_TIMESTAMPING_RAW_HARDWARE;
	info->tx_types = BIT(HWTSTAMP_TX_OFF) | BIT(HWTSTAMP_TX_ON);
	info->rx_filters = BIT(HWTSTAMP_FILTER_NONE) | BIT(HWTSTAMP_FILTER_ALL);

	return 0;
}

/* The MACs only run at 25G */
static int telconic_get_link_ksettings(struct net_device *ndev,
				       struct ethtool_link_ksettings *cmd)
{
	cmd->base.speed = SPEED_25000;
	cmd->base.duplex = DUPLEX_FULL;
	cmd->base.autoneg = AUTONEG_DISABLE;
	cmd->base.port = PORT_OTHER;

	return 0;
}

static int telconic_get_sset_count(struct net_device *ndev, int sset)
{
	return sset == ETH_SS_STATS ? TELCONIC_CNT_N : -EOPNOTSUPP;
}

static void telconic_get_strings(struct net_device *ndev, u32 sset, u8 *data)
{
	if (sset == ETH_SS_STATS)
		memcpy(data, telconic_cnt_names, sizeof(telconic_cnt_names));
}

static void telconic_get_ethtool_stats(struct net_device *ndev, struct ethtool_stats *stats,
				       u64 *data)
{
	struct telconic_priv *priv = netdev_priv(ndev);

	if (netif_running(ndev))
		telconic_update_counters(priv, false);

	spin_lock_bh(&priv->cnt_lock);
	memcpy(data, priv->cnt, sizeof(priv->cnt));
	spin_unlock_bh(&priv->cnt_lock);
}

const struct ethtool_ops telconic_ethtool_ops = {
	.get_drvinfo = telconic_get_drvinfo,
	.get_link = ethtool_op_get_link,
	.get_link_ksettings = telconic_get_link_ksettings,
	.get_ts_info = telconic_get_ts_info,
	.get_sset_count = telconic_get_sset_count,
	.get_strings = telconic_get_strings,
	.get_ethtool_stats = telconic_get_ethtool_stats,
};
