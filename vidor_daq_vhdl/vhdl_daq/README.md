# NEORV32 DAQ FPGA project

This directory contains the Quartus project, RTL, firmware, constraints, and
simulation sources for the MKR Vidor 4000. The active Quartus top-level is
`MKRVIDOR4000_neorv32_top`.

For board setup, the current pinout, build steps, and hardware status, see the
repository-root [README](../../README.md) and
[flash guide](../../README_flash_vidor.md).

## Main sources

- `rtl/MKRVIDOR4000_neorv32_top.vhd`: FPGA top-level and board pin wiring.
- `rtl/neorv32_daq_xbus.vhd`: memory-mapped CAN and SPI peripheral.
- `rtl/neorv32_sdram_xbus.vhd`, `rtl/sdram_ctrl.vhd`: SDRAM XBUS bridge and controller.
- `rtl/can_rx.vhd`, `rtl/can_tx.vhd`: CAN controller logic.
- `sw/neorv32_daq_main.c`: NEORV32 firmware.
- `project/vidor_daq.qsf`: Quartus project and device assignments.

The CAN controller operates through an external 3.3 V CAN transceiver. Check
the root pinout table before wiring the bus; old notes in this directory used
an obsolete pin assignment.

## SDRAM simulation

The on-board 4M x 16 SDRAM is mapped at `0xC0000000..0xC07FFFFF`. The SDRAM
controller and XBUS bridge are covered by the GHDL testbench:

```sh
ghdl -a --std=08 -frelaxed rtl/sdram_ctrl.vhd rtl/neorv32_sdram_xbus.vhd sim/sdram_model.vhd sim/tb_sdram_xbus.vhd
ghdl -e --std=08 -frelaxed tb_sdram_xbus
ghdl -r --std=08 -frelaxed tb_sdram_xbus --stop-time=3ms
```
