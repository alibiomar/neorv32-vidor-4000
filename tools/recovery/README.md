# Vidor FPGA recovery assets

The recovery helper is [`../../recover_vidor.ps1`](../../recover_vidor.ps1).
The recovery payload and Windows utilities are not copied into this repository
because the original archive does not include redistribution terms.

Download the official Arduino archive:

<https://downloads.arduino.cc/tools/VidorFPGARecovery.zip>

Extract it under this directory, then run `recover_vidor.ps1` from the
repository root. The helper also accepts an alternate extracted directory with
`-Dir`.

The recovery operation rewrites the FPGA bootloader. Use it only when normal
FPGA configuration/recovery has failed, and follow the included Windows
instructions.
