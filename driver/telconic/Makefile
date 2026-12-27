# SPDX-License-Identifier: GPL
# telconic: derived from taxi/src/cndm/modules/cndm/Makefile (Copyright (c) 2025 FPGA Ninja)

ifneq ($(KERNELRELEASE),)

obj-m += telconic.o
telconic-y += telconic_main.o
telconic-y += telconic_devlink.o
telconic-y += telconic_irq.o
telconic-y += telconic_cmd.o
telconic-y += telconic_netdev.o
telconic-y += telconic_ethtool.o
telconic-y += telconic_stats.o
telconic-y += telconic_ptp.o
telconic-y += telconic_eq.o
telconic-y += telconic_cq.o
telconic-y += telconic_sq.o
telconic-y += telconic_rq.o

else

KDIR ?= /lib/modules/$(shell uname -r)/build

all: modules

help modules modules_install clean:
	$(MAKE) -C $(KDIR) M=$(CURDIR) $@

install: modules_install

.PHONY: all help modules modules_install clean install

endif
