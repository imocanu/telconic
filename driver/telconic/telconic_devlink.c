// SPDX-License-Identifier: GPL
// telconic: derived from taxi/src/cndm/modules/cndm/cndm_devlink.c (modified). Original notices kept below.
/*

Copyright (c) 2025 FPGA Ninja, LLC

Authors:
- Alex Forencich

*/

#include "telconic.h"

static int telconic_devlink_info_get(struct devlink *devlink,
				     struct devlink_info_req *req,
				     struct netlink_ext_ack *extack)
{
	struct telconic_dev *tdev = devlink_priv(devlink);
	char str[32];
	int ret;

	snprintf(str, sizeof(str), "%08x", tdev->fpga_id);

	ret = devlink_info_version_fixed_put(req, "fpga.id", str);
	if (ret)
		return ret;

	snprintf(str, sizeof(str), "%08x", tdev->board_id);

	ret = devlink_info_version_fixed_put(req, DEVLINK_INFO_VERSION_GENERIC_BOARD_ID, str);
	if (ret)
		return ret;

	snprintf(str, sizeof(str), "%d.%d.%d", tdev->board_ver >> 20,
		(tdev->board_ver >> 12) & 0xff, tdev->board_ver & 0xfff);

	ret = devlink_info_version_fixed_put(req, DEVLINK_INFO_VERSION_GENERIC_BOARD_REV, str);
	if (ret)
		return ret;

	snprintf(str, sizeof(str), "%08x", tdev->fw_id);

	ret = devlink_info_version_running_put(req, "fw.id", str);
	if (ret)
		return ret;

	snprintf(str, sizeof(str), "%d.%d.%d", tdev->fw_ver >> 20,
		(tdev->fw_ver >> 12) & 0xff, tdev->fw_ver & 0xfff);

	ret = devlink_info_version_running_put(req, "fw.version", str);
	if (ret)
		return ret;

	ret = devlink_info_version_running_put(req, DEVLINK_INFO_VERSION_GENERIC_FW, str);
	if (ret)
		return ret;

	ret = devlink_info_version_running_put(req, "fw.build_date", tdev->build_date_str);
	if (ret)
		return ret;

	snprintf(str, sizeof(str), "%08x", tdev->git_hash);

	ret = devlink_info_version_running_put(req, "fw.git_hash", str);
	if (ret)
		return ret;

	snprintf(str, sizeof(str), "%08x", tdev->release_info);

	ret = devlink_info_version_running_put(req, "fw.rel_info", str);
	if (ret)
		return ret;

	return ret;
}

static const struct devlink_ops telconic_devlink_ops = {
	.info_get = telconic_devlink_info_get,
};

struct devlink *telconic_devlink_alloc(struct device *dev)
{
	return devlink_alloc(&telconic_devlink_ops, sizeof(struct telconic_dev), dev);
}
