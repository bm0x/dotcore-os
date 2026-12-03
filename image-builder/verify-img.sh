#!/usr/bin/env bash
# ==============================================================================
# DotCore OS — Post-Build Image Integrity Verifier (verify-img.sh)
# Mounts the compiled .img read-only and verifies 10 critical boot, filesystem,
# kernel/initramfs, Wayland, Python, and OpenRC assertions BEFORE upload/release.
# ==============================================================================
set -euo pipefail

IMG_FILE="${1:-dist/dotcore-os-rpi3bplus.img}"
if [[ ! -f "${IMG_FILE}" ]]; then
  echo "[FAIL] Image file not found: ${IMG_FILE}"
  exit 1
fi

if [[ $EUID -ne 0 ]]; then
  echo "[FAIL] Run as root: sudo ./image-builder/verify-img.sh ${IMG_FILE}"
  exit 1
fi

LOOP_DEV=""
VERIFY_MNT="$(mktemp -d)"

cleanup() {
  set +e
  umount -lf "${VERIFY_MNT}/boot" 2>/dev/null || true
  umount -lf "${VERIFY_MNT}" 2>/dev/null || true
  if [[ -n "${LOOP_DEV}" ]]; then
    losetup -d "${LOOP_DEV}" 2>/dev/null || true
  fi
  rmdir "${VERIFY_MNT}" 2>/dev/null || true
}
trap cleanup EXIT

echo "[VERIFY 1/8] Checking MBR boot signature (0x55AA)..."
SIG=$(xxd -p -s 510 -l 2 "${IMG_FILE}" 2>/dev/null || od -An -tx1 -j 510 -N 2 "${IMG_FILE}" | tr -d ' \n')
if [[ "${SIG,,}" != "55aa" ]]; then
  echo "[FAIL] Invalid MBR signature: ${SIG} (expected 55aa)"
  exit 1
fi

echo "[VERIFY 2/8] Attaching loop partitions and running filesystem checks (fsck)..."
LOOP_DEV=$(losetup --find --partscan --show -r "${IMG_FILE}")
partprobe "${LOOP_DEV}" 2>/dev/null || true
if command -v udevadm >/dev/null 2>&1; then
  udevadm settle || true
else
  sleep 2
fi

BOOT_PART="${LOOP_DEV}p1"
ROOT_PART="${LOOP_DEV}p2"
fsck.vfat -n "${BOOT_PART}" >/dev/null
e2fsck -fn "${ROOT_PART}" >/dev/null

ROOT_UUID=$(blkid -s UUID -o value "${ROOT_PART}")
echo "  -> Filesystems clean | ROOT_UUID=${ROOT_UUID}"

echo "[VERIFY 3/8] Mounting partitions read-only..."
mount -o ro "${ROOT_PART}" "${VERIFY_MNT}"
mount -o ro "${BOOT_PART}" "${VERIFY_MNT}/boot"

echo "[VERIFY 4/8] Verifying Raspberry Pi 3B+ firmware, DTB, VC4 KMS overlay, kernel & initramfs..."
for f in \
  bootcode.bin \
  start.elf \
  fixup.dat \
  bcm2837-rpi-3-b-plus.dtb \
  overlays/vc4-kms-v3d.dtbo \
  config.txt \
  usercfg.txt \
  cmdline.txt \
  vmlinuz-rpi \
  initramfs-rpi
do
  if [[ ! -s "${VERIFY_MNT}/boot/${f}" ]]; then
    echo "[FAIL] Missing or empty boot file: /boot/${f}"
    exit 1
  fi
done

echo "[VERIFY 5/8] Verifying bootable initramfs-rpi (/init) & ext4 kernel support..."
INIT_COUNT=$( (gzip -dc "${VERIFY_MNT}/boot/initramfs-rpi" 2>/dev/null || zstd -dc "${VERIFY_MNT}/boot/initramfs-rpi" 2>/dev/null) | cpio -t 2>/dev/null | grep -cE '^init$' || true )
if [[ "${INIT_COUNT}" -lt 1 ]]; then
  echo "[FAIL] initramfs-rpi is invalid or missing /init!"
  exit 1
fi

EXT4_BUILTIN=$(grep -hc 'CONFIG_EXT4_FS=y' "${VERIFY_MNT}"/boot/config-*-rpi 2>/dev/null | awk '{s+=$1} END{print s+0}')
EXT4_MOD=$( (gzip -dc "${VERIFY_MNT}/boot/initramfs-rpi" 2>/dev/null || zstd -dc "${VERIFY_MNT}/boot/initramfs-rpi" 2>/dev/null) | cpio -t 2>/dev/null | grep -c "ext4" || true )
if [[ "${EXT4_BUILTIN}" -lt 1 && "${EXT4_MOD}" -lt 1 ]]; then
  echo "[FAIL] Neither built-in CONFIG_EXT4_FS=y nor ext4 initramfs module found!"
  exit 1
fi
echo "  -> initramfs-rpi valid (/init present) | ext4 built-in=${EXT4_BUILTIN}, module=${EXT4_MOD}"

echo "[VERIFY 6/8] Verifying UUID match between p2, cmdline.txt, and /etc/fstab..."
grep -F "root=UUID=${ROOT_UUID}" "${VERIFY_MNT}/boot/cmdline.txt" >/dev/null
grep -F "UUID=${ROOT_UUID}" "${VERIFY_MNT}/etc/fstab" >/dev/null

TARGET_USER="${PI_USER:-pi}"
echo "[VERIFY 7/8] Verifying DotCore Bento Launcher, Wayland theme, WebKitGTK shell & OTA (user=${TARGET_USER})..."
for path in \
  opt/dotcore-current/launcher/server.py \
  opt/dotcore-current/launcher/kiosk-view.py \
  opt/dotcore-current/launcher/config.json \
  opt/dotcore-current/launcher/web/index.html \
  opt/dotcore-current/launcher/web/styles.css \
  opt/dotcore-current/launcher/web/app.js \
  usr/local/bin/dotcore-ota \
  usr/local/bin/dotcore-hotspot \
  usr/local/bin/dotcore-autologin \
  etc/dotcore-auth.sha256 \
  usr/bin/labwc \
  usr/bin/espeak-ng \
  "home/${TARGET_USER}/.config/labwc/autostart" \
  "home/${TARGET_USER}/.config/labwc/rc.xml" \
  "home/${TARGET_USER}/.local/share/themes/DotCoreDark/openbox-3/themerc" \
  "home/${TARGET_USER}/.config/foot/foot.ini"
do
  if [[ ! -e "${VERIFY_MNT}/${path}" ]]; then
    echo "[FAIL] Missing expected OS file: /${path}"
    exit 1
  fi
done

for sbin_tool in hostapd dnsmasq; do
  if [[ ! -x "${VERIFY_MNT}/usr/sbin/${sbin_tool}" && ! -x "${VERIFY_MNT}/usr/bin/${sbin_tool}" ]]; then
    echo "[FAIL] Missing Hotspot daemon binary: ${sbin_tool}"
    exit 1
  fi
done

# Compile in-memory (avoids writing __pycache__/*.pyc onto the read-only mount!)
python3 - "${VERIFY_MNT}/opt/dotcore-current/launcher/server.py" \
          "${VERIFY_MNT}/opt/dotcore-current/launcher/kiosk-view.py" <<'PY'
import pathlib, sys
for f in sys.argv[1:]:
    src = pathlib.Path(f).read_text(encoding="utf-8")
    compile(src, f, "exec")
PY

echo "[VERIFY 7b] Verifying kiosk-view.py pins Gdk 3.0 before any GI import..."
grep -q 'gi.require_version("Gdk", "3.0")' "${VERIFY_MNT}/opt/dotcore-current/launcher/kiosk-view.py" || {
  echo "[FAIL] kiosk-view.py does not pin Gdk 3.0 (GTK4 clash => black HDMI screen)"
  exit 1
}

echo "[VERIFY 8/8] Verifying OpenRC boot & default runlevel symlinks..."
for rl in \
  etc/runlevels/sysinit/udev \
  etc/runlevels/boot/networking \
  etc/runlevels/boot/dhcpcd \
  etc/runlevels/boot/dotcore-resizefs \
  etc/runlevels/default/seatd \
  etc/runlevels/default/dotcore-launcher \
  etc/runlevels/default/dotcore-hotspot-auto \
  etc/runlevels/default/dotcore-healthcheck
do
  if [[ ! -L "${VERIFY_MNT}/${rl}" ]]; then
    echo "[FAIL] OpenRC service not enabled: /${rl}"
    exit 1
  fi
done

grep -F "dotcore-autologin" "${VERIFY_MNT}/etc/inittab" >/dev/null

echo "[PASS] ALL 8 IMAGE INTEGRITY VERIFICATION CHECKS PASSED!"
