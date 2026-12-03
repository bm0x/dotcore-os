<#
.SYNOPSIS
  Safely converts a Removable USB/SD disk to MBR + 512 MB Active FAT32 (DCORE_BOOT)
  using diskpart and injects Alpine Linux aarch64 + DotCore Bento Launcher.
.DESCRIPTION
  Must run elevated (Administrator). Refuses to touch any Boot, System, or non-USB/SD disk.
  Works cleanly even if the disk was already cleared and currently has no drive letter.
#>
param(
  [Parameter(Mandatory = $false)]
  [ValidatePattern("^[A-Za-z]:?$")]
  [string]$DriveLetter = "D:",

  [Parameter(Mandatory = $false)]
  [int]$DiskNumber = -1
)

$ErrorActionPreference = "Stop"
$Letter = $DriveLetter.TrimEnd('\', ':').ToUpper()
$WorkDir = Join-Path (Split-Path $PSScriptRoot -Parent) ".build-work"
New-Item -ItemType Directory -Force -Path $WorkDir | Out-Null
$LogFile = Join-Path $WorkDir "flash-sd.log"

Start-Transcript -Path $LogFile -Force | Out-Null
try {
  Write-Host "[1/3] Safety check on target removable disk..."
  $disk = $null
  if ($DiskNumber -ge 0) {
    $disk = Get-Disk -Number $DiskNumber -ErrorAction Stop
  }
  else {
    $part = Get-Partition -DriveLetter $Letter -ErrorAction SilentlyContinue
    if ($part) {
      $disk = Get-Disk -Number $part.DiskNumber -ErrorAction Stop
    }
    else {
      $usbDisks = @(Get-Disk | Where-Object { (-not $_.IsBoot) -and (-not $_.IsSystem) -and ($_.BusType -in @("USB", "SD", "MMC")) })
      if ($usbDisks.Count -eq 1) {
        $disk = $usbDisks[0]
        Write-Host "  -> Auto-detected single removable USB/SD disk: Disk $($disk.Number)"
      }
      else {
        throw "Drive ${Letter}: has no partition and $($usbDisks.Count) removable disks found. Re-run with -DiskNumber <N>."
      }
    }
  }

  if ($disk.IsBoot -or $disk.IsSystem) {
    throw "SAFETY ABORT: Disk $($disk.Number) is a Boot or System disk!"
  }
  if ($disk.BusType -notin @("USB", "SD", "MMC")) {
    throw "SAFETY ABORT: Disk $($disk.Number) BusType is '$($disk.BusType)', not USB/SD!"
  }

  Write-Host "  -> Verified Removable Disk $($disk.Number): $($disk.FriendlyName) ($([math]::Round($disk.Size / 1GB, 1)) GB, $($disk.BusType))"

  Write-Host "[2/3] Running diskpart: clean -> MBR -> 512 MB Active FAT32 (DCORE_BOOT) -> ${Letter}: ..."
  $dpScript = Join-Path $WorkDir "diskpart-sd.txt"
  @"
select disk $($disk.Number)
clean
convert mbr
create partition primary size=512
active
format fs=fat32 quick label=DCORE_BOOT
assign letter=$Letter
exit
"@ | Set-Content -Path $dpScript -Encoding ASCII

  & diskpart.exe /s $dpScript
  if ($LASTEXITCODE -ne 0) {
    throw "diskpart exited with code $LASTEXITCODE"
  }

  Start-Sleep -Seconds 2
  if (-not (Test-Path "${Letter}:\")) {
    throw "Drive ${Letter}:\ did not mount after diskpart."
  }

  Write-Host "  -> Remaining $([math]::Round(($disk.Size - 512MB) / 1GB, 1)) GB left unallocated for persistent ext4 DCORE_ROOT on first boot."

  Write-Host "[3/3] Injecting Alpine Linux aarch64 + DotCore Bento Launcher onto ${Letter}: ..."
  & (Join-Path $PSScriptRoot "prepare-sd-card.ps1") -DriveLetter "${Letter}:"
  Write-Host "[SUCCESS] MicroSD ${Letter}: is 100% ready for Raspberry Pi 3B+!" -ForegroundColor Green
}
finally {
  Stop-Transcript | Out-Null
}
