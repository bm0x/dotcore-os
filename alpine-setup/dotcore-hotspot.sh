#!/bin/sh
# ==============================================================================
# dotcore-hotspot — Built-in Wi-Fi Access Point (AP) Manager for Raspberry Pi 3B+
# Creates standalone WPA2 network "DotCore-OS" on wlan0 (10.42.0.1/24) using
# hostapd + dnsmasq so phones/tablets/PCs can join directly without any router.
#
# Usage:
#   dotcore-hotspot start
#   dotcore-hotspot stop
#   dotcore-hotspot status
#   dotcore-hotspot auto   (starts AP automatically if eth0 & client Wi-Fi offline)
# ==============================================================================
set -eu

IFACE="${HOTSPOT_IFACE:-wlan0}"
AP_IP="10.42.0.1"
SSID="${HOTSPOT_SSID:-DotCore-OS}"
PASSPHRASE="${HOTSPOT_PASS:-dotcore123}"
SECRET_ENV="/etc/dotcore-hotspot.env"
RUN_DIR="/run/dotcore-hotspot"
HOSTAPD_PID="${RUN_DIR}/hostapd.pid"
DNSMASQ_PID="${RUN_DIR}/dnsmasq.pid"

if [ -f "$SECRET_ENV" ]; then
  # shellcheck disable=SC1090
  . "$SECRET_ENV"
fi

mkdir -p "$RUN_DIR"

is_active() {
  [ -f "$HOSTAPD_PID" ] && kill -0 "$(cat "$HOSTAPD_PID" 2>/dev/null || echo 0)" 2>/dev/null
}

cmd_start() {
  if [ ! -d "/sys/class/net/${IFACE}" ]; then
    echo "[HOTSPOT] Interface ${IFACE} not found."
    exit 1
  fi

  if is_active; then
    echo "[HOTSPOT] Already active on ${IFACE} (${SSID} -> http://${AP_IP}:8080)"
    exit 0
  fi

  echo "[HOTSPOT] Starting Access Point '${SSID}' on ${IFACE} (${AP_IP})..."

  # Detach wlan0 from client wpa_supplicant / dhcpcd cleanly
  rc-service wpa_supplicant stop 2>/dev/null || true
  killall wpa_supplicant 2>/dev/null || true
  ip link set "$IFACE" down 2>/dev/null || true
  ip addr flush dev "$IFACE" 2>/dev/null || true
  ip link set "$IFACE" up
  ip addr add "${AP_IP}/24" dev "$IFACE"

  cat > "${RUN_DIR}/hostapd.conf" <<EOF
interface=${IFACE}
driver=nl80211
ssid=${SSID}
hw_mode=g
channel=6
wmm_enabled=1
macaddr_acl=0
auth_algs=1
ignore_broadcast_ssid=0
wpa=2
wpa_passphrase=${PASSPHRASE}
wpa_key_mgmt=WPA-PSK
rsn_pairwise=CCMP
EOF
  chmod 600 "${RUN_DIR}/hostapd.conf"

  cat > "${RUN_DIR}/dnsmasq.conf" <<EOF
interface=${IFACE}
bind-interfaces
dhcp-range=10.42.0.10,10.42.0.100,255.255.255.0,12h
dhcp-option=3,${AP_IP}
dhcp-option=6,${AP_IP}
address=/dotcore.os/${AP_IP}
address=/dotcore.local/${AP_IP}
no-resolv
log-queries=extra
EOF

  hostapd -B -P "$HOSTAPD_PID" "${RUN_DIR}/hostapd.conf"
  dnsmasq --conf-file="${RUN_DIR}/dnsmasq.conf" --pid-file="$DNSMASQ_PID"
  echo "[HOTSPOT] Ready! Join Wi-Fi '${SSID}' and open http://dotcore.os:8080 (or http://${AP_IP}:8080)"
}

cmd_stop() {
  echo "[HOTSPOT] Stopping Access Point on ${IFACE}..."
  if [ -f "$HOSTAPD_PID" ]; then
    kill "$(cat "$HOSTAPD_PID")" 2>/dev/null || true
    rm -f "$HOSTAPD_PID"
  fi
  if [ -f "$DNSMASQ_PID" ]; then
    kill "$(cat "$DNSMASQ_PID")" 2>/dev/null || true
    rm -f "$DNSMASQ_PID"
  fi
  ip addr flush dev "$IFACE" 2>/dev/null || true

  # Restore client Wi-Fi if wpa_supplicant.conf exists
  if [ -f /etc/wpa_supplicant/wpa_supplicant.conf ]; then
    rc-service wpa_supplicant start 2>/dev/null || true
  fi
}

cmd_auto() {
  # Wait briefly at boot to see if eth0 has carrier or client Wi-Fi connects
  sleep 8
  ETH_CARRIER="0"
  if [ -f /sys/class/net/eth0/carrier ]; then
    ETH_CARRIER=$(cat /sys/class/net/eth0/carrier 2>/dev/null || echo "0")
  fi
  if [ "$ETH_CARRIER" = "1" ]; then
    echo "[HOTSPOT] eth0 link detected — keeping client network mode."
    exit 0
  fi

  if [ -f /etc/wpa_supplicant/wpa_supplicant.conf ]; then
    # Give configured client Wi-Fi a chance to obtain an IP
    sleep 6
    if ip -4 addr show dev "$IFACE" 2>/dev/null | grep -q "inet "; then
      echo "[HOTSPOT] Client Wi-Fi connected — keeping client network mode."
      exit 0
    fi
  fi

  echo "[HOTSPOT] No Ethernet or client Wi-Fi detected — enabling standalone Hotspot '${SSID}'!"
  cmd_start
}

case "${1:-status}" in
  start) cmd_start ;;
  stop) cmd_stop ;;
  auto) cmd_auto ;;
  status)
    if is_active; then
      echo "ACTIVE"
      exit 0
    else
      echo "INACTIVE"
      exit 1
    fi
    ;;
  *)
    echo "Usage: dotcore-hotspot {start|stop|status|auto}"
    exit 1
    ;;
esac
