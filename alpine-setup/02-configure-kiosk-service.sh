#!/bin/sh
# ============================================================================
# Step 2 — Configure OpenRC Services, ZRAM, Wayland Kiosk & Bento Launcher
# Run as root from the root of the dotcore-os folder on the Pi 3B+.
# ============================================================================
set -eu

LAUNCHER_USER="${LAUNCHER_USER:-pi}"
RELEASES_DIR="/opt/dotcore-releases"
CURRENT_LINK="/opt/dotcore-current"
INITIAL_DIR="${RELEASES_DIR}/initial"

echo "[1/6] Creating dedicated user (${LAUNCHER_USER}) and atomic release slot..."
if ! id "${LAUNCHER_USER}" >/dev/null 2>&1; then
  adduser -D -s /bin/sh "${LAUNCHER_USER}"
  echo "${LAUNCHER_USER}:alpine" | chpasswd
fi
addgroup "${LAUNCHER_USER}" video || true
addgroup "${LAUNCHER_USER}" audio || true
addgroup "${LAUNCHER_USER}" input || true
addgroup "${LAUNCHER_USER}" seat || true
addgroup "${LAUNCHER_USER}" docker || true

mkdir -p "${INITIAL_DIR}" /var/lib/dotcore-ota
cp -r ./launcher "${INITIAL_DIR}/"
if [ -d ./ota ]; then
  cp -r ./ota "${INITIAL_DIR}/"
fi
# Relative symlink inside /opt so it resolves both live at /opt and on external mounts
ln -sfn "dotcore-releases/initial" "${CURRENT_LINK}"
chown -R "${LAUNCHER_USER}:${LAUNCHER_USER}" "${RELEASES_DIR}"

if [ -f ./ota/dotcore-ota.sh ]; then
  cp ./ota/dotcore-ota.sh /usr/local/bin/dotcore-ota
  chmod +x /usr/local/bin/dotcore-ota
fi
if [ -f ./alpine-setup/dotcore-hotspot.sh ]; then
  cp ./alpine-setup/dotcore-hotspot.sh /usr/local/bin/dotcore-hotspot
  chmod +x /usr/local/bin/dotcore-hotspot
fi
cat > /usr/local/bin/dotcore-autologin <<EOF
#!/bin/sh
exec /bin/login -f ${LAUNCHER_USER}
EOF
chmod +x /usr/local/bin/dotcore-autologin
if [ -f ./ota/ota-config.json ] && [ ! -f /etc/dotcore-ota.json ]; then
  cp ./ota/ota-config.json /etc/dotcore-ota.json
fi

echo "[2/6] Configuring labwc Wayland compositor (GLES2 VSync + DotCore monochrome theme + foot)..."
LABWC_DIR="/home/${LAUNCHER_USER}/.config/labwc"
THEME_DIR="/home/${LAUNCHER_USER}/.local/share/themes/DotCoreDark/openbox-3"
FOOT_DIR="/home/${LAUNCHER_USER}/.config/foot"
mkdir -p "${LABWC_DIR}" "${THEME_DIR}" "${FOOT_DIR}"

# Match native Wayland window borders/titlebars 1:1 with DotCore Industrial tokens
cat > "${THEME_DIR}/themerc" <<'EOF'
border.width: 1
padding.width: 8
padding.height: 6
window.active.border.color: #333333
window.inactive.border.color: #222222
window.active.title.bg.color: #000000
window.inactive.title.bg.color: #000000
window.active.label.text.color: #E8E8E8
window.inactive.label.text.color: #666666
window.active.button.unpressed.image.color: #999999
window.active.button.close.unpressed.image.color: #D71921
menu.border.width: 1
menu.border.color: #333333
menu.items.bg.color: #111111
menu.items.text.color: #E8E8E8
menu.items.active.bg.color: #FFFFFF
menu.items.active.text.color: #000000
EOF

# Match native Wayland terminal (foot) 1:1 with DotCore OLED + Space Mono
cat > "${FOOT_DIR}/foot.ini" <<'EOF'
[main]
font=Space Mono:size=11
pad=16x16

[colors]
background=000000
foreground=E8E8E8
regular0=111111
regular1=D71921
regular2=4A9E5C
regular3=D4A843
regular4=5B9BF6
regular7=E8E8E8
bright0=666666
bright7=FFFFFF
EOF

cat > "${LABWC_DIR}/rc.xml" <<'EOF'
<?xml version="1.0"?>
<labwc_config>
  <theme>
    <name>DotCoreDark</name>
    <cornerRadius>0</cornerRadius>
    <font name="Space Mono" size="10" />
  </theme>
  <keyboard>
    <!-- Return instantly to DotCore Bento Launcher -->
    <keybind key="W-Home">
      <action name="Iconify" />
    </keybind>
    <keybind key="W-Return">
      <action name="Execute" command="foot" />
    </keybind>
    <keybind key="A-F4">
      <action name="Close" />
    </keybind>
  </keyboard>
</labwc_config>
EOF

cat > "${LABWC_DIR}/autostart" <<'EOF'
#!/bin/sh
# Start PipeWire audio daemon for user session
command -v pipewire >/dev/null 2>&1 && pipewire &
command -v wireplumber >/dev/null 2>&1 && wireplumber &

# Dual-environment remote Wayland screen (wayvnc :5900) & full-PTY web shell (ttyd :7681)
command -v wayvnc >/dev/null 2>&1 && wayvnc 0.0.0.0 5900 >/tmp/dotcore-wayvnc.log 2>&1 &
command -v ttyd >/dev/null 2>&1 && ttyd -p 7681 -W /bin/sh >/tmp/dotcore-ttyd.log 2>&1 &

# Self-healing fallback: ensure local telemetry backend is listening on 127.0.0.1:8080
if ! curl -fsS --max-time 1 http://127.0.0.1:8080/api/health >/dev/null 2>&1; then
  sleep 1
  if ! curl -fsS --max-time 1 http://127.0.0.1:8080/api/health >/dev/null 2>&1; then
    python3 /opt/dotcore-current/launcher/server.py --host 0.0.0.0 --port 8080 >/tmp/dotcore-server-fallback.log 2>&1 &
  fi
fi

# VideoCore IV (RPi 3B+) safe WebKitGTK 2.48 flags — prevents DMABUF black window
export GDK_BACKEND=wayland
export WEBKIT_DISABLE_DMABUF_RENDERER=1
export WEBKIT_DISABLE_COMPOSITING_MODE=1

# Resilient supervisor loop so the kiosk UI always stays alive on HDMI
(
  while true; do
    python3 /opt/dotcore-current/launcher/kiosk-view.py http://127.0.0.1:8080 >>/tmp/dotcore-kiosk.log 2>&1 || true
    # Backoff + cap log size so a crashing kiosk never floods /tmp (RAM)
    sleep 3
    if [ "$(wc -c < /tmp/dotcore-kiosk.log 2>/dev/null || echo 0)" -gt 262144 ]; then
      tail -n 50 /tmp/dotcore-kiosk.log > /tmp/dotcore-kiosk.log.new && mv /tmp/dotcore-kiosk.log.new /tmp/dotcore-kiosk.log
    fi
  done
) &
EOF

chmod +x "${LABWC_DIR}/autostart"
chown -R "${LAUNCHER_USER}:${LAUNCHER_USER}" "/home/${LAUNCHER_USER}/.config" "/home/${LAUNCHER_USER}/.local"

echo "[3/6] Installing OpenRC daemons (dotcore-launcher, hotspot auto-fallback & OTA watchdog)..."
cat > /etc/init.d/dotcore-launcher <<EOF
#!/sbin/openrc-run
name="dotcore-launcher"
description="DotCore OS Alpine Bento Launcher & SSE Live Mirror Backend"
command="/usr/bin/python3"
command_args="${CURRENT_LINK}/launcher/server.py --host 0.0.0.0 --port 8080"
command_background="yes"
pidfile="/run/dotcore-launcher.pid"
depend() {
  use net
  after localmount dbus
}
EOF
chmod +x /etc/init.d/dotcore-launcher

cat > /etc/init.d/dotcore-hotspot-auto <<'EOF'
#!/sbin/openrc-run
name="dotcore-hotspot-auto"
description="Starts standalone DotCore-OS Wi-Fi Hotspot if no Ethernet or client Wi-Fi is active"
depend() {
  after networking dhcpcd dotcore-launcher
}
start() {
  ebegin "Checking network for automatic DotCore-OS Wi-Fi Hotspot fallback"
  /usr/local/bin/dotcore-hotspot auto >/var/log/dotcore-hotspot.log 2>&1 &
  eend 0
}
EOF
chmod +x /etc/init.d/dotcore-hotspot-auto

cat > /etc/init.d/dotcore-healthcheck <<'EOF'
#!/sbin/openrc-run
name="dotcore-healthcheck"
description="Post-OTA health verifier with automatic instant rollback"
depend() {
  after dotcore-launcher
}
start() {
  ebegin "Arming OTA boot health verifier"
  /usr/local/bin/dotcore-ota verify >/var/log/dotcore-ota-verify.log 2>&1 &
  eend 0
}
EOF
chmod +x /etc/init.d/dotcore-healthcheck

echo "[4/6] Enabling core Alpine services (seatd, zram, docker, avahi, launcher, ota watchdog)..."
rc-update add udev sysinit || true
rc-update add dbus default || true
rc-update add seatd default || true
rc-update add zram-init boot || true
rc-update add avahi-daemon default || true
rc-update add docker default || true
rc-update add shairport-sync default || true
rc-update add dotcore-launcher default
rc-update add dotcore-hotspot-auto default
rc-update add dotcore-healthcheck default

if [ -d /run/openrc ]; then
  rc-service seatd start || true
  rc-service zram-init start || true
  rc-service dotcore-launcher restart || true
fi

echo "[5/6] Configuring Wayland GLES2 VSync + DBus session auto-start on tty1 login..."
cat > "/home/${LAUNCHER_USER}/.profile" <<'EOF'
if [ -z "$WAYLAND_DISPLAY" ] && [ "$(tty)" = "/dev/tty1" ]; then
  export XDG_RUNTIME_DIR="/tmp/xdg-runtime-$(id -u)"
  mkdir -p "$XDG_RUNTIME_DIR"
  chmod 0700 "$XDG_RUNTIME_DIR"
  # Hardware-accelerated VideoCore IV OpenGL ES 2.0 + atomic VSync compositing
  export WLR_RENDERER=gles2
  export WLR_DRM_NO_ATOMIC=0
  if command -v dbus-run-session >/dev/null 2>&1; then
    exec dbus-run-session -- labwc
  else
    exec labwc
  fi
fi
EOF
chown "${LAUNCHER_USER}:${LAUNCHER_USER}" "/home/${LAUNCHER_USER}/.profile"

HOST_IP=$(hostname -i 2>/dev/null | awk '{print $1}' || true)
if [ -z "${HOST_IP}" ]; then
  HOST_IP="<PI-IP>"
fi
echo "[OK] Setup complete!"
echo "     HDMI Display: boots directly into DotCore Bento Launcher (Wayland)"
echo "     Web Replica : http://${HOST_IP}:8080 (Live SSE Mirror Sync)"
