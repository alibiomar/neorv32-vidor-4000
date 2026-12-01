MARCH = rv32imc_zicsr_zifencei

EFFORT = -Os

RISCV_PREFIX ?= riscv32-unknown-elf-

USER_FLAGS += -Wl,--defsym,__neorv32_rom_size=16k
USER_FLAGS += -Wl,--defsym,__neorv32_ram_size=8k

APP_SRC = neorv32_daq_main.c
APP_INC = -I .

NEORV32_HOME ?= ../../../neorv32-main

include $(NEORV32_HOME)/sw/common/common.mk
