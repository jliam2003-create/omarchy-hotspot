#!/usr/bin/env bash
set -euo pipefail

# Narrowly scoped privileged helper for Omarchy Wi-Fi Hotspot.
# Install root-owned (0755) at /usr/local/libexec/omarchy-hotspot-helper.
# Accepts only fixed subcommands with validated arguments; reads SSID and
# passphrase strictly from stdin so secrets never appear in argv.

PATH="/usr/sbin:/usr/bin:/sbin:/bin"
export PATH

AP_IFACE="ap0"
AP_GATEWAY="10.42.0.1"
AP_SUBNET="10.42.0.0/24"
RUN_DIR="/run/omarchy-hotspot"
NM_UNMANAGED_CONF="/run/NetworkManager/conf.d/99-omarchy-hotspot.conf"

if [[ "$EUID" -ne 0 ]]; then
  echo "omarchy-hotspot-helper must run as root." >&2
  exit 1
fi

json_escape() {
  local s="${1:-}"
  s="${s//\\/\\\\}"
  s="${s//\"/\\\"}"
  s="${s//$'\n'/\\n}"
  s="${s//$'\r'/}"
  s="${s//$'\t'/\\t}"
  printf '%s' "$s"
}

validate_iface_name() {
  [[ "${1:-}" =~ ^[A-Za-z0-9][A-Za-z0-9_.:-]{0,14}$ ]]
}

validate_mac() {
  [[ "${1:-}" =~ ^([0-9a-fA-F]{2}:){5}[0-9a-fA-F]{2}$ ]]
}

stop_pid_file() {
  local pf="$1"
  [[ -r "$pf" && ! -L "$pf" ]] || return 0
  local pid
  pid="$(cat "$pf" 2>/dev/null || true)"
  if [[ "$pid" =~ ^[0-9]+$ ]]; then
    kill "$pid" 2>/dev/null || true
  fi
}

cmd_start_ap() {
  local wifi_if="${1:-}"
  local ap_mac="${2:-}"
  local freq="${3:-}"
  local caller_gid="${4:-}"

  validate_iface_name "$wifi_if" || { echo "Invalid interface name." >&2; exit 1; }
  [[ -z "$ap_mac" ]] || validate_mac "$ap_mac" || { echo "Invalid AP MAC address." >&2; exit 1; }
  [[ "$freq" =~ ^[0-9]{4,5}$ ]] || { echo "Invalid frequency." >&2; exit 1; }
  [[ "$caller_gid" =~ ^[0-9]+$ ]] || { echo "Invalid group id." >&2; exit 1; }

  local ssid="" pass=""
  IFS= read -r ssid || true
  IFS= read -r pass || true
  ssid="${ssid%$'\r'}"
  pass="${pass%$'\r'}"
  if [[ ${#ssid} -lt 1 || ${#ssid} -gt 32 || ${#pass} -lt 8 || ${#pass} -gt 63 ]]; then
    echo "Invalid SSID or passphrase on stdin." >&2
    exit 1
  fi

  # 1. Stop any leftover hotspot daemons and stale virtual interface.
  stop_pid_file "$RUN_DIR/wpa.pid"
  stop_pid_file "$RUN_DIR/dnsmasq.pid"
  rm -rf "$RUN_DIR"
  mkdir -p "$RUN_DIR"
  chmod 755 "$RUN_DIR"

  # 2. Tell NetworkManager to leave ap0 unmanaged BEFORE creating it so NM
  #    never switches ap0 into managed mode (which violates #{ managed } <= 1).
  mkdir -p "$(dirname "$NM_UNMANAGED_CONF")"
  printf '[keyfile]\nunmanaged-devices=interface-name:%s\n' "$AP_IFACE" > "$NM_UNMANAGED_CONF"
  nmcli general reload conf >/dev/null 2>&1 || true

  if ip link show dev "$AP_IFACE" >/dev/null 2>&1; then
    iw dev "$AP_IFACE" del 2>/dev/null || true
  fi

  rfkill unblock wifi 2>/dev/null || true

  # 3. Create virtual AP interface with distinct locally-administered MAC.
  iw dev "$wifi_if" interface add "$AP_IFACE" type __ap
  if [[ -n "$ap_mac" ]]; then
    ip link set dev "$AP_IFACE" address "$ap_mac" 2>/dev/null || true
  fi
  ip addr flush dev "$AP_IFACE" 2>/dev/null || true
  ip addr add "${AP_GATEWAY}/24" dev "$AP_IFACE"
  ip link set dev "$AP_IFACE" up

  # 4. Write wpa_supplicant AP config (WPA2-PSK, mode=2) on the exact same channel.
  local wpa_conf="$RUN_DIR/wpa_ap.conf"
  local esc_ssid esc_pass
  umask 077
  esc_ssid="${ssid//\\/\\\\}"
  esc_ssid="${esc_ssid//\"/\\\"}"
  esc_pass="${pass//\\/\\\\}"
  esc_pass="${esc_pass//\"/\\\"}"
  {
    printf 'ctrl_interface=DIR=%s/wpa_ctrl GROUP=%s\n' "$RUN_DIR" "$caller_gid"
    printf 'ap_scan=2\n'
    printf 'network={\n'
    printf '    mode=2\n'
    printf '    proto=RSN\n'
    printf '    key_mgmt=WPA-PSK\n'
    printf '    pairwise=CCMP\n'
    printf '    group=CCMP\n'
    printf '    frequency=%s\n' "$freq"
    printf '    ssid="%s"\n' "$esc_ssid"
    printf '    psk="%s"\n' "$esc_pass"
    printf '}\n'
  } > "$wpa_conf"
  umask 022

  # 5. Start wpa_supplicant in AP mode and verify AP-ENABLED.
  wpa_supplicant -B -i "$AP_IFACE" -D nl80211 -c "$wpa_conf" -P "$RUN_DIR/wpa.pid" -f "$RUN_DIR/wpa.log"
  local ap_ok=0
  for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16; do
    if grep -q "AP-ENABLED" "$RUN_DIR/wpa.log" 2>/dev/null; then
      ap_ok=1
      break
    fi
    if [[ -r "$RUN_DIR/wpa.pid" ]]; then
      local wp
      wp="$(cat "$RUN_DIR/wpa.pid" 2>/dev/null || true)"
      if [[ "$wp" =~ ^[0-9]+$ ]] && ! kill -0 "$wp" 2>/dev/null; then
        break
      fi
    fi
    sleep 0.25
  done

  if [[ "$ap_ok" -ne 1 ]]; then
    local err_msg
    err_msg="$(grep -E "failed|Could not|not allowed|REJECT|ERROR|unavailable" "$RUN_DIR/wpa.log" 2>/dev/null | tail -n 3 || true)"
    stop_pid_file "$RUN_DIR/wpa.pid"
    iw dev "$AP_IFACE" del 2>/dev/null || true
    rm -rf "$RUN_DIR"
    rm -f "$NM_UNMANAGED_CONF"
    nmcli general reload conf >/dev/null 2>&1 || true
    if [[ -n "$err_msg" ]]; then
      printf '%s\n' "$err_msg" >&2
    else
      echo "wpa_supplicant failed to enable AP mode on $AP_IFACE (frequency $freq MHz)." >&2
    fi
    exit 1
  fi

  # 6. Start dnsmasq bound strictly to ap0 for DHCP + DNS.
  touch "$RUN_DIR/dnsmasq.leases"
  chmod 644 "$RUN_DIR/dnsmasq.leases"
  dnsmasq \
    --conf-file=/dev/null \
    --bind-interfaces \
    --interface="$AP_IFACE" \
    --except-interface=lo \
    --listen-address="$AP_GATEWAY" \
    --dhcp-range=10.42.0.10,10.42.0.250,255.255.255.0,12h \
    --dhcp-option=option:router,"$AP_GATEWAY" \
    --dhcp-leasefile="$RUN_DIR/dnsmasq.leases" \
    --pid-file="$RUN_DIR/dnsmasq.pid"

  # 7. Enable IPv4 forwarding + NAT + UFW rules so clients reach the internet.
  sysctl -w net.ipv4.ip_forward=1 >/dev/null 2>&1 || true
  iptables -t nat -C POSTROUTING -s "$AP_SUBNET" -o "$wifi_if" -j MASQUERADE 2>/dev/null \
    || iptables -t nat -A POSTROUTING -s "$AP_SUBNET" -o "$wifi_if" -j MASQUERADE
  iptables -C FORWARD -i "$AP_IFACE" -o "$wifi_if" -j ACCEPT 2>/dev/null \
    || iptables -I FORWARD 1 -i "$AP_IFACE" -o "$wifi_if" -j ACCEPT
  iptables -C FORWARD -i "$wifi_if" -o "$AP_IFACE" -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT 2>/dev/null \
    || iptables -I FORWARD 1 -i "$wifi_if" -o "$AP_IFACE" -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT

  if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "Status: active"; then
    ufw allow in on "$AP_IFACE" to any port 67 proto udp comment "omarchy-hotspot" >/dev/null 2>&1 || true
    ufw allow in on "$AP_IFACE" to any port 53 comment "omarchy-hotspot" >/dev/null 2>&1 || true
    ufw route allow in on "$AP_IFACE" out on "$wifi_if" comment "omarchy-hotspot" >/dev/null 2>&1 || true
  fi

  # Record non-secret metadata for status queries.
  printf '{"ssid":"%s","wifiIface":"%s","apIface":"%s","freq":"%s"}\n' \
    "$(json_escape "$ssid")" "$(json_escape "$wifi_if")" "$(json_escape "$AP_IFACE")" "$(json_escape "$freq")" > "$RUN_DIR/state.json"
  chmod 644 "$RUN_DIR/state.json"
}

cmd_stop_ap() {
  local wifi_if=""
  if [[ -r "$RUN_DIR/state.json" && ! -L "$RUN_DIR/state.json" ]] && command -v jq >/dev/null 2>&1; then
    wifi_if="$(jq -r '.wifiIface // empty' "$RUN_DIR/state.json" 2>/dev/null || true)"
  fi

  stop_pid_file "$RUN_DIR/dnsmasq.pid"
  stop_pid_file "$RUN_DIR/wpa.pid"
  sleep 0.2

  if validate_iface_name "$wifi_if"; then
    iptables -t nat -D POSTROUTING -s "$AP_SUBNET" -o "$wifi_if" -j MASQUERADE 2>/dev/null || true
    iptables -D FORWARD -i "$AP_IFACE" -o "$wifi_if" -j ACCEPT 2>/dev/null || true
    iptables -D FORWARD -i "$wifi_if" -o "$AP_IFACE" -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT 2>/dev/null || true
  fi

  if ip link show dev "$AP_IFACE" >/dev/null 2>&1; then
    ip link set dev "$AP_IFACE" down 2>/dev/null || true
    iw dev "$AP_IFACE" del 2>/dev/null || true
  fi

  rm -rf "$RUN_DIR"
  rm -f "$NM_UNMANAGED_CONF"
  nmcli general reload conf >/dev/null 2>&1 || true
}

cmd_ensure_ufw() {
  local ap_if="${1:-}"
  validate_iface_name "$ap_if" || { echo "Invalid interface name." >&2; exit 1; }
  sysctl -w net.ipv4.ip_forward=1 >/dev/null 2>&1 || true
  if command -v ufw >/dev/null 2>&1; then
    ufw allow in on "$ap_if" to any port 67 proto udp comment "omarchy-hotspot" >/dev/null 2>&1 || true
    ufw allow in on "$ap_if" to any port 53 comment "omarchy-hotspot" >/dev/null 2>&1 || true
    ufw route allow in on "$ap_if" comment "omarchy-hotspot" >/dev/null 2>&1 || true
  fi
}

cmd_kick_station() {
  local ap_if="${1:-}"
  local mac="${2:-}"
  validate_iface_name "$ap_if" || { echo "Invalid interface name." >&2; exit 1; }
  validate_mac "$mac" || { echo "Invalid MAC address." >&2; exit 1; }
  iw dev "$ap_if" station del "$mac"
}

case "${1:-}" in
  start-ap)     shift; cmd_start_ap "$@" ;;
  stop-ap)      cmd_stop_ap ;;
  ensure-ufw)   shift; cmd_ensure_ufw "$@" ;;
  kick-station) shift; cmd_kick_station "$@" ;;
  *)            echo "Usage: omarchy-hotspot-helper {start-ap|stop-ap|ensure-ufw|kick-station}" >&2; exit 2 ;;
esac
