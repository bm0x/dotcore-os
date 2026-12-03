#!/bin/sh
# ============================================================================
# Step 1 — Install DotCore OS Alpine Linux Stack on Raspberry Pi 3B+ (aarch64)
# Verified against Alpine Linux 3.24 aarch64 main + community APKINDEX.
# Includes NTP clock sync & RSA-signed HTTP fallback (prevents SSL errors).
# ============================================================================
set -eu

echo "[1/6] Syncing clock & configuring verified Alpine repositories..."
ntpd -n -q -p pool.ntp.org 2>/dev/null || ntpd -n -q -p time.cloudflare.com 2>/dev/null || true

ALPINE_VER=$(cut -d. -f1,2 /etc/alpine-release)
cat > /etc/apk/repositories <<EOF
https://dl-cdn.alpinelinux.org/alpine/v${ALPINE_VER}/main
https://dl-cdn.alpinelinux.org/alpine/v${ALPINE_VER}/community
EOF

if ! apk update; then
  echo "[WARN] HTTPS repo failed (likely clock/TLS) — switching to RSA-signed HTTP mirror..."
  cat > /etc/apk/repositories <<EOF
http://dl-cdn.alpinelinux.org/alpine/v${ALPINE_VER}/main
http://dl-cdn.alpinelinux.org/alpine/v${ALPINE_VER}/community
EOF
  apk update
fi

echo "[2/6] Installing core Wayland (labwc), GPU VC4 Mesa, WebKitGTK 4.1, and Python 3..."
apk add \
  ca-certificates \
  curl \
  chrony \
  chrony-openrc \
  openssh \
  zram-init \
  dbus \
  dbus-openrc \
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
  foot \
  fontconfig \
  font-noto \
  espeak-ng \
  wireless-tools \
  wpa_supplicant \
  wpa_supplicant-openrc \
  dhcpcd \
  dhcpcd-openrc \
  hostapd \
  dnsmasq \
  iproute2 \
  iw \
  nftables

echo "[3/6] Installing optional desktop, audio, AirPlay, RetroArch & server apps..."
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
  avahi \
  docker \
  docker-cli-compose \
  samba \
  wayvnc \
  grim \
  wtype \
  ttyd
do
  apk add "$pkg" || echo "[WARN] Optional package skipped: $pkg"
done

echo "[4/6] Downloading DotCore Industrial fonts locally for 100% offline rendering..."
mkdir -p /usr/share/fonts/dotcore
curl -fsSL --connect-timeout 10 "https://github.com/google/fonts/raw/main/ofl/spacegrotesk/SpaceGrotesk%5Bwght%5D.ttf" \
  -o /usr/share/fonts/dotcore/SpaceGrotesk.ttf || true
curl -fsSL --connect-timeout 10 "https://github.com/google/fonts/raw/main/ofl/spacemono/SpaceMono-Regular.ttf" \
  -o /usr/share/fonts/dotcore/SpaceMono-Regular.ttf || true
curl -fsSL --connect-timeout 10 "https://github.com/google/fonts/raw/main/ofl/spacemono/SpaceMono-Bold.ttf" \
  -o /usr/share/fonts/dotcore/SpaceMono-Bold.ttf || true
curl -fsSL --connect-timeout 10 "https://github.com/google/fonts/raw/main/ofl/doto/Doto%5BROND%2Cwght%5D.ttf" \
  -o /usr/share/fonts/dotcore/Doto.ttf || true
fc-cache -fv || true

echo "[5/6] Preparing Piper neural TTS directory..."
mkdir -p /usr/share/piper

echo "[6/6] Enabling chrony time sync for permanent TLS reliability..."
rc-update add chronyd default 2>/dev/null || true

echo "[OK] Step 1 complete. Now run ./alpine-setup/02-configure-kiosk-service.sh"
