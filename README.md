# neorv32-vidor-4000

## NEORV32 on the MKR Vidor 4000

FPGA DAQ and coprocessor experiments for the Arduino MKR Vidor 4000. The current
design combines a NEORV32 soft core, memory-mapped CAN and SPI peripherals,
on-board SDRAM support, and a SAMD21/WiFiNINA link.

## Repository layout

- `vidor_daq_vhdl/vhdl_daq/`: Quartus project, RTL, firmware, constraints, and simulations.
- `neorv32-main/`: NEORV32 source dependency, retained with its upstream license.
- `Sketch/`: SAMD21 sketch, web dashboard, and generated FPGA image headers.
- `esp32Node/`: ESP32 TWAI test node.
- `flash_vidor.ps1`: build and flash helper.
- `recover_vidor.ps1`: recovery workflow; its official Arduino payload is downloaded separately.
- `README_flash_vidor.md`: board setup, pinout, WiFi, and flash details.

## Getting started

1. Install the required Arduino SAMD board package and libraries described in
   [README_flash_vidor.md](README_flash_vidor.md). The deprecated Vidor board
   core should remain at the already-installed version.
2. Copy `Sketch/project_secrets.example.h` to `Sketch/project_secrets.h` and set
   a private access-point password. The local secrets file is ignored by Git.
3. Install Quartus Prime Lite and Arduino CLI. The licensed Vidor
   `makeCompositeBinary` utility is included under `tools/`.
4. From this directory, build and upload with (pass `-CompositeDir` if the
   utility is installed in a different location):

   ```powershell
   .\flash_vidor.ps1 -RebuildFirmware -CompileFpga
   ```

The recovery helper uses the official Arduino Vidor recovery archive, documented
in [`tools/recovery/README.md`](tools/recovery/README.md). Quartus is a local
prerequisite and is intentionally not included.

The helper writes the FPGA image into QSPI through the sketch. See the detailed
flash guide for incremental build options and hardware diagnostics.

## Design status

The active FPGA top-level is `MKRVIDOR4000_neorv32_top`. The current board
firmware has been observed booting the FPGA, reporting the D7 heartbeat and
FPGA UART traffic, and starting the `VidorDAQ` access point. The web dashboard
shows the latest CAN status and received frame at `http://192.168.4.1/`.

Physical CAN-bus validation and the planned CAN-FD/10Base-T1/Octo-SPI features
remain separate follow-up work; see the project notes before treating them as
implemented or hardware-verified.
