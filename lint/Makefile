# SPDX-License-Identifier: CERN-OHL-S-2.0
#
# Verilator lint for telconic (run on Linux / WSL)
#
#   make                 lint telconic_pcie_us with the null RoCE engine
#   make TOP=telconic
#   make ROCE_HLS=1      add the RoCE stack (engine/engine_hls.f); needs a
#                        definition of the HLS core telconic_rocev2_ip
#
# All sources are inside the project (rtl/); no external repositories needed.

RTL_DIR = ../rtl
TOP ?= telconic_pcie_us

SOURCES = $(RTL_DIR)/$(TOP).f
INCDIRS = +incdir+$(RTL_DIR)/engine/roce

ifeq ($(ROCE_HLS), 1)
	SOURCES += $(RTL_DIR)/engine/engine_hls.f
	DEFINES += +define+TELCONIC_ROCE_HLS
endif

# expand .f file lists (paths are relative to each list's directory)
process_f_file = $(call process_f_files,$(addprefix $(dir $1),$(shell cat $1)))
process_f_files = $(foreach f,$1,$(if $(filter %.f,$f),$(call process_f_file,$f),$f))
uniq_base = $(if $1,$(call uniq_base,$(foreach f,$1,$(if $(filter-out $(notdir $(lastword $1)),$(notdir $f)),$f,))) $(lastword $1))
FILES := $(call uniq_base,$(call process_f_files,$(SOURCES)))

# packages must be parsed before their users
PKGS := $(filter %_pkg.sv,$(FILES))
FILES := $(PKGS) $(filter-out %_pkg.sv,$(FILES))

VERILATOR ?= verilator

lint:
	$(VERILATOR) --lint-only -Wall -Wno-fatal \
		-Wno-UNUSEDSIGNAL -Wno-UNUSEDPARAM -Wno-PINCONNECTEMPTY \
		--top-module $(TOP) -GSIM=1\'b1 $(INCDIRS) $(DEFINES) $(FILES)

files:
	@echo $(FILES) | tr ' ' '\n'

.PHONY: lint files
