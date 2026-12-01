# Vendored WiFiNINA source

This is the Arduino WiFiNINA 1.1.0 `src` tree, copied from the installed
library and retained here so the sketch can build with its custom Vidor
bitstream compatibility changes. Original copyright and license notices are
preserved in the source files; the LGPL 2.1 text is in
`LICENSE-LGPL-2.1.txt`.

The local `utility/spi_drv.cpp` uses SAMD hardware SPI and direct SAMD control
pins because this project's FPGA image does not provide the stock Vidor
mailbox GPIO/SPI peripheral.

Upstream: <https://github.com/arduino-libraries/WiFiNINA>
