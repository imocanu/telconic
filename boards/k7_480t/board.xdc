# SPDX-License-Identifier: CERN-OHL-S-2.0
#
# Pins of the K7-480T card that every design needs (as in the tpm-v project).

# 50 MHz oscillator
set_property -dict {PACKAGE_PIN AA28 IOSTANDARD LVCMOS18} [get_ports clk_50mhz_i]
create_clock -name clk_50mhz -period 20.000 [get_ports clk_50mhz_i]

# Board reset. A low level here resets the whole card and configuration never
# finishes, so every design must drive it high.
set_property -dict {PACKAGE_PIN AC24 IOSTANDARD LVCMOS18 PULLTYPE PULLUP} [get_ports board_rst_no]

# LEDs, active high: 0 red, 1 green, 2 yellow
set_property -dict {PACKAGE_PIN P30 IOSTANDARD LVCMOS18} [get_ports {led_o[0]}]
set_property -dict {PACKAGE_PIN M30 IOSTANDARD LVCMOS18} [get_ports {led_o[1]}]
set_property -dict {PACKAGE_PIN N30 IOSTANDARD LVCMOS18} [get_ports {led_o[2]}]

# LEDs and the board reset are not timed
set_false_path -to [get_ports {led_o[*] board_rst_no}]

# Configuration: banks 14 and 15 run at 1.8 V, flash is BPI x16.
set_property CFGBVS GND [current_design]
set_property CONFIG_VOLTAGE 1.8 [current_design]
set_property CONFIG_MODE BPI16 [current_design]
set_property BITSTREAM.GENERAL.COMPRESS TRUE [current_design]
# Vivado pulls unused pins down by default, which resets the card through AC24.
set_property BITSTREAM.CONFIG.UNUSEDPIN PULLUP [current_design]

# the lock of the clock generator only resets
set_false_path -to [get_pins {rst_sync_reg_reg[*]/PRE}]
