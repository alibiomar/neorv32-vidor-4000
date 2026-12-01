param(
  [string]$Dir = "",
  [int]$JtagRetries = 3,
  [switch]$SkipServerFlash,   # server sketch already running: go straight to JTAG step
  [switch]$SkipRestoreFlash   # stop after JTAG step
)

$ErrorActionPreference = "Stop"

if ([string]::IsNullOrWhiteSpace($Dir)) {
  $Dir = Join-Path $PSScriptRoot "tools\recovery"
}

# Accept extracted folder or nested folder (zip often extracts twice)
if (-not (Get-ChildItem $Dir -Recurse -Filter "bossac.exe" -ErrorAction SilentlyContinue)) {
  throw "bossac.exe not found under $Dir. Download the official VidorFPGARecovery.zip, extract it there, or pass -Dir."
}
Set-Location $Dir

function Find-File([string]$name) {
  $all = @(Get-ChildItem $Dir -Recurse -Filter $name -ErrorAction SilentlyContinue)
  if ($all.Count -eq 0) { throw "Not found under ${Dir}: $name" }
  $win = @($all | Where-Object { $_.FullName -match "win" })
  if ($win.Count -gt 0) { return $win[0].FullName }
  return $all[0].FullName
}

$bossac     = Find-File "bossac.exe"
$clujtag    = Find-File "clujtag.exe"
$serverBin  = Find-File "clujtag-server.ino.bin"
$bootSvf    = Find-File "boot.svf"
$restoreBin = Find-File "RestoreFPGABootloader.ino.bin"

function Get-VidorPort([bool]$BootloaderOnly) {
  $devices = Get-PnpDevice -Class Ports -Status OK -ErrorAction SilentlyContinue
  foreach ($d in $devices) {
    $ids = @()
    try {
      $ids = (Get-PnpDeviceProperty -InstanceId $d.InstanceId -KeyName "DEVPKEY_Device_HardwareIds" -ErrorAction SilentlyContinue).Data
    } catch {}
    if (-not ($ids -match "VID_2341")) { continue }
    $isBoot = [bool]($ids -match "VID_2341&PID_0056")
    if ($BootloaderOnly -and -not $isBoot) { continue }
    if (-not $BootloaderOnly -and $isBoot) { continue }
    $m = [regex]::Match($d.FriendlyName, "(COM\d+)")
    if ($m.Success) { return $m.Groups[1].Value }
  }
  return ""
}

function Wait-Port([bool]$BootloaderOnly, [int]$Seconds) {
  for ($i = 0; $i -lt ($Seconds * 2); $i++) {
    $p = Get-VidorPort $BootloaderOnly
    if ($p) { return $p }
    Start-Sleep -Milliseconds 500
  }
  return ""
}

# Returns $true on success. Does not throw, so callers can retry.
function Run-Tool([string]$exe, [string[]]$toolArgs) {
  Write-Host "> $(Split-Path $exe -Leaf) $($toolArgs -join ' ')" -ForegroundColor DarkGray
  & $exe @toolArgs
  return ($LASTEXITCODE -eq 0)
}

function Get-BootloaderPort([string]$prompt) {
  $p = Wait-Port $true 2
  if ($p) { return $p }
  Write-Host $prompt -ForegroundColor Yellow
  [void](Read-Host)
  $p = Wait-Port $true 20
  if (-not $p) { throw "Bootloader port not found (VID 2341 PID 0056). Check cable, retry double-tap." }
  return $p
}

function Flash-Bin([string]$bin) {
  # Up to 3 tries; re-detect bootloader port each time
  for ($t = 1; $t -le 3; $t++) {
    $boot = Get-BootloaderPort "Double-tap reset. Then press Enter."
    Write-Host "Bootloader on $boot (try $t)" -ForegroundColor Green
    $ok = Run-Tool $bossac @("-i", "-d", "--port=$boot", "-I", "-U", "true", "-i", "-e", "-w", "-v", $bin, "-R")
    if ($ok) { return }
    Write-Host "bossac failed. Retrying in 3 s." -ForegroundColor Yellow
    Start-Sleep -Seconds 3
  }
  throw "bossac failed 3 times for $(Split-Path $bin -Leaf)"
}

# Step 1: JTAG server sketch
if (-not $SkipServerFlash) {
  Flash-Bin $serverBin
}

# Step 2: program FPGA bootloader over JTAG. Retry: first run hit error 995 (COM dropped).
$jtagOk = $false
for ($t = 1; $t -le $JtagRetries -and -not $jtagOk; $t++) {
  $app = Wait-Port $false 30
  if (-not $app) {
    Write-Host "JTAG server port not found. Reflashing server sketch." -ForegroundColor Yellow
    Flash-Bin $serverBin
    continue
  }
  Start-Sleep -Seconds 3   # let USB settle
  Write-Host "JTAG attempt $t of $JtagRetries on $app. Wait up to 2 minutes." -ForegroundColor Cyan
  $jtagOk = Run-Tool $clujtag @("-p", $app, "-s", $bootSvf)
  if (-not $jtagOk) {
    Write-Host "clujtag failed (error 995 = COM dropped). Retrying." -ForegroundColor Yellow
    Start-Sleep -Seconds 5
  }
}
if (-not $jtagOk) {
  throw "clujtag failed $JtagRetries times. Try another USB port/cable, close serial monitors, rerun."
}
Write-Host "FPGA bootloader programmed." -ForegroundColor Green

if ($SkipRestoreFlash) { Write-Host "Stopped before restore sketch (-SkipRestoreFlash)."; return }

# Step 3: restore sketch
Flash-Bin $restoreBin

Write-Host "Done. Unplug USB. Wait 10 s. Replug without jumper. Test cold boot." -ForegroundColor Green