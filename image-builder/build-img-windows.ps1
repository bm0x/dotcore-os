<#
.SYNOPSIS
  Build 100% zero-touch dist\dotcore-os-rpi3bplus.img from Windows (Docker or WSL2).
.DESCRIPTION
  Produces a pre-baked persistent ext4 .img with Alpine 3.24, Wayland (labwc + DotCoreDark),
  WebKitGTK 4.1 Bento Launcher, SSE Live Mirror, TTS, and OTA already installed inside.
  Flash with Raspberry Pi Imager / Rufus and boot with zero manual steps on the Pi.
.EXAMPLE
  .\image-builder\build-img-windows.ps1 -Keymap es -WifiSsid "MiWiFi" -WifiPass "Clave123"
#>
param(
  [int]$ImageSizeMB = 3072,
  [string]$Keymap = "es",
  [string]$WifiSsid = "",
  [string]$WifiPass = "",
  [string]$OtaRepo = ""
)

$ErrorActionPreference = "Stop"
$ProjectDir = (Resolve-Path (Join-Path $PSScriptRoot "..")).Path

Write-Host "[DOTCORE-OS] Building 100% zero-touch Raspberry Pi 3B+ .img (${ImageSizeMB} MB)..." -ForegroundColor White

# Option A: Docker Desktop (zero host Linux setup)
if (Get-Command docker -ErrorAction SilentlyContinue) {
  Write-Host "[INFO] Using Docker privileged builder (Ubuntu + qemu-user-static)..."
  docker run --rm --privileged `
    -e IMG_SIZE_MB=$ImageSizeMB `
    -e KEYMAP=$Keymap `
    -e WIFI_SSID=$WifiSsid `
    -e WIFI_PASS=$WifiPass `
    -e OTA_REPO=$OtaRepo `
    -v "${ProjectDir}:/work" `
    ubuntu:24.04 bash -lc "apt-get update && apt-get install -y parted dosfstools e2fsprogs util-linux curl tar qemu-user-static binfmt-support xz-utils && chmod +x /work/image-builder/build-img.sh && /work/image-builder/build-img.sh"
  exit $LASTEXITCODE
}

# Option B: WSL2 Linux distro
$wslOut = & wsl.exe --list --quiet 2>$null
if ($LASTEXITCODE -eq 0 -and $wslOut) {
  $wslPath = (& wsl.exe wslpath -a ($ProjectDir -replace '\\', '/')).Trim()
  Write-Host "[INFO] Using WSL2 at ${wslPath}..."
  & wsl.exe -u root bash -lc "apt-get update && apt-get install -y parted dosfstools e2fsprogs util-linux curl tar qemu-user-static binfmt-support xz-utils && chmod +x '${wslPath}/image-builder/build-img.sh' && IMG_SIZE_MB='${ImageSizeMB}' KEYMAP='${Keymap}' WIFI_SSID='${WifiSsid}' WIFI_PASS='${WifiPass}' OTA_REPO='${OtaRepo}' '${wslPath}/image-builder/build-img.sh'"
  exit $LASTEXITCODE
}

Write-Host ""
Write-Host "[INFO] Neither Docker Desktop nor WSL2 is installed on this Windows PC yet." -ForegroundColor Yellow
Write-Host "To get the 100% zero-touch .img.xz without installing anything on Windows:" -ForegroundColor White
Write-Host "  1) Push this folder to a free GitHub repo (private or public)."
Write-Host "  2) Open Actions -> 'Build DotCore OS RPi3B+ IMG' -> 'Run workflow'."
Write-Host "  3) Download 'dotcore-os-rpi3bplus.img.xz' (~450 MB) and flash with Raspberry Pi Imager or Rufus."
Write-Host ""
Write-Host "Or to build locally on Windows: install WSL2 ('wsl --install -d Ubuntu') or Docker Desktop, then re-run this script."
exit 1
