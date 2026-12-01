param(
  [string]$ProjectDir = "",
  [string]$SketchDir  = "",
  [string]$SofFile    = "",
  [string]$ArduinoCli = "C:\Program Files\Arduino CLI\arduino-cli.exe",
  [string]$QuartusCpf = "C:\altera_lite\25.1std\quartus\bin64\quartus_cpf.exe",
  [string]$QuartusSh  = "C:\altera_lite\25.1std\quartus\bin64\quartus_sh.exe",
  [string]$BashExe    = "C:\msys64\usr\bin\bash.exe",
  [string]$CompositeDir = "",
  [string]$SerialPort = "",
  [string]$WifiLibDir = "",
  [switch]$RebuildFirmware,
  [switch]$CompileFpga,
  [switch]$Force,           # set force flag in signature.h
  [switch]$NoCompress,      # TTF without bitstream_compression (test)
  [switch]$NoUpload,        # build app.h / signature.h only
  [switch]$NoCheck          # skip serial heartbeat check
)

# Persistent flow: .sof -> .ttf -> makeCompositeBinary -> app.h + signature.h (verbatim) -> sketch upload.
# Upload writes the bitstream to QSPI; FPGA.begin() in the sketch loads it.
# Design survives power cycle. Replaces JTAG-only flow (its design was overwritten
# by FPGA.begin() reloading the stale QSPI image).

$ErrorActionPreference = "Stop"

if ([string]::IsNullOrWhiteSpace($ProjectDir)) {
  $ProjectDir = Join-Path $PSScriptRoot "vidor_daq_vhdl\vhdl_daq"
}
if ([string]::IsNullOrWhiteSpace($SketchDir)) {
  $SketchDir = Join-Path $PSScriptRoot "Sketch"
}
if ([string]::IsNullOrWhiteSpace($CompositeDir)) {
  $candidates = @(
    (Join-Path $PSScriptRoot "tools\makeCompositeBinary"),
    (Join-Path $PSScriptRoot "VidorBitstream-release\VidorBitstream-release\TOOLS\makeCompositeBinary")
  )
  foreach ($candidate in $candidates) {
    if (Test-Path (Join-Path $candidate "makeCompositeBinary.exe")) {
      $CompositeDir = $candidate
      break
    }
  }
}
if ([string]::IsNullOrWhiteSpace($CompositeDir)) {
  throw "makeCompositeBinary.exe not found. Pass its folder with -CompositeDir."
}

$fqbn         = "arduino:samd:mkrvidor4000"
$bash         = $BashExe
$quartusSh    = $QuartusSh

$VidorVid     = "0x2341"
$VidorAppPid  = "0x8056"
$VidorBootPid = "0x0056"

if ([string]::IsNullOrWhiteSpace($SofFile)) { $SofFile = Join-Path $ProjectDir "project\output_files\vidor_daq.sof" }

$AppHeader       = Join-Path $SketchDir "app.h"
$SignatureHeader = Join-Path $SketchDir "signature.h"

if (-not (Test-Path $ArduinoCli)) { throw "Arduino CLI not found: $ArduinoCli" }
if (-not (Test-Path $QuartusCpf)) { throw "Quartus CPF not found: $QuartusCpf" }
if (-not (Test-Path $ProjectDir)) { throw "Project directory not found: $ProjectDir" }
if (-not (Test-Path $SketchDir))  { throw "Sketch directory not found: $SketchDir" }

# ---------------------------------------------------------------------------
# Optional firmware rebuild / FPGA compile
# ---------------------------------------------------------------------------

if ($RebuildFirmware) {
  if (-not (Test-Path $bash)) { throw "MSYS2/bash not found: $bash" }
  Write-Host "`nBuilding NEORV32 DAQ firmware..." -ForegroundColor Cyan
  $swDir = (Resolve-Path (Join-Path $ProjectDir "sw")).Path.Replace("\", "/")
  if ($swDir -match '^([A-Za-z]):/(.*)$') { $swDir = "/" + $matches[1].ToLower() + "/" + $matches[2] }
  $bashCommand = "export PATH=/c/msys64/ucrt64/bin:/usr/bin:`$PATH; cd '$swDir' && make clean && make install"
  & $bash -lc $bashCommand
  if ($LASTEXITCODE -ne 0) { throw "NEORV32 firmware build failed" }
}

if ($CompileFpga) {
  if (-not (Test-Path $quartusSh)) { throw "Quartus shell not found: $quartusSh" }
  Write-Host "`nCompiling FPGA project with Quartus..." -ForegroundColor Cyan
  Push-Location (Join-Path $ProjectDir "project")
  try { & $quartusSh --flow compile vidor_daq } finally { Pop-Location }
  if ($LASTEXITCODE -ne 0) { throw "Quartus FPGA compilation failed" }
}

if (-not (Test-Path $SofFile)) { throw "SOF file not found: $SofFile" }

# ---------------------------------------------------------------------------
# SOF -> TTF (compressed) -> bit-reversed app.h + signature.h
# ---------------------------------------------------------------------------

Write-Host "`nGenerating TTF from SOF..." -ForegroundColor Cyan
$TtfFile = [IO.Path]::ChangeExtension($SofFile, ".ttf")
Remove-Item $TtfFile -ErrorAction SilentlyContinue
$cpfOpt = if ($NoCompress) { "bitstream_compression=off" } else { "bitstream_compression=on" }
& $QuartusCpf -c -o $cpfOpt $SofFile $TtfFile
if ($LASTEXITCODE -ne 0) { throw "Quartus CPF failed with exit code $LASTEXITCODE" }
if (-not (Test-Path $TtfFile)) { throw "TTF file was not created: $TtfFile" }

Write-Host "Building composite image with makeCompositeBinary..." -ForegroundColor Cyan

$compositeDir = $CompositeDir
$compositeExe = Join-Path $compositeDir "makeCompositeBinary.exe"
if (-not (Test-Path $compositeExe)) { throw "makeCompositeBinary.exe not found: $compositeExe" }

Copy-Item $TtfFile (Join-Path $compositeDir "vidor_daq.ttf") -Force
$compositeOut = Join-Path $compositeDir "app.ttf"
Remove-Item $compositeOut -ErrorAction SilentlyContinue

Push-Location $compositeDir
try {
  $sig = & .\makeCompositeBinary.exe -i "vidor_daq.ttf:1:512" -o app.ttf -t 1
  $rc = $LASTEXITCODE
} finally { Pop-Location }

if ($rc -ne 0) { throw "makeCompositeBinary failed ($rc)" }
if (-not (Test-Path $compositeOut)) { throw "Composite output missing: $compositeOut" }
$sigText = ($sig -join "`r`n")
if ($sigText -notmatch "NO_BOOTLOADER" -or $sigText -notmatch "NO_USER_DATA") {
  throw "Unexpected signature output: $sigText"
}

if ($Force) {
  $before = $sigText
  $sigText = [regex]::Replace($sigText, '0x00, 0x00, 0x00, 0x00,(\s*//\s*force flag)', '0x01, 0x00, 0x00, 0x00,$1')
  if ($sigText -eq $before) { throw "Force flag line not found in signature output" }
  Write-Host "Force flag set." -ForegroundColor Yellow
}

# Official layout: signature.h = tool stdout verbatim, app.h = app.ttf verbatim
Copy-Item $compositeOut $AppHeader -Force
[IO.File]::WriteAllText($SignatureHeader, $sigText + "`r`n")

Write-Host ("Created app.h ({0} bytes text) and signature.h" -f (Get-Item $AppHeader).Length) -ForegroundColor Green
Write-Host $sigText

if ($NoUpload) { Write-Host "`nDone (no upload)." -ForegroundColor Green; return }

# ---------------------------------------------------------------------------
# Port helpers
# ---------------------------------------------------------------------------

function Get-VidorComPorts {
  param([string[]]$ProductIds = @($VidorAppPid, $VidorBootPid))
  $result = @()
  $json = & $ArduinoCli board list --format json 2>$null | Out-String
  if (-not [string]::IsNullOrWhiteSpace($json)) {
    try {
      $data = $json | ConvertFrom-Json
      $entries = if ($data.PSObject.Properties.Name -contains "detected_ports") { $data.detected_ports } else { $data }
      foreach ($entry in @($entries)) {
        $port = $entry.port
        if ($null -eq $port -or $port.protocol -ne "serial") { continue }
        $vid    = ([string]$port.properties.vid).ToLower()
        $prodId = ([string]$port.properties.pid).ToLower()
        if ($vid -eq $VidorVid.ToLower() -and $ProductIds -contains $prodId) { $result += [string]$port.address }
      }
    } catch { Write-Host "Arduino CLI port parsing failed." -ForegroundColor Yellow }
  }
  if ($result.Count -eq 0) {
    $devices = Get-PnpDevice -Class Ports -Status OK -ErrorAction SilentlyContinue
    foreach ($prodId in $ProductIds) {
      $hw = "VID_" + $VidorVid.Substring(2).ToUpper() + "&PID_" + $prodId.Substring(2).ToUpper()
      foreach ($device in $devices) {
        $ids = @()
        try { $ids = (Get-PnpDeviceProperty -InstanceId $device.InstanceId -KeyName "DEVPKEY_Device_HardwareIds" -ErrorAction SilentlyContinue).Data } catch {}
        if ($ids -match [regex]::Escape($hw)) {
          $m = [regex]::Match($device.FriendlyName, "(COM\d+)")
          if ($m.Success) { $result += $m.Groups[1].Value }
        }
      }
    }
  }
  return @($result | Select-Object -Unique)
}

function Wait-VidorPort {
  param([string[]]$ProductIds = @($VidorAppPid, $VidorBootPid), [int]$Attempts = 10, [int]$DelayMs = 500)
  for ($i = 0; $i -lt $Attempts; $i++) {
    $ports = @(Get-VidorComPorts -ProductIds $ProductIds)
    if ($ports.Count -gt 0) { return [string]$ports[0] }
    Start-Sleep -Milliseconds $DelayMs
  }
  return ""
}

function Enter-Bootloader {
  param([string]$Port = "")
  $boot = Wait-VidorPort -ProductIds @($VidorBootPid) -Attempts 1 -DelayMs 0
  if ($boot) { return $boot }
  if ([string]::IsNullOrWhiteSpace($Port)) { $Port = Wait-VidorPort -ProductIds @($VidorAppPid) -Attempts 4 }
  if (-not [string]::IsNullOrWhiteSpace($Port)) {
    Write-Host "1200-baud touch on $Port..." -ForegroundColor Yellow
    try {
      $s = New-Object System.IO.Ports.SerialPort($Port, 1200, "None", 8, "One")
      $s.Open(); $s.Close()
    } catch { Write-Host "Touch warning: $($_.Exception.Message)" -ForegroundColor Yellow }
  }
  $boot = Wait-VidorPort -ProductIds @($VidorBootPid) -Attempts 8
  if ($boot) { return $boot }
  Write-Host "Auto-reset failed. Double-tap reset now, then press Enter." -ForegroundColor Yellow
  [void](Read-Host)
  $boot = Wait-VidorPort -ProductIds @($VidorBootPid) -Attempts 20
  if (-not $boot) { throw "Bootloader COM port not found (VID 2341 PID 0056)." }
  return $boot
}

# ---------------------------------------------------------------------------
# Compile + upload sketch (writes bitstream to QSPI)
# ---------------------------------------------------------------------------

Write-Host "`nCompiling sketch (fresh build, no cache)..." -ForegroundColor Cyan
$args = @("compile", "--fqbn", $fqbn, "--clean")
if (-not [string]::IsNullOrWhiteSpace($WifiLibDir)) { $args += @("--library", $WifiLibDir) }
$localSrc = (Resolve-Path (Join-Path $SketchDir "src")).Path
$args += @("--build-property", "compiler.cpp.extra_flags=-I`"$localSrc`"")
& $ArduinoCli @args $SketchDir
if ($LASTEXITCODE -ne 0) { throw "Sketch compile failed" }

$bootPort = Enter-Bootloader -Port $SerialPort
Write-Host "Uploading to $bootPort..." -ForegroundColor Cyan
& $ArduinoCli upload -p $bootPort --fqbn $fqbn $SketchDir
if ($LASTEXITCODE -ne 0) { throw "Sketch upload failed" }

# ---------------------------------------------------------------------------
# Heartbeat check: D7 edges/s must be > 0
# ---------------------------------------------------------------------------

if ($NoCheck) { Write-Host "`nDone." -ForegroundColor Green; return }

Start-Sleep -Seconds 4
$appPort = Wait-VidorPort -ProductIds @($VidorAppPid) -Attempts 10
if (-not $appPort) { Write-Host "App port not found; skip check." -ForegroundColor Yellow; return }

Write-Host "`nReading $appPort for 8 s..." -ForegroundColor Cyan
$sp = New-Object System.IO.Ports.SerialPort($appPort, 115200, "None", 8, "One")
$sp.ReadTimeout = 500
$sp.Open()
$lines = @()
$end = (Get-Date).AddSeconds(8)
while ((Get-Date) -lt $end) {
  try { $lines += $sp.ReadLine().Trim() } catch [System.TimeoutException] {}
}
$sp.Close()
$diagnostics = $lines | Where-Object { $_ -match "FPGA\.begin|WiFi:|D7 edges/s=" }
$diagnostics | ForEach-Object { Write-Host $_ }

$alive = $lines | Where-Object { $_ -match "D7 edges/s=(\d+)" -and [int]$Matches[1] -gt 0 }
$wifiReady = $lines | Where-Object { $_ -match "WiFi: AP .* ready at .* TCP port 5000" }
if ($alive -and $wifiReady) {
  Write-Host "`nPASS: FPGA heartbeat and WiFi AP/TCP server are running." -ForegroundColor Green
} elseif (-not $alive) {
  Write-Host "`nFAIL: D7 heartbeat is not toggling." -ForegroundColor Red
  exit 1
} else {
  Write-Host "`nFAIL: WiFiNINA AP/TCP server did not report ready." -ForegroundColor Red
  exit 1
}