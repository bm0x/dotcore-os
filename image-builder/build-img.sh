#!/usr/bin/env bash
# ==============================================================================
# DotCore OS — Hardened Zero-Touch .IMG Builder for Raspberry Pi 3B+
# Produces: dist/dotcore-os-rpi3bplus.img (persistent ext4 sys installation)
#
# Engineered for 100% deterministic, error-free execution in GitHub Actions,
# Docker (privileged), WSL2, or native Linux (x86_64 via QEMU binfmt or arm64).
#
# Secrets are read strictly from environment variables (never printed or logged):
#   WIFI_SSID, WIFI_PASS, PI_PASS, ROOT_PASS, OTA_TOKEN, SSH_PUBLIC_KEY
# ==============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
OUT_DIR="${PROJECT_DIR}/dist"
WORK_DIR="${PROJECT_DIR}/.build-work"
CACHE_DIR="${ALPINE_CACHE_DIR:-${WORK_DIR}/cache}"
IMG_FILE="${OUT_DIR}/dotcore-os-rpi3bplus.img"
IMG_SIZE_MB="${IMG_SIZE_MB:-3072}"
BOOT_SIZE_MB=512
ALPINE_MIRROR="${ALPINE_MIRROR:-https://dl-cdn.alpinelinux.org/alpine}"
ALPINE_BRANCH="${ALPINE_BRANCH:-latest-stable}"
HOSTNAME_VAL="${HOSTNAME_VAL:-dotcore-pi3}"
PI_USER="${PI_USER:-pi}"
PI_PASS="${PI_PASS:-alpine}"
ROOT_PASS="${ROOT_PASS:-alpine}"
KEYMAP="${KEYMAP:-es}"
WIFI_SSID="${WIFI_SSID:-}"
WIFI_PASS="${WIFI_PASS:-}"
OTA_REPO="${OTA_REPO:-}"
OTA_BRANCH="${OTA_BRANCH:-main}"
OTA_TOKEN="${OTA_TOKEN:-}"
SSH_PUBLIC_KEY="${SSH_PUBLIC_KEY:-}"
DISABLE_SSH_PASSWORD="${DISABLE_SSH_PASSWORD:-false}"

if [[ $EUID -ne 0 ]]; then
  echo "[ERROR] Run as root (sudo -E ./image-builder/build-img.sh)"
  exit 1
fi

for bin in parted mkfs.vfat mkfs.ext4 losetup blkid curl tar mount umount chroot; do
  if ! command -v "$bin" >/dev/null 2>&1; then
    echo "[ERROR] Missing required host tool: $bin"
    exit 1
  fi
done

mkdir -p "${OUT_DIR}" "${WORK_DIR}" "${CACHE_DIR}"
MNT_DIR="${WORK_DIR}/mnt"
LOOP_DEV=""

cleanup() {
  set +e
  if [[ -n "${MNT_DIR}" ]]; then
    umount -lf "${MNT_DIR}/dev/pts" 2>/dev/null || true
    umount -lf "${MNT_DIR}/dev" 2>/dev/null || true
    umount -lf "${MNT_DIR}/proc" 2>/dev/null || true
    umount -lf "${MNT_DIR}/sys" 2>/dev/null || true
    umount -lf "${MNT_DIR}/boot" 2>/dev/null || true
    umount -lf "${MNT_DIR}" 2>/dev/null || true
  fi
  if [[ -n "${LOOP_DEV}" ]]; then
    losetup -d "${LOOP_DEV}" 2>/dev/null || true
  fi
}
trap cleanup EXIT

curl_retry() {
  curl -fsSL --retry 4 --retry-delay 2 --connect-timeout 15 "$@"
}

echo "[1/8] Resolving latest stable Alpine Linux aarch64 release..."
LATEST_YAML=$(curl_retry "${ALPINE_MIRROR}/${ALPINE_BRANCH}/releases/aarch64/latest-releases.yaml")
RPI_TARBALL=$(printf '%s\n' "${LATEST_YAML}" | grep -oE 'alpine-rpi-[0-9]+\.[0-9]+\.[0-9]+-aarch64\.tar\.gz' | head -n1)
MINIROOT_TARBALL=$(printf '%s\n' "${LATEST_YAML}" | grep -oE 'alpine-minirootfs-[0-9]+\.[0-9]+\.[0-9]+-aarch64\.tar\.gz' | head -n1)

if [[ -z "${RPI_TARBALL}" || -z "${MINIROOT_TARBALL}" ]]; then
  echo "[ERROR] Could not resolve latest Alpine aarch64 tarballs from mirror."
  exit 1
fi

echo "  -> Firmware/Kernel: ${RPI_TARBALL}"
echo "  -> RootFS base    : ${MINIROOT_TARBALL}"

[[ -s "${CACHE_DIR}/${RPI_TARBALL}" ]] || curl_retry "${ALPINE_MIRROR}/${ALPINE_BRANCH}/releases/aarch64/${RPI_TARBALL}" -o "${CACHE_DIR}/${RPI_TARBALL}"
[[ -s "${CACHE_DIR}/${MINIROOT_TARBALL}" ]] || curl_retry "${ALPINE_MIRROR}/${ALPINE_BRANCH}/releases/aarch64/${MINIROOT_TARBALL}" -o "${CACHE_DIR}/${MINIROOT_TARBALL}"

echo "[2/8] Creating ${IMG_SIZE_MB} MB raw image (512 MB FAT32 DCORE_BOOT + persistent ext4 DCORE_ROOT)..."
rm -f "${IMG_FILE}"
truncate -s "${IMG_SIZE_MB}M" "${IMG_FILE}"

parted -s "${IMG_FILE}" \
  mklabel msdos \
  mkpart primary fat32 4MiB "${BOOT_SIZE_MB}MiB" \
  set 1 boot on \
  set 1 lba on \
  mkpart primary ext4 "${BOOT_SIZE_MB}MiB" 100%

LOOP_DEV=$(losetup --find --partscan --show "${IMG_FILE}")
partprobe "${LOOP_DEV}" 2>/dev/null || true
if command -v udevadm >/dev/null 2>&1; then
  udevadm settle || true
else
  sleep 2
fi

BOOT_PART="${LOOP_DEV}p1"
ROOT_PART="${LOOP_DEV}p2"
for _ in 1 2 3 4 5; do
  [[ -b "${BOOT_PART}" && -b "${ROOT_PART}" ]] && break
  partx -u "${LOOP_DEV}" 2>/dev/null || true
  sleep 1
done

if [[ ! -b "${BOOT_PART}" || ! -b "${ROOT_PART}" ]]; then
  echo "[ERROR] Loop partition devices ${BOOT_PART} / ${ROOT_PART} did not appear."
  exit 1
fi

mkfs.vfat -F 32 -n DCORE_BOOT "${BOOT_PART}"
mkfs.ext4 -F -L DCORE_ROOT "${ROOT_PART}"
ROOT_UUID=$(blkid -s UUID -o value "${ROOT_PART}")
echo "  -> Persistent ext4 UUID: ${ROOT_UUID}"

echo "[3/8] Mounting partitions and populating boot firmware + rootfs..."
rm -rf "${MNT_DIR}"
mkdir -p "${MNT_DIR}"
mount "${ROOT_PART}" "${MNT_DIR}"
tar -xzf "${CACHE_DIR}/${MINIROOT_TARBALL}" -C "${MNT_DIR}"

mkdir -p "${MNT_DIR}/boot"
mount "${BOOT_PART}" "${MNT_DIR}/boot"

rm -rf "${WORK_DIR}/rpi-boot"
mkdir -p "${WORK_DIR}/rpi-boot"
tar -xzf "${CACHE_DIR}/${RPI_TARBALL}" -C "${WORK_DIR}/rpi-boot"

# Copy Raspberry Pi bootloader files, DTBs, and overlays cleanly
find "${WORK_DIR}/rpi-boot" -maxdepth 1 \( -name '*.bin' -o -name '*.dat' -o -name '*.elf' -o -name '*.dtb' \) -exec cp -f {} "${MNT_DIR}/boot/" \;
cp -rf "${WORK_DIR}/rpi-boot/overlays" "${MNT_DIR}/boot/overlays"

# Top-level config.txt (universal Pi 3B+ 64-bit boot without fragile section filters)
cat > "${MNT_DIR}/boot/config.txt" <<'EOF'
arm_64bit=1
kernel=vmlinuz-rpi
initramfs initramfs-rpi followkernel
enable_uart=1
include usercfg.txt
EOF

cp "${PROJECT_DIR}/alpine-setup/usercfg.txt" "${MNT_DIR}/boot/usercfg.txt"

cat > "${MNT_DIR}/boot/cmdline.txt" <<EOF
root=UUID=${ROOT_UUID} rootfstype=ext4 rw rootwait modules=sd-mod,usb-storage,ext4 console=tty1 quiet
EOF

cat > "${MNT_DIR}/etc/fstab" <<EOF
UUID=${ROOT_UUID}  /      ext4  defaults,noatime,commit=60  0 1
LABEL=DCORE_BOOT     /boot  vfat  defaults,noatime            0 2
EOF

echo "[4/8] Preparing aarch64 chroot environment..."
HOST_ARCH=$(uname -m)
if [[ "${HOST_ARCH}" != "aarch64" ]]; then
  QEMU_BIN=$(command -v qemu-aarch64-static || command -v qemu-aarch64 || true)
  if [[ -n "${QEMU_BIN}" ]]; then
    cp "${QEMU_BIN}" "${MNT_DIR}/usr/bin/qemu-aarch64-static"
  elif [[ ! -f /proc/sys/fs/binfmt_misc/qemu-aarch64 ]]; then
    echo "[ERROR] Host is ${HOST_ARCH} and neither qemu-aarch64-static nor binfmt_misc is registered."
    exit 1
  fi
fi

cp -L /etc/resolv.conf "${MNT_DIR}/etc/resolv.conf"
mount --bind /dev "${MNT_DIR}/dev"
mount --bind /dev/pts "${MNT_DIR}/dev/pts"
mount -t proc proc "${MNT_DIR}/proc"
mount -t sysfs sysfs "${MNT_DIR}/sys"

echo "[5/8] Injecting DotCore Bento Launcher, OTA engine & setup scripts..."
mkdir -p "${MNT_DIR}/opt/dotcore-os"
cp -r "${PROJECT_DIR}/launcher" "${MNT_DIR}/opt/dotcore-os/"
cp -r "${PROJECT_DIR}/alpine-setup" "${MNT_DIR}/opt/dotcore-os/"
cp -r "${PROJECT_DIR}/ota" "${MNT_DIR}/opt/dotcore-os/"

echo "[6/8] Installing Alpine kernel, Wayland, WebKitGTK 4.1, DotCoreDark theme, TTS & apps..."
cat > "${MNT_DIR}/tmp/chroot-install.sh" <<'CHROOT_EOF'
#!/bin/sh
set -eu

ALPINE_VER=$(cut -d. -f1,2 /etc/alpine-release)
cat > /etc/apk/repositories <<REPO
${CFG_ALPINE_MIRROR}/v${ALPINE_VER}/main
${CFG_ALPINE_MIRROR}/v${ALPINE_VER}/community
REPO

apk update

# Configure mkinitfs BEFORE installing linux-rpi so initramfs includes ext4 + mmc + usb
mkdir -p /etc/mkinitfs
cat > /etc/mkinitfs/mkinitfs.conf <<'MKINIT'
features="base mmc ext4 usb network"
MKINIT

# Core persistent Alpine OS + RPi 3B+ kernel, Wi-Fi/BT firmware, resize tools & OpenRC units
apk add --no-cache \
  alpine-base \
  openrc \
  linux-rpi \
  linux-firmware-brcm \
  busybox-openrc \
  e2fsprogs \
  e2fsprogs-extra \
  parted \
  sfdisk \
  partx \
  util-linux \
  kbd-bkeymaps \
  dhcpcd \
  dhcpcd-openrc \
  wpa_supplicant \
  wpa_supplicant-openrc \
  wireless-tools \
  hostapd \
  dnsmasq \
  iproute2 \
  iw \
  nftables \
  chrony \
  chrony-openrc \
  sudo \
  ca-certificates \
  curl \
  openssh \
  zram-init \
  dbus \
  dbus-openrc \
  avahi \
  avahi-openrc

# CRITICAL: pass explicit guest kernel version from /lib/modules (NOT host uname -r!)
KVER=$(ls -1 /lib/modules | head -n1)
if [ -z "$KVER" ]; then
  echo "[ERROR] No kernel modules directory found in /lib/modules!"
  exit 1
fi
echo "  -> Generating initramfs-rpi for guest kernel ${KVER}..."
mkinitfs -o /boot/initramfs-rpi "$KVER"

# Core Wayland + VideoCore IV KMS + WebKitGTK 4.1 native shell + DotCore Bento + TTS
apk add --no-cache \
  seatd \
  seatd-openrc \
  eudev \
  eudev-openrc \
  udev-init-scripts \
  udev-init-scripts-openrc \
  labwc \
  mesa-dri-gallium \
  mesa-gles \
  mesa-egl \
  mesa-gbm \
  python3 \
  py3-gobject3 \
  gtk+3.0 \
  webkit2gtk-4.1 \
  fontconfig \
  font-noto \
  foot \
  espeak-ng

# Optional apps (fault-tolerant so transient mirror issues on extras never break the build)
for pkg in \
  epiphany \
  pcmanfm \
  mpv \
  yt-dlp \
  pipewire \
  wireplumber \
  pipewire-alsa \
  pipewire-pulse \
  playerctl \
  alsa-utils \
  shairport-sync \
  retroarch \
  docker \
  docker-cli-compose \
  samba \
  wayvnc \
  grim \
  wtype \
  ttyd
do
  apk add --no-cache "$pkg" || echo "[WARN] Optional package skipped: $pkg"
done

test -s /boot/vmlinuz-rpi && test -s /boot/initramfs-rpi

# Build-time smoke test (runs under QEMU aarch64): the kiosk's exact GI imports must work.
# Catches Gdk 3.0/4.0 clashes and missing typelibs BEFORE the image is ever flashed.
python3 - <<'GIPY'
import gi
gi.require_version("Gdk", "3.0")
gi.require_version("Gtk", "3.0")
gi.require_version("WebKit2", "4.1")
from gi.repository import GLib, Gdk, Gtk, WebKit2
print("[OK] GI smoke test passed: Gtk", Gtk.get_major_version(), "WebKit2", WebKit2.get_major_version())
GIPY

# Hostname, credentials, keymap & non-blocking network config
echo "${CFG_HOSTNAME}" > /etc/hostname
printf 'root:%s\n' "${CFG_ROOT_PASS}" | chpasswd

if [ -f "/usr/share/bkeymaps/${CFG_KEYMAP}/${CFG_KEYMAP}.bmap.gz" ]; then
  mkdir -p /etc/keymap
  cp "/usr/share/bkeymaps/${CFG_KEYMAP}/${CFG_KEYMAP}.bmap.gz" "/etc/keymap/${CFG_KEYMAP}.bmap.gz"
  echo "KEYMAP=/etc/keymap/${CFG_KEYMAP}.bmap.gz" > /etc/conf.d/loadkmap
  rc-update add loadkmap boot 2>/dev/null || true
fi

cat > /etc/network/interfaces <<'NET'
auto lo
iface lo inet loopback

auto eth0
iface eth0 inet dhcp
NET

# Optional pre-baked Wi-Fi credentials (stored mode 0600)
if [ -n "${CFG_WIFI_SSID}" ]; then
  mkdir -p /etc/wpa_supplicant
  cat > /etc/wpa_supplicant/wpa_supplicant.conf <<WPA
ctrl_interface=/var/run/wpa_supplicant
update_config=1
network={
  ssid="${CFG_WIFI_SSID}"
  psk="${CFG_WIFI_PASS}"
}
WPA
  chmod 600 /etc/wpa_supplicant/wpa_supplicant.conf
  rc-update add wpa_supplicant boot 2>/dev/null || true
fi

# Bundle DotCore Industrial fonts locally for 100% offline rendering
mkdir -p /usr/share/fonts/dotcore /usr/share/piper
curl -fsSL --retry 3 "https://github.com/google/fonts/raw/main/ofl/spacegrotesk/SpaceGrotesk%5Bwght%5D.ttf" \
  -o /usr/share/fonts/dotcore/SpaceGrotesk.ttf || true
curl -fsSL --retry 3 "https://github.com/google/fonts/raw/main/ofl/spacemono/SpaceMono-Regular.ttf" \
  -o /usr/share/fonts/dotcore/SpaceMono-Regular.ttf || true
curl -fsSL --retry 3 "https://github.com/google/fonts/raw/main/ofl/spacemono/SpaceMono-Bold.ttf" \
  -o /usr/share/fonts/dotcore/SpaceMono-Bold.ttf || true
curl -fsSL --retry 3 "https://github.com/google/fonts/raw/main/ofl/doto/Doto%5BROND%2Cwght%5D.ttf" \
  -o /usr/share/fonts/dotcore/Doto.ttf || true
fc-cache -fv || true

# Create launcher user & groups
LAUNCHER_USER="${CFG_PI_USER}"
if ! id "${LAUNCHER_USER}" >/dev/null 2>&1; then
  adduser -D -s /bin/sh "${LAUNCHER_USER}"
fi
printf '%s:%s\n' "${LAUNCHER_USER}" "${CFG_PI_PASS}" | chpasswd

for grp in wheel video audio input seat docker; do
  addgroup "${LAUNCHER_USER}" "${grp}" 2>/dev/null || true
done
mkdir -p /etc/sudoers.d
# Require password when escalating privileges via sudo
echo "%wheel ALL=(ALL:ALL) ALL" > /etc/sudoers.d/wheel
chmod 440 /etc/sudoers.d/wheel
chown -R "${LAUNCHER_USER}:${LAUNCHER_USER}" /opt/dotcore-os

# Store SHA-256 hash of admin password for DotCore UI Security Gate (mode 0600)
python3 - "${CFG_PI_PASS}" <<'PY'
import hashlib, pathlib, sys
digest = hashlib.sha256(sys.argv[1].encode("utf-8")).hexdigest()
p = pathlib.Path("/etc/dotcore-auth.sha256")
p.write_text(digest + "\n", encoding="utf-8")
p.chmod(0o600)
PY

# Optional SSH public key hardening
if [ -n "${CFG_SSH_KEY}" ]; then
  for home_dir in /root "/home/${LAUNCHER_USER}"; do
    mkdir -p "${home_dir}/.ssh"
    printf '%s\n' "${CFG_SSH_KEY}" > "${home_dir}/.ssh/authorized_keys"
    chmod 700 "${home_dir}/.ssh"
    chmod 600 "${home_dir}/.ssh/authorized_keys"
  done
  chown -R "${LAUNCHER_USER}:${LAUNCHER_USER}" "/home/${LAUNCHER_USER}/.ssh"
  if [ "${CFG_DISABLE_SSH_PW}" = "true" ]; then
    sed -i 's/^#*PasswordAuthentication.*/PasswordAuthentication no/' /etc/ssh/sshd_config || true
  fi
fi

# Zero-password automatic boot on tty1 via BusyBox getty -n -l (SSH & tty2+ still require password!)
sed -i 's|^tty1::respawn:/sbin/getty.*|tty1::respawn:/sbin/getty -n -l /usr/local/bin/dotcore-autologin 38400 tty1 linux|' /etc/inittab

cd /opt/dotcore-os
chmod +x alpine-setup/*.sh ota/*.sh
LAUNCHER_USER="${LAUNCHER_USER}" sh ./alpine-setup/02-configure-kiosk-service.sh

# Optional pre-configured GitHub OTA repository & private PAT token
if [ -n "${CFG_OTA_REPO}" ]; then
  cat > /etc/dotcore-ota.json <<OTACFG
{
  "repo": "${CFG_OTA_REPO}",
  "branch": "${CFG_OTA_BRANCH}",
  "is_private": $( [ -n "${CFG_OTA_TOKEN}" ] && echo "true" || echo "false" ),
  "auto_reboot": true,
  "keep_snapshots": 3,
  "check_interval_min": 60
}
OTACFG
fi

if [ -n "${CFG_OTA_TOKEN}" ]; then
  printf 'GITHUB_TOKEN="%s"\n' "${CFG_OTA_TOKEN}" > /etc/dotcore-ota.env
  chmod 600 /etc/dotcore-ota.env
fi

# Enable OpenRC runlevels
for svc in devfs dmesg udev udev-trigger udev-settle hwdrivers; do
  rc-update add "$svc" sysinit 2>/dev/null || true
done
for svc in modules sysctl hostname bootmisc syslog networking dhcpcd zram-init; do
  rc-update add "$svc" boot 2>/dev/null || true
done
for svc in dbus sshd chronyd avahi-daemon seatd docker shairport-sync dotcore-launcher dotcore-hotspot-auto dotcore-healthcheck; do
  rc-update add "$svc" default 2>/dev/null || true
done
rc-update add mount-ro killprocs savecache shutdown 2>/dev/null || true

# First-boot auto-resize service: expands ext4 DCORE_ROOT to 100% of SD/USB capacity
cat > /etc/init.d/dotcore-resizefs <<'RESIZE_EOF'
#!/sbin/openrc-run
name="dotcore-resizefs"
description="Expand persistent ext4 root partition to full SD/USB capacity on first boot"
depend() {
  after localmount
  before dotcore-launcher
}
start() {
  ebegin "Expanding persistent ext4 root filesystem"
  ROOT_DEV=$(findmnt -n -o SOURCE /)
  DISK_DEV=$(echo "$ROOT_DEV" | sed -E 's/p?[0-9]+$//')
  PART_NUM=$(echo "$ROOT_DEV" | grep -oE '[0-9]+$')
  if [ -n "$DISK_DEV" ] && [ -n "$PART_NUM" ]; then
    parted -s "$DISK_DEV" resizepart "$PART_NUM" 100% 2>/dev/null || \
      echo ", +" | sfdisk -N "$PART_NUM" "$DISK_DEV" --no-reread --force 2>/dev/null || true
    partx -u "$DISK_DEV" 2>/dev/null || true
    resize2fs "$ROOT_DEV" || true
  fi
  rc-update del dotcore-resizefs boot 2>/dev/null || true
  rm -f /etc/init.d/dotcore-resizefs
  eend 0
}
RESIZE_EOF
chmod +x /etc/init.d/dotcore-resizefs
rc-update add dotcore-resizefs boot

rm -rf /var/cache/apk/* /tmp/chroot-install.sh
CHROOT_EOF

chmod +x "${MNT_DIR}/tmp/chroot-install.sh"

# Pass configuration & secrets strictly via environment variables (never written into script file)
chroot "${MNT_DIR}" /usr/bin/env -i \
  PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin" \
  HOME="/root" \
  TERM="xterm" \
  CFG_ALPINE_MIRROR="${ALPINE_MIRROR}" \
  CFG_HOSTNAME="${HOSTNAME_VAL}" \
  CFG_PI_USER="${PI_USER}" \
  CFG_PI_PASS="${PI_PASS}" \
  CFG_ROOT_PASS="${ROOT_PASS}" \
  CFG_KEYMAP="${KEYMAP}" \
  CFG_WIFI_SSID="${WIFI_SSID}" \
  CFG_WIFI_PASS="${WIFI_PASS}" \
  CFG_OTA_REPO="${OTA_REPO}" \
  CFG_OTA_BRANCH="${OTA_BRANCH}" \
  CFG_OTA_TOKEN="${OTA_TOKEN}" \
  CFG_SSH_KEY="${SSH_PUBLIC_KEY}" \
  CFG_DISABLE_SSH_PW="${DISABLE_SSH_PASSWORD}" \
  /bin/sh /tmp/chroot-install.sh

echo "[7/8] Finalizing image and removing temporary QEMU binary..."
rm -f "${MNT_DIR}/usr/bin/qemu-aarch64-static"
sync

echo "[8/8] Unmounting image cleanly..."
cleanup
trap - EXIT

echo ""
echo "=========================================================================="
echo "[SUCCESS] 100% ZERO-TOUCH PERSISTENT IMAGE CREATED:"
echo "          ${IMG_FILE}"
echo "=========================================================================="
