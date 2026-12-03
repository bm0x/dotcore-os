#!/bin/sh
# ==============================================================================
# dotcore-hotspot — Concurrent AP+STA & Dual-Radio Wi-Fi Hotspot Manager
# Supports Raspberry Pi 3B+ (CYW43455 / brcmfmac) + optional USB Wi-Fi (wlan1):
#   1. DUAL-RADIO : wlan1 (USB AP) + wlan0 (5 GHz / 2.4 GHz client STA)
#   2. AP+STA     : Virtual uap0 (AP) sharing wlan0's active channel + NAT
#   3. STANDALONE : Pure AP on wlan0 (10.42.0.1/24) when no client Wi-Fi active
#
# Usage:
#   dotcore-hotspot start|stop|restart|status|info|auto
# ==============================================================================
set -eu

STA_IFACE="${HOTSPOT_STA_IFACE:-wlan0}"
USB_AP_IFACE="${HOTSPOT_USB_IFACE:-wlan1}"
VIRT_AP_IFACE="uap0"
AP_IP="${HOTSPOT_IP:-10.42.0.1}"
SSID="${HOTSPOT_SSID:-DotCore-OS}"
PASSPHRASE="${HOTSPOT_PASS:-dotcore123}"
HOTSPOT_CONCURRENT="${HOTSPOT_CONCURRENT:-1}"
HOTSPOT_NAT="${HOTSPOT_NAT:-1}"
SECRET_ENV="/etc/dotcore-hotspot.env"
RUN_DIR="/run/dotcore-hotspot"
HOSTAPD_PID="${RUN_DIR}/hostapd.pid"
DNSMASQ_PID="${RUN_DIR}/dnsmasq.pid"
STATE_FILE="${RUN_DIR}/state.env"

if [ -f "$SECRET_ENV" ]; then
  # shellcheck disable=SC1090
  . "$SECRET_ENV"
fi

mkdir -p "$RUN_DIR"

is_active() {
  [ -f "$HOSTAPD_PID" ] && kill -0 "$(cat "$HOSTAPD_PID" 2>/dev/null || echo 0)" 2>/dev/null
}

sta_is_connected() {
  [ -d "/sys/class/net/${STA_IFACE}" ] || return 1
  iw dev "$STA_IFACE" link 2>/dev/null | grep -q "Connected to"
}

detect_sta_channel() {
  # Output: "<channel> <hw_mode>" from `iw dev wlan0 info`
  CH=$(iw dev "$STA_IFACE" info 2>/dev/null | awk '/channel / {print $2; exit}')
  if [ -z "${CH:-}" ]; then
    echo "6 g"
    return 0
  fi
  if [ "$CH" -gt 14 ] 2>/dev/null; then
    echo "${CH} a"
  else
    echo "${CH} g"
  fi
}

detect_uplink_iface() {
  # Returns default-route uplink interface if different from AP_IFACE
  AP_IF="$1"
  UP=$(ip route show default 2>/dev/null | awk '/default/ {for(i=1;i<=NF;i++) if($i=="dev") {print $(i+1); exit}}')
  if [ -n "${UP:-}" ] && [ "$UP" != "$AP_IF" ]; then
    echo "$UP"
    return 0
  fi
  if [ -f /sys/class/net/eth0/carrier ] && [ "$(cat /sys/class/net/eth0/carrier 2>/dev/null || echo 0)" = "1" ]; then
    echo "eth0"
    return 0
  fi
  if [ "$AP_IF" != "$STA_IFACE" ] && sta_is_connected; then
    echo "$STA_IFACE"
    return 0
  fi
  echo ""
}

setup_nat() {
  AP_IF="$1"
  UPLINK="$2"
  if [ "$HOTSPOT_NAT" != "1" ] || [ -z "$UPLINK" ]; then
    echo "0"
    return 0
  fi
  sysctl -w net.ipv4.ip_forward=1 >/dev/null 2>&1 || true
  if command -v nft >/dev/null 2>&1; then
    nft delete table ip dotcore_nat 2>/dev/null || true
    if nft -f - <<NFT_EOF 2>/dev/null
table ip dotcore_nat {
  chain postrouting {
    type nat hook postrouting priority 100; policy accept;
    oifname "${UPLINK}" ip saddr 10.42.0.0/24 masquerade
  }
}
NFT_EOF
    then
      echo "1"
      return 0
    fi
  elif command -v iptables >/dev/null 2>&1; then
    iptables -t nat -C POSTROUTING -s 10.42.0.0/24 -o "$UPLINK" -j MASQUERADE 2>/dev/null || \
      iptables -t nat -A POSTROUTING -s 10.42.0.0/24 -o "$UPLINK" -j MASQUERADE 2>/dev/null || true
    echo "1"
    return 0
  fi
  echo "0"
}

teardown_nat() {
  if command -v nft >/dev/null 2>&1; then
    nft delete table ip dotcore_nat 2>/dev/null || true
  fi
}

write_ap_configs() {
  AP_IF="$1"
  CHANNEL="$2"
  HW_MODE="$3"
  HAS_UPLINK="$4"

  cat > "${RUN_DIR}/hostapd.conf" <<EOF
interface=${AP_IF}
driver=nl80211
ssid=${SSID}
hw_mode=${HW_MODE}
channel=${CHANNEL}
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

  if [ "$HAS_UPLINK" = "1" ]; then
    DNS_UPSTREAM="server=1.1.1.1
server=8.8.8.8"
  else
    DNS_UPSTREAM="no-resolv"
  fi

  cat > "${RUN_DIR}/dnsmasq.conf" <<EOF
interface=${AP_IF}
bind-interfaces
dhcp-range=10.42.0.10,10.42.0.100,255.255.255.0,12h
dhcp-option=3,${AP_IP}
dhcp-option=6,${AP_IP}
address=/dotcore.os/${AP_IP}
address=/dotcore.local/${AP_IP}
${DNS_UPSTREAM}
EOF
}

save_state() {
  cat > "$STATE_FILE" <<EOF
MODE=$1
AP_IFACE=$2
CHANNEL=$3
BAND=$4
NAT=$5
UPLINK=$6
SSID=${SSID}
AP_IP=${AP_IP}
EOF
}

start_on_iface() {
  AP_IF="$1"
  CHANNEL="$2"
  HW_MODE="$3"
  MODE="$4"

  ip link set "$AP_IF" up 2>/dev/null || true
  ip addr flush dev "$AP_IF" 2>/dev/null || true
  ip addr add "${AP_IP}/24" dev "$AP_IF"

  UPLINK=$(detect_uplink_iface "$AP_IF")
  NAT_ON=$(setup_nat "$AP_IF" "$UPLINK")
  write_ap_configs "$AP_IF" "$CHANNEL" "$HW_MODE" "$NAT_ON"

  if ! hostapd -B -P "$HOSTAPD_PID" "${RUN_DIR}/hostapd.conf"; then
    return 1
  fi
  dnsmasq --conf-file="${RUN_DIR}/dnsmasq.conf" --pid-file="$DNSMASQ_PID"

  BAND="2.4GHz"
  [ "$HW_MODE" = "a" ] && BAND="5GHz"
  save_state "$MODE" "$AP_IF" "$CHANNEL" "$BAND" "$NAT_ON" "${UPLINK:-none}"
  echo "[HOTSPOT] Ready [${MODE}] on ${AP_IF} (ch ${CHANNEL} / ${BAND}, NAT=${NAT_ON}) -> http://${AP_IP}:8080"
  return 0
}

cmd_start() {
  if is_active; then
    echo "[HOTSPOT] Already active (${SSID} -> http://${AP_IP}:8080)"
    exit 0
  fi

  # 1) Dual-radio mode if a dedicated USB Wi-Fi adapter (wlan1) is attached
  if [ -d "/sys/class/net/${USB_AP_IFACE}" ]; then
    echo "[HOTSPOT] USB Wi-Fi ${USB_AP_IFACE} detected — starting DUAL-RADIO Hotspot..."
    if start_on_iface "$USB_AP_IFACE" "6" "g" "DUAL-RADIO"; then
      exit 0
    fi
    echo "[HOTSPOT] DUAL-RADIO start failed on ${USB_AP_IFACE}, falling back..."
  fi

  if [ ! -d "/sys/class/net/${STA_IFACE}" ]; then
    echo "[HOTSPOT] Interface ${STA_IFACE} not found."
    exit 1
  fi

  # 2) Concurrent AP+STA mode (virtual uap0 sharing wlan0's active channel)
  if [ "$HOTSPOT_CONCURRENT" = "1" ] && sta_is_connected; then
    STA_INFO=$(detect_sta_channel)
    STA_CH="${STA_INFO%% *}"
    STA_MODE="${STA_INFO##* }"
    [ -n "$STA_CH" ] || STA_CH="6"
    [ -n "$STA_MODE" ] || STA_MODE="g"
    echo "[HOTSPOT] Client Wi-Fi active on ${STA_IFACE} (ch ${STA_CH}/${STA_MODE}) — starting AP+STA via ${VIRT_AP_IFACE}..."
    iw dev "$VIRT_AP_IFACE" del 2>/dev/null || true
    if iw dev "$STA_IFACE" interface add "$VIRT_AP_IFACE" type __ap 2>/dev/null; then
      if start_on_iface "$VIRT_AP_IFACE" "$STA_CH" "$STA_MODE" "AP+STA"; then
        exit 0
      fi
      iw dev "$VIRT_AP_IFACE" del 2>/dev/null || true
    fi
    echo "[HOTSPOT] Virtual ${VIRT_AP_IFACE} unavailable on this channel — falling back to STANDALONE..."
  fi

  # 3) Standalone AP mode on wlan0
  echo "[HOTSPOT] Starting STANDALONE Access Point '${SSID}' on ${STA_IFACE} (${AP_IP})..."
  rc-service wpa_supplicant stop 2>/dev/null || true
  killall wpa_supplicant 2>/dev/null || true
  iw dev "$VIRT_AP_IFACE" del 2>/dev/null || true
  ip link set "$STA_IFACE" down 2>/dev/null || true
  ip addr flush dev "$STA_IFACE" 2>/dev/null || true
  start_on_iface "$STA_IFACE" "6" "g" "STANDALONE"
}

cmd_stop() {
  echo "[HOTSPOT] Stopping Access Point..."
  PREV_MODE=""
  PREV_IF="$STA_IFACE"
  if [ -f "$STATE_FILE" ]; then
    # shellcheck disable=SC1090
    . "$STATE_FILE" || true
    PREV_MODE="${MODE:-}"
    PREV_IF="${AP_IFACE:-$STA_IFACE}"
  fi

  if [ -f "$HOSTAPD_PID" ]; then
    kill "$(cat "$HOSTAPD_PID")" 2>/dev/null || true
    rm -f "$HOSTAPD_PID"
  fi
  if [ -f "$DNSMASQ_PID" ]; then
    kill "$(cat "$DNSMASQ_PID")" 2>/dev/null || true
    rm -f "$DNSMASQ_PID"
  fi

  teardown_nat
  rm -f "$STATE_FILE"

  if [ -d "/sys/class/net/${VIRT_AP_IFACE}" ]; then
    ip addr flush dev "$VIRT_AP_IFACE" 2>/dev/null || true
    iw dev "$VIRT_AP_IFACE" del 2>/dev/null || true
  fi

  if [ "$PREV_MODE" = "STANDALONE" ] || [ "$PREV_IF" = "$STA_IFACE" ]; then
    ip addr flush dev "$STA_IFACE" 2>/dev/null || true
    if [ -f /etc/wpa_supplicant/wpa_supplicant.conf ]; then
      rc-service wpa_supplicant start 2>/dev/null || true
    fi
  elif [ -d "/sys/class/net/${PREV_IF}" ]; then
    ip addr flush dev "$PREV_IF" 2>/dev/null || true
  fi
}

cmd_info() {
  if is_active; then
    echo "ACTIVE=1"
    if [ -f "$STATE_FILE" ]; then
      cat "$STATE_FILE"
    else
      echo "MODE=STANDALONE"
      echo "AP_IFACE=${STA_IFACE}"
      echo "CHANNEL=6"
      echo "BAND=2.4GHz"
      echo "NAT=0"
      echo "UPLINK=none"
      echo "SSID=${SSID}"
      echo "AP_IP=${AP_IP}"
    fi
  else
    echo "ACTIVE=0"
    echo "MODE=OFF"
    echo "SSID=${SSID}"
    echo "AP_IP=${AP_IP}"
  fi
}

cmd_auto() {
  # Give Ethernet and client Wi-Fi a short window to associate at boot
  sleep 6
  if [ -f /etc/wpa_supplicant/wpa_supplicant.conf ]; then
    sleep 6
  fi

  if [ "$HOTSPOT_CONCURRENT" = "1" ]; then
    echo "[HOTSPOT] Auto-booting concurrent Hotspot (${SSID})..."
    cmd_start
    exit 0
  fi

  # Non-concurrent fallback: only start AP if both eth0 and client Wi-Fi are offline
  ETH_CARRIER="0"
  if [ -f /sys/class/net/eth0/carrier ]; then
    ETH_CARRIER=$(cat /sys/class/net/eth0/carrier 2>/dev/null || echo "0")
  fi
  if [ "$ETH_CARRIER" = "1" ] || sta_is_connected; then
    echo "[HOTSPOT] Existing uplink detected and concurrent mode disabled."
    exit 0
  fi

  cmd_start
}

case "${1:-status}" in
  start) cmd_start ;;
  stop) cmd_stop ;;
  restart) cmd_stop; sleep 1; cmd_start ;;
  auto) cmd_auto ;;
  info) cmd_info ;;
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
    echo "Usage: dotcore-hotspot {start|stop|restart|status|info|auto}"
    exit 1
    ;;
esac
