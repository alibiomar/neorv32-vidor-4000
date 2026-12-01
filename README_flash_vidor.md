# MKR Vidor 4000: NEORV32 DAQ (SPI sensors + CAN + WiFi)

## Status

### Verified on the current board build

- FPGA heartbeat on D7 toggles at about 5-6 edges/second.
- FPGA UART output reaches the SAMD21 USB serial port.
- WiFiNINA starts the `VidorDAQ` access point at `192.168.4.1`.
- The raw UART TCP service and CAN dashboard have both been observed running.

The following CAN controller, XBUS, and SDRAM verification is still limited to
simulation or requires additional hardware testing:

```text
CAN 2.0A/B controller: receiver, transmitter, ACK, arbitration, RX FIFO,
sticky error register, level IRQ, configurable bit timing (GHDL simulation)
XBUS: one ACK per transaction, err_o on invalid access (GHDL simulation)
SDRAM controller: behavioral model testbench (GHDL)
```

Physical CAN-bus reception/transmission and the ESP32 TWAI node still need
validation with a connected CAN transceiver and bus.

## Pinout

All pins are 3.3 V logic. Names are the top-level ports of `MKRVIDOR4000_neorv32_top.vhd`.

### Function by header pin

| Header pin | FPGA port       | Dir    | Function                                   |
|------------|-----------------|--------|--------------------------------------------|
| D0         | `bMKR_D(0)`     | out    | NEORV32 UART TX (to SAMD `FpgaUart` RX, SERCOM3) |
| D1         | `bMKR_D(1)`     | out    | CAN TXD (to transceiver D)                 |
| D2         | `bMKR_D(2)`     | in     | CAN RXD (from transceiver R)               |
| D3         | `bMKR_D(3)`     | out    | SPI SCLK (shared)                          |
| D4         | `bMKR_D(4)`     | out    | SPI CS6                                    |
| D5         | `bMKR_D(5)`     | out    | SPI CS7                                    |
| D6         | `bMKR_D(6)`     | Z      | Unused                                     |
| D7         | `bMKR_D(7)`     | out    | FPGA heartbeat                             |
| D8         | `bMKR_D(8)`     | in     | NINA pass-through: MOSI (SAMD to `bWM_PIO36`) |
| D9         | `bMKR_D(9)`     | in     | NINA pass-through: SCK (SAMD to `bWM_PIO29`)   |
| D10        | `bMKR_D(10)`    | out    | NINA pass-through: MISO (from `bWM_PIO1`)  |
| D11        | `bMKR_D(11)`    | out    | SPI MOSI (shared)                          |
| D12        | `bMKR_D(12)`    | in     | SPI MISO (shared)                          |
| D13        | `bMKR_D(13)`    | out    | NINA pass-through: UART TX to SAMD         |
| D14        | `bMKR_D(14)`    | in     | NINA pass-through: UART RX from SAMD       |
| A0         | `bMKR_A(0)`     | out    | SPI CS0                                    |
| A1         | `bMKR_A(1)`     | out    | SPI CS1                                    |
| A2         | `bMKR_A(2)`     | out    | SPI CS2                                    |
| A3         | `bMKR_A(3)`     | out    | SPI CS3                                    |
| A4         | `bMKR_A(4)`     | out    | SPI CS4                                    |
| A5         | `bMKR_A(5)`     | in     | NINA pass-through: RESET (to `oWM_RESET`)  |
| A6         | `bMKR_A(6)`     | in     | NINA pass-through: GPIO0 (to `bWM_PIO27`)  |
| AREF       | `bMKR_AREF`     | out    | SPI CS5                                    |

Other FPGA pins:

| FPGA port                                  | Function                                  |
|--------------------------------------------|-------------------------------------------|
| `iCLK`                                     | Board clock input (PLL makes 24 MHz)      |
| `iRESETn`                                  | Board reset input                         |
| `oSAM_INT` -> `bWM_PIO28`                  | NINA chip select (SAMD PB9)               |
| `bWM_PIO7` -> `iSAM_INT`                   | NINA ACK (to SAMD PA28)                   |
| `bWM_PIO31`, `bWM_PIO35`                   | Tri-stated                                |
| `bPEX_PIN12/14/16/20/28/30/32/42/44..49`   | Unused, tri-stated                        |

### NINA pass-through (WiFiNINA 1.1.0)

The FPGA connects the SAMD21 to the NINA (ESP32) module using the stock `nina-fw`
SPI signal mapping. The custom FPGA bitstream does not contain the stock Vidor
mailbox GPIO/SPI IP. WiFiNINA 1.1.0 is vendored under `Sketch/src`; its
`utility/spi_drv.cpp` uses native SAMD pins and hardware `SPI` for this project.
The flash script adds the local source include path and the sketch includes this
vendored copy directly.
The local VidorPeripherals `src/VidorFPGA.cpp` also needs its bundled-image
block disabled (the project sketch supplies the only `.fpga_bitstream` and
`.fpga_bitstream_signature` sections). The bundled payload can be enabled again
with `VIDOR_USE_BUNDLED_BITSTREAM` when building a stock VidorPeripherals sketch.

| Signal   | SAMD side         | NINA side             |
|----------|-------------------|-----------------------|
| CIPO     | D10               | `bWM_PIO1`            |
| COPI     | D8                | `bWM_PIO36`           |
| SCK      | D9                | `bWM_PIO29`           |
| CS       | `oSAM_INT` (PB9)  | `bWM_PIO28`           |
| ACK      | `iSAM_INT` (PA28) | `bWM_PIO7`            |
| GPIO0    | A6                | `bWM_PIO27`           |
| RESET    | A5                | `oWM_RESET`           |
| UART     | D14 TX / D13 RX   | `oWM_RX` / `iWM_TX`   |

The NINA firmware must be Arduino's `nina-fw` (SPI mode).
Keep the SAMD pins D8..D14, A5 and A6 as inputs for anything else. They belong to the pass-through.

### SPI bus (8 ADXL345 modules, GY-291)

| GY-291 pin | Connect to                        |
|------------|-----------------------------------|
| VCC        | 3.3 V (use 3.3 V, not 5 V)        |
| GND        | GND                               |
| SCL        | D3 (SCLK), shared by all 8        |
| SDA        | D4 (MOSI), shared by all 8        |
| SDO        | D12 (MISO), shared by all 8       |
| CS         | A0..A4, AREF, D4, D5 = sensor 0..7 |
| INT1, INT2 | Not connected                     |

Use a 10 kOhm pull-up to 3.3 V on each CS line.
SPI mode 3, 3 MHz by default (ADXL345 maximum is 5 MHz).

### CAN (SN65HVD230 modules, 3.3 V)

| FPGA side module  | Connect to        |
|-------------------|-------------------|
| 3.3 V / GND       | 3.3 V / GND       |
| D (TXD)           | D1                |
| R (RXD)           | D2                |

| ESP32 side module | Connect to        |
|-------------------|-------------------|
| 3.3 V / GND       | 3.3 V / GND       |
| D (TXD)           | GPIO5             |
| R (RXD)           | GPIO4             |

Bus: CANH to CANH, CANL to CANL, common ground between all boards.
120 Ohm termination at each end of the bus only (check the resistor already fitted on each module).
Bit rate: 500 kbit/s.

### UART

- SAMD USB serial: normally COM8 (bootloader port COM9, may differ)
- FPGA UART TX: D0. The SAMD receives it on a second UART (`FpgaUart`, SERCOM3, RX = D0, 115200 8N1).
- FPGA UART RX: not connected (tied high). The NEORV32 UART is transmit-only.
- `Serial1` (D13/D14) is not used by the sketch. These pins carry the NINA UART.
- The SAMD sketch reads FPGA UART output from `FpgaUart` (D0) and copies it to USB
  at 115200 baud and to the connected TCP client.

### WiFi (own access point)

- `Sketch/Sketch.ino` makes the board its own WPA2 access point. No router needed.
- SSID and password are configured in the local, Git-ignored
  `Sketch/project_secrets.h`; copy `Sketch/project_secrets.example.h` and set a
  private password of at least 8 characters. The AP uses channel 6 and board IP
  `192.168.4.1`.
- It serves a TCP server on port 5000. Every FPGA text line goes to the connected client, for example
  `nc 192.168.4.1 5000` after joining the `VidorDAQ` network. One client at a time.
- Open `http://192.168.4.1/` after joining the access point for the live CAN dashboard.
  The CAN status and latest received frame update in place about once per second; `/api`
  provides their current values as JSON. Requests are serialized so a slow response cannot
  cause overlapping polls. This is separate from the raw UART stream on port 5000.
- The AP is restarted every 15 s if it stops listening.
- Use the vendored Arduino `WiFiNINA` 1.1.0 copy in `Sketch/src`. It uses SAMD
  hardware `SPI` (D8-D10) and
  direct SAMD control pins (A5, A6, PA28, PB9); it must not use the stock
  Vidor mailbox GPIO/SPI peripheral. The deprecated MKR Vidor board core remains
  at its installed version; no board-core update is required.

### Pins that need care

`defines.h` and `jtag.h` name Arduino pins 12, 13, 14 and 15 as TDI, TCK, TMS and TDO.
These overlap D12, D13, D14 and A0 in this design. I have not confirmed on the schematic how these are
wired, so treat these four pins as shared with JTAG while the FPGA is being loaded:
avoid heavy external loads on D12, D13, D14 and A0 (SPI CS0), and expect their levels to move during the JTAG step.
The sketch releases them to inputs after `FPGA.begin()`.

## Register map (XBUS at 0xF0000000, word index = byte offset / 4)

| Word | Byte | Name            | Access | Function |
|------|------|-----------------|--------|----------|
| 0    | 0x00 | CAN_STATUS      | R      | [0] RX_AVAIL [1] RX_FULL [2] TX_BUSY [3] TX_DONE [4] ERR [5] IRQ [15:8] RX_COUNT |
| 1    | 0x04 | CAN_ID          | R      | FIFO head, identifier [28:0] |
| 2    | 0x08 | CAN_FLAGS       | R      | [5] IDE [4] RTR [3:0] DLC |
| 3    | 0x0C | CAN_DATA_HI     | R      | Data bytes 0-3 |
| 4    | 0x10 | CAN_DATA_LO     | R      | Data bytes 4-7 |
| 5    | 0x14 | CAN_POP         | W      | Any write pops the FIFO head |
| 6    | 0x18 | CAN_ERR         | R/W1C  | [0] RX_ERR [1] RX_OVR [2] ARB_LOST [3] BIT_ERR [4] ACK_ERR [5] TX_REJECT [6] SPI_REJECT [8] TX_DONE |
| 7    | 0x1C | CAN_CTRL        | R/W    | [0] IRQ_RX_EN [1] IRQ_ERR_EN [2] IRQ_TX_EN [3] ACK_EN (default on) |
| 8-15 | 0x20 | SPI_TX0..7      | W      | Start a transfer with CS n |
| 8    | 0x20 | SPI_BUSY        | R      | Bit for the selected channel |
| 9    | 0x24 | SPI_DONE        | R      | Bit n = channel n finished (cleared on start) |
| 16-23| 0x40 | SPI_RX0..7      | R      | Last result per channel, right-aligned |
| 24   | 0x60 | CAN_BAUD        | R/W    | [15:0] BRP [21:16] NTQ [29:24] TSEG1 |
| 25   | 0x64 | CAN_TX_ID       | R/W    | [28:0] |
| 26   | 0x68 | CAN_TX_FLAGS    | R/W    | [5] IDE [4] RTR [3:0] DLC |
| 27   | 0x6C | CAN_TX_DATA_HI  | R/W    | Bytes 0-3 |
| 28   | 0x70 | CAN_TX_DATA_LO  | R/W    | Bytes 4-7 |
| 29   | 0x74 | CAN_TX_CMD      | W      | [0] START [1] ABORT; read [0] TX_BUSY |
| 30   | 0x78 | SPI_CFG         | R/W    | [0] CPOL [1] CPHA [2] CS_HOLD [13:8] NBITS (0 = 32) [31:16] DIV. Reset 0x00032003 |
| 34   | 0x88 | HANDSHAKE       | R/W    | "N2RE" handshake / heartbeat |

Unmapped words, writes to read-only words, a bad `CAN_BAUD`, or `SPI_CFG` written while busy
give a bus error (`err_o`).

Default CAN timing at 24 MHz: BRP 2, NTQ 16, TSEG1 11 gives 500 kbit/s.
For a 48 MHz clock use BRP 5.

The NEORV32 firmware (`sw/neorv32_daq_main.c`) only uses XBUS and UART0, so it does not depend on the pinout.

## CAN notes

- The controller transmits and receives, and ACKs frames from other nodes.
- Own transmitted frames are not stored in the RX FIFO.
- Arbitration loss retries automatically; bit error and ACK error stop the transmit and set a sticky flag.
- No error frames, no error counters or bus-off handling, no acceptance filter.

No CAN frames in the monitor means one or more of these is true:

- No CANH/CANL activity reaches D2
- The transceiver is absent or not powered
- Termination or common ground is missing
- The other node uses a bit rate other than 500 kbit/s
- No valid frame has reached the receiver

`ERR=0x00000001` on an unconnected bus is receive noise on a floating input.

## SPI notes

- The firmware prints `SPI` (raw first-frame word per channel).
- Zeros on the `SPI` line mean no valid reply: wrong wiring, no power, MISO stuck low, or an old bitstream.
- Counts to g: full-resolution mode is about 3.9 mg per count (about 256 counts per g in +/-2 g).
- Changing sensor type: edit `neorv32_daq_main.c` (`SENSOR_CFG_16`, `SENSOR_CFG_32`, init and read functions).
  The mode, clock and frame width are runtime registers.

## Flash script

The script is [flash_vidor.ps1](flash_vidor.ps1). Run it from the repository root.

```powershell
.\flash_vidor.ps1
```

Full build and load:

```powershell
.\flash_vidor.ps1 -RebuildFirmware -CompileFpga
```

After changing only the NEORV32 firmware:

```powershell
.\flash_vidor.ps1 -RebuildFirmware -CompileFpga
```

After changing only FPGA RTL:

```powershell
.\flash_vidor.ps1 -CompileFpga
```

The script:

1. Optionally builds the NEORV32 firmware (`-RebuildFirmware`) and compiles the FPGA (`-CompileFpga`).
2. Converts the SOF to TTF and creates `Sketch/app.h` and `Sketch/signature.h`.
3. Compiles and uploads the SAMD21 sketch, which writes the FPGA image to QSPI.

Details:

- COM ports are found by USB VID/PID (`2341:8056` sketch, `2341:0056` bootloader), not hard coded.
- `makeCompositeBinary.exe` must be available in the Vidor tools directory; pass its directory with `-CompositeDir` if it is not found automatically.
- Set up `Sketch/project_secrets.h` from the example before compiling. Use WiFiNINA 1.1.0 with the custom-bitstream compatibility patch.
- The separate recovery workflow is `recover_vidor.ps1`. Its official Arduino recovery archive is not stored in this repository; see [`tools/recovery/README.md`](tools/recovery/README.md).

Manual upload of the sketch:

```powershell
$cli = "C:\Program Files\Arduino CLI\arduino-cli.exe"
$sketch = Join-Path (Get-Location) "Sketch"
$buildFlags = 'compiler.cpp.extra_flags=-I"' + (Join-Path $sketch "src") + '"'
& $cli compile --fqbn arduino:samd:mkrvidor4000 --build-property $buildFlags $sketch
& $cli upload -p COM8 --fqbn arduino:samd:mkrvidor4000 $sketch
```

Use the COM port the board has at that moment.

## Known issues

- The WiFi sketch is larger than the old bridge sketch (WiFiNINA). Flash size is not checked yet.
- The core pin table lists D0 as a plain digital pin, so the sketch sets SERCOM3 on D0 by hand with `pinPeripheral(0, PIO_SERCOM)` after `begin()`.
- Not production-ready: no error frames, no timing constraints reviewed, no hardware soak test.

## Rebuild from source

Use the flash script options above to rebuild the software, FPGA image, or SAMD21
sketch as needed. After upload, open the SAMD21 serial port at 115200 baud to
check the startup message, D7 heartbeat, and FPGA UART output.