// SPDX-License-Identifier: GPL
/*
 * telconic: hardware drop and error counters
 *
 * The hardware counters are 32 bits wide, wrap, and are only cleared by a
 * reset (see telconic_nic_drop_cnt.sv).
 */

#include "telconic.h"

/* With discard set, events since the last call are not counted */
void telconic_update_counters(struct telconic_priv *priv, bool discard)
{
	u32 val;
	int k;

	spin_lock_bh(&priv->cnt_lock);
	for (k = 0; k < TELCONIC_CNT_N; k++) {
		val = ioread32(priv->port_addr + TELCONIC_PORT_REG_CNT(k));
		if (!discard)
			priv->cnt[k] += val - priv->cnt_last[k];
		priv->cnt_last[k] = val;
	}
	spin_unlock_bh(&priv->cnt_lock);
}

void telconic_get_stats64(struct net_device *ndev, struct rtnl_link_stats64 *stats)
{
	struct telconic_priv *priv = netdev_priv(ndev);

	dev_get_tstats64(ndev, stats);

	/* while the port is closed, every received frame counts as dropped */
	if (netif_running(ndev))
		telconic_update_counters(priv, false);

	spin_lock_bh(&priv->cnt_lock);
	stats->rx_missed_errors = priv->cnt[TELCONIC_CNT_RX_NO_DESC] +
				  priv->cnt[TELCONIC_CNT_RX_OVERFLOW];
	stats->rx_length_errors = priv->cnt[TELCONIC_CNT_RX_OVERSIZE] +
				  priv->cnt[TELCONIC_CNT_RX_BUF_SHORT];
	stats->rx_crc_errors = priv->cnt[TELCONIC_CNT_RX_BAD_FRAME];
	stats->rx_errors = stats->rx_length_errors + stats->rx_crc_errors;
	stats->tx_errors = priv->cnt[TELCONIC_CNT_TX_OVERSIZE];
	spin_unlock_bh(&priv->cnt_lock);
}
