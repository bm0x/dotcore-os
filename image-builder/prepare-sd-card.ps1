<#
.SYNOPSIS
  Pure Windows microSD / USB preparer for DotCore OS (NO Docker or WSL required).
.DESCRIPTION
  Downloads the latest official Alpine Linux aarch64 Raspberry Pi release, copies it to
  your FAT32 microSD card along with usercfg.txt, the DotCore Bento Launcher, and a
  bulletproof 1-command persistent ext4 installer (install.sh & install-persistent-sys.sh).
.EXAMPLE
  .\image-builder\prepare-sd-card.ps1 -DriveLetter D:
#>
param(
  [Parameter(Mandatory = $true)]
  [ValidatePattern("^[A-Za-z]:?$")]
  [string]$DriveLetter
)

$ErrorActionPreference = "Stop"
$Drive = $DriveLetter.TrimEnd('\', ':').ToUpper() + ":"
$ProjectDir = (Resolve-Path (Join-Path $PSScriptRoot "..")).Path
$CacheDir = Join-Path $ProjectDir ".build-work"
New-Item -ItemType Directory -Force -Path $CacheDir | Out-Null

if (-not (Test-Path "$Drive\")) {
  throw "Drive $Drive not found. Insert your FAT32 microSD card first."
}

$vol = [System.IO.DriveInfo]::new($Drive)
if (-not $vol.IsReady) {
  throw "Drive $Drive is not ready. Insert your FAT32 microSD card first."
}
if ($vol.DriveType -ne [System.IO.DriveType]::Removable) {
  throw "SAFETY STOP: Drive $Drive is '$($vol.DriveType)', not a Removable SD/USB drive!"
}
if ($vol.DriveFormat -ne "FAT32") {
  throw "SAFETY STOP: Drive $Drive is formatted as '$($vol.DriveFormat)'. Raspberry Pi 3B+ bootloader requires FAT32! Please format $Drive as FAT32 first."
}

Write-Host "[1/4] Fetching latest stable Alpine Linux aarch64 Raspberry Pi release..."
$mirror = "https://dl-cdn.alpinelinux.org/alpine/latest-stable/releases/aarch64"
$yamlLines = & curl.exe -fsSL "$mirror/latest-releases.yaml"
$yaml = ($yamlLines -join "`n")
$match = [regex]::Match($yaml, "alpine-rpi-\d+\.\d+\.\d+-aarch64\.tar\.gz")
if (-not $match.Success) {
  throw "Could not detect latest alpine-rpi aarch64 tarball."
}
$tarName = $match.Value
$tarPath = Join-Path $CacheDir $tarName
if (-not (Test-Path $tarPath) -or (Get-Item $tarPath).Length -lt 1000000) {
  Write-Host "  -> Downloading $tarName ..."
  & curl.exe -fSL "$mirror/$tarName" -o $tarPath
}

Write-Host "[2/4] Extracting Alpine Linux Raspberry Pi aarch64 to $Drive\ ..."
tar.exe -xzf $tarPath -C "$Drive\"

Write-Host "[3/4] Copying DotCore OS usercfg.txt and launcher bundle to $Drive\dotcore-os\ ..."
Copy-Item -Force (Join-Path $ProjectDir "alpine-setup\usercfg.txt") "$Drive\usercfg.txt"
$destApp = "$Drive\dotcore-os"
if (Test-Path $destApp) { Remove-Item -Recurse -Force $destApp }
New-Item -ItemType Directory -Force -Path $destApp | Out-Null
Copy-Item -Recurse -Force (Join-Path $ProjectDir "launcher") "$destApp\launcher"
Copy-Item -Recurse -Force (Join-Path $ProjectDir "alpine-setup") "$destApp\alpine-setup"
Copy-Item -Recurse -Force (Join-Path $ProjectDir "ota") "$destApp\ota"

Write-Host "[4/4] Writing bulletproof persistent ext4 installer (install.sh) to $Drive\ ..."
$installerScript = @'
#!/bin/sh
# ==============================================================================
# DCORE-PI3B+ Bulletproof Persistent EXT4 Installer (Alpine Linux aarch64)
# Run ONCE on first boot as root:
#   sh /media/mmcblk0p1/install.sh
#
# Fixes built-in:
#  - Syncs RPi 3B+ clock via NTP first + RSA-signed HTTP fallback (ZERO SSL crash)
#  - Never unmounts busy /media/mmcblk0p1 (modloop-rpi stays safe, ZERO EBUSY)
#  - Appends persistent ext4 partition 2 using 100% of remaining SD/USB space
#  - Copies kernel/initramfs + ext4 mkinitfs + exact UUID cmdline.txt
#  - Preserves Wi-Fi/Ethernet config into persistent OS & auto-reboots cleanly
# ==============================================================================
set -eu

BOOT_MEDIA="/media/mmcblk0p1"
DISK="/dev/mmcblk0"
if [ ! -b "$DISK" ] && [ -b "/dev/sda" ]; then
  DISK="/dev/sda"
  BOOT_MEDIA="/media/sda1"
fi

echo "============================================================"
echo " DCORE-PI3B+ PERSISTENT EXT4 INSTALLER (ALPINE SYS MODE)"
echo " Target disk: $DISK  |  Boot media: $BOOT_MEDIA"
echo "============================================================"
echo ""

# [1/6] Network & DNS (auto-bring up RPi 3B+ LAN7515 Ethernet first; only prompt Wi-Fi if offline)
echo "[1/6] Bringing up network (auto-Ethernet first, Wi-Fi fallback)..."
if ! ping -c 1 -W 2 1.1.1.1 >/dev/null 2>&1; then
  if [ -d /sys/class/net/eth0 ]; then
    echo "  -> Initializing eth0 (RPi 3B+ LAN7515)..."
    ip link set eth0 up 2>/dev/null || true
    sleep 2
    udhcpc -i eth0 -t 8 -T 2 -n 2>/dev/null || true
  fi
fi

if ! ping -c 1 -W 3 1.1.1.1 >/dev/null 2>&1; then
  echo "  -> Ethernet offline. Launching interactive network setup (type 'done' when finished)..."
  setup-interfaces
  rc-service networking restart || true
  sleep 3
fi

# Ensure clean persistent /etc/network/interfaces (eth0 always DHCP, wlan0 optional)
if [ ! -f /etc/network/interfaces ] || ! grep -q "eth0" /etc/network/interfaces; then
  cat > /etc/network/interfaces <<EOF
auto lo
iface lo inet loopback

auto eth0
iface eth0 inet dhcp
EOF
fi

# Ensure working DNS resolvers
if [ ! -s /etc/resolv.conf ] || ! grep -q "nameserver" /etc/resolv.conf; then
  printf "nameserver 1.1.1.1\nnameserver 8.8.8.8\n" > /etc/resolv.conf
fi

if ! ping -c 1 -W 4 dl-cdn.alpinelinux.org >/dev/null 2>&1; then
  echo "[ERROR] No internet connection detected. Connect Ethernet or configure Wi-Fi and re-run:"
  echo "        sh ${BOOT_MEDIA}/install.sh"
  exit 1
fi

# [2/6] Sync RPi clock (no RTC battery!) & write verified Alpine repos (no SSL crash)
echo "[2/6] Syncing system clock & configuring verified Alpine repositories..."
ntpd -n -q -p pool.ntp.org 2>/dev/null || ntpd -n -q -p time.cloudflare.com 2>/dev/null || true
date

ALPINE_VER=$(cut -d. -f1,2 /etc/alpine-release)
cat > /etc/apk/repositories <<EOF
${BOOT_MEDIA}/apks
https://dl-cdn.alpinelinux.org/alpine/v${ALPINE_VER}/main
https://dl-cdn.alpinelinux.org/alpine/v${ALPINE_VER}/community
EOF

if ! apk update; then
  echo "[WARN] HTTPS repo failed — switching to RSA-signed HTTP official mirror..."
  cat > /etc/apk/repositories <<EOF
${BOOT_MEDIA}/apks
http://dl-cdn.alpinelinux.org/alpine/v${ALPINE_VER}/main
http://dl-cdn.alpinelinux.org/alpine/v${ALPINE_VER}/community
EOF
  apk update
fi

echo "[3/6] Installing partitioning & ext4 tools..."
apk add parted e2fsprogs util-linux partx blkid

# [4/6] Append persistent ext4 partition 2 WITHOUT touching mounted p1 (zero EBUSY!)
ROOT_PART="${DISK}p2"
[ -b "${DISK}1" ] && ROOT_PART="${DISK}2"

if [ ! -b "$ROOT_PART" ]; then
  echo "[4/6] Creating persistent ext4 partition 2 in remaining free space..."
  END_P1=$(parted -sm "$DISK" unit MiB print | awk -F: '$1=="1"{gsub("MiB","",$3); print int($3)+2}')
  DISK_MB=$(parted -sm "$DISK" unit MiB print | awk -F: '$1=="'"$DISK"'"{gsub("MiB","",$2); print int($2)}')
  FREE_MB=$((DISK_MB - END_P1))
  echo "  -> Partition 1 ends at ${END_P1} MiB | Disk size: ${DISK_MB} MiB | Free for ext4: ${FREE_MB} MiB"
  if [ "$FREE_MB" -lt 1500 ]; then
    echo "[ERROR] Not enough unallocated space after Partition 1 (${FREE_MB} MiB)."
    echo "        Format SD with format-and-flash-sd.ps1 on Windows so Partition 1 is 512 MB."
    exit 1
  fi
  parted -s "$DISK" mkpart primary ext4 "${END_P1}MiB" 100%
  partx -u "$DISK" 2>/dev/null || partprobe "$DISK" 2>/dev/null || mdev -s
  sleep 2
else
  echo "[4/6] Reusing existing partition 2: $ROOT_PART"
fi

if [ ! -b "$ROOT_PART" ]; then
  echo "[ERROR] Partition 2 device ($ROOT_PART) did not appear. Reboot and re-run install.sh."
  exit 1
fi

mkfs.ext4 -F -L DCORE_ROOT "$ROOT_PART"
ROOT_UUID=$(blkid -s UUID -o value "$ROOT_PART")
echo "  -> Formatted $ROOT_PART as ext4 (UUID=${ROOT_UUID})"

# [5/6] Permanent Alpine 'sys' install onto ext4 partition 2
echo "[5/6] Installing permanent Alpine 'sys' OS onto $ROOT_PART..."
mkdir -p /mnt/newroot
mount "$ROOT_PART" /mnt/newroot

# Clean network repos (without live /media/mmcblk0p1/apks path) before setup-disk copies /etc
grep -v "^${BOOT_MEDIA}" /etc/apk/repositories > /tmp/clean-repos
cp /tmp/clean-repos /etc/apk/repositories

setup-disk -m sys /mnt/newroot

# Ensure persistent ext4 root & FAT32 boot partition in /etc/fstab
cat > /mnt/newroot/etc/fstab <<EOF
UUID=${ROOT_UUID}  /                ext4  defaults,noatime,commit=60  0 1
LABEL=DCORE_BOOT     /media/mmcblk0p1 vfat  defaults,ro                 0 2
EOF

# Preserve working network, Wi-Fi, DNS, and repositories into persistent OS
cp /etc/apk/repositories /mnt/newroot/etc/apk/repositories
cp /etc/resolv.conf /mnt/newroot/etc/resolv.conf
[ -f /etc/network/interfaces ] && cp /etc/network/interfaces /mnt/newroot/etc/network/interfaces
[ -d /etc/wpa_supplicant ] && cp -r /etc/wpa_supplicant /mnt/newroot/etc/
echo "dotcore-pi3" > /mnt/newroot/etc/hostname
echo "root:alpine" | chroot /mnt/newroot chpasswd

# Ensure initramfs includes ext4 + mmc + usb drivers and copy updated kernel/initramfs to p1/boot/
if [ -f /mnt/newroot/etc/mkinitfs/mkinitfs.conf ]; then
  sed -i 's/^features=.*/features="base mmc ext4 usb network"/' /mnt/newroot/etc/mkinitfs/mkinitfs.conf
fi
mount --bind /dev /mnt/newroot/dev
mount -t proc proc /mnt/newroot/proc
mount -t sysfs sysfs /mnt/newroot/sys
chroot /mnt/newroot apk add --no-cache linux-rpi linux-firmware-brcm chrony dhcpcd || true
chroot /mnt/newroot mkinitfs || true
umount /mnt/newroot/sys || true
umount /mnt/newroot/proc || true
umount /mnt/newroot/dev || true
chroot /mnt/newroot rc-update add dhcpcd boot 2>/dev/null || true

# Update boot partition cleanly (preserving official config.txt: kernel=boot/vmlinuz-rpi)
mount -o remount,rw "$BOOT_MEDIA"
mkdir -p "${BOOT_MEDIA}/boot"
cp -f /mnt/newroot/boot/vmlinuz-rpi "${BOOT_MEDIA}/boot/vmlinuz-rpi" 2>/dev/null || true
cp -f /mnt/newroot/boot/initramfs-rpi "${BOOT_MEDIA}/boot/initramfs-rpi" 2>/dev/null || true

cat > "${BOOT_MEDIA}/cmdline.txt" <<EOF
root=UUID=${ROOT_UUID} rootfstype=ext4 rw rootwait modules=sd-mod,usb-storage,ext4 console=tty1
EOF

# [6/6] Stage DotCore Bento Launcher + automatic first-boot completion with visible HDMI progress
echo "[6/6] Staging DotCore Bento Launcher & OTA engine into /opt/dotcore-os..."
mkdir -p /mnt/newroot/opt/dotcore-os
cp -r "${BOOT_MEDIA}/dotcore-os/"* /mnt/newroot/opt/dotcore-os/

cat > /mnt/newroot/etc/local.d/99-dotcore-firstboot.start <<'FIRSTBOOT'
#!/bin/sh
(
  echo ""
  echo "============================================================"
  echo " DCORE-PI3B+ FIRST BOOT: INSTALLING DOTCORE OS BENTO STACK..."
  echo " Live log: /var/log/dotcore-firstboot.log"
  echo "============================================================"
  cd /opt/dotcore-os
  chmod +x alpine-setup/*.sh ota/*.sh
  ./alpine-setup/01-install-os-stack.sh
  ./alpine-setup/02-configure-kiosk-service.sh
  sed -i 's|^tty1::respawn:/sbin/getty.*|tty1::respawn:/bin/login -f pi tty1 </dev/tty1 >/dev/tty1 2>&1|' /etc/inittab
  rm -f /etc/local.d/99-dotcore-firstboot.start
  echo "[OK] DotCore OS Alpine installation complete! Rebooting in 3s..."
  sync
  sleep 3
  reboot
) 2>&1 | tee /var/log/dotcore-firstboot.log > /dev/tty1 &
FIRSTBOOT
chmod +x /mnt/newroot/etc/local.d/99-dotcore-firstboot.start
chroot /mnt/newroot rc-update add local default
chroot /mnt/newroot rc-update add networking boot 2>/dev/null || true
chroot /mnt/newroot rc-update add chronyd default 2>/dev/null || true

sync
umount /mnt/newroot
echo ""
echo "============================================================"
echo " [OK] PERSISTENT EXT4 OS WRITTEN TO $ROOT_PART!"
echo " Rebooting into persistent Alpine to finish DotCore OS setup..."
echo "============================================================"
sync
sync
sleep 2
reboot || reboot -f
'@

# Write both install.sh (no hyphens — easy on US keyboard!) and install-persistent-sys.sh with Unix LF
$lfScript = ($installerScript -replace "`r`n", "`n")
[System.IO.File]::WriteAllText("$Drive\install.sh", $lfScript)
[System.IO.File]::WriteAllText("$Drive\install-persistent-sys.sh", $lfScript)

Write-Host ""
Write-Host "[DONE] MicroSD $Drive is ready!" -ForegroundColor Green
Write-Host "Next steps on your Raspberry Pi 3B+:"
Write-Host "  1. Insert $Drive into the Raspberry Pi 3B+ and power on."
Write-Host "  2. Login as 'root' (no password)."
Write-Host "  3. Run:  sh /media/mmcblk0p1/install.sh"
Write-Host "  4. It installs permanent ext4 + reboots automatically into DotCore Bento Launcher!"
