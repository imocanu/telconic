// SPDX-License-Identifier: CERN-OHL-S-2.0
// Settings of the RoCEv2 core. The data width and PMTU must match
// telconic_pkg (NET_W, PMTU_BYTES).
#pragma once
#include <stdint.h>

#define RETRANS_EN

const unsigned DATA_WIDTH = 512;
const uint16_t MAX_QPS = 256;

const uint16_t PMTU = 4096;
const uint16_t PMTU_WORDS = PMTU / (DATA_WIDTH/8);

static const uint32_t PCIE_BATCH_PKG = 12;
static const uint32_t PCIE_BATCH_SIZE = PMTU * PCIE_BATCH_PKG;
