#!/usr/bin/env bash
set -euo pipefail

# Omarchy Wi-Fi Hotspot control helper.
# - "wifi-share" mode (AP+STA): creates an unmanaged virtual AP interface (ap0)
#   on the same Wi-Fi channel and runs wpa_supplicant (mode=2) + dnsmasq + NAT
#   so your Wi-Fi stays connected while broadcasting a hotspot.
# - "direct" mode: uses NetworkManager's built-in shared AP mode directly on
#   the Wi-Fi adapter (best when sharing Ethernet).

CONN_NAME="omarchy-hotspot"
AP_IFACE="ap0"
AP_GATEWAY="10.42.0.1"
AP_SUBNET="10.42.0.0/24"
RUN_DIR="/run/omarchy-hotspot"
NM_UNMANAGED_CONF="/run/NetworkManager/conf.d/99-omarchy-hotspot.conf"
CONFIG_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/omarchy"
CONFIG_FILE="$CONFIG_DIR/hotspot.json"

json_escape() {
  local s="${1:-}"
  s="${s//\\/\\\\}"
  s="${s//\"/\\\"}"
  s="${s//$'\n'/\\n}"
  s="${s//$'\r'/}"
  s="${s//$'\t'/\\t}"
  printf '%s' "$s"
}

find_wifi_iface() {
  local dev
  while IFS=: read -r dev type state; do
    if [[ "$type" == "wifi" && "$dev" != "$AP_IFACE" && -n "$dev" ]]; then
      printf '%s' "$dev"
      return 0
    fi
  done < <(nmcli -t -f DEVICE,TYPE,STATE dev 2>/dev/null || true)

  iw dev 2>/dev/null | awk '/Interface/ && $2 != "'"$AP_IFACE"'" { print $2; exit }'
}

supports_ap_sta() {
  iw list 2>/dev/null | awk '
    /valid interface combinations:/ { in_combo = 1; next }
    in_combo && /^\t[^\t]/ { in_combo = 0 }
    in_combo && /managed/ && /AP/ { found = 1; exit }
    END { exit(found ? 0 : 1) }
  '
}

wifi_channel_of() {
  local iface="$1"
  iw dev "$iface" info 2>/dev/null | awk '/channel / { print $2; exit }'
}

wifi_freq_of() {
  local iface="$1"
  iw dev "$iface" info 2>/dev/null | awk '/channel / { gsub(/[()]/, "", $3); print $3; exit }'
}

wifi_ssid_of() {
  local iface="$1"
  nmcli -t -f GENERAL.CONNECTION dev show "$iface" 2>/dev/null | sed 's/^GENERAL.CONNECTION://' | head -n 1
}

read_config_field() {
  local key="$1"
  local fallback="$2"
  if [[ -r "$CONFIG_FILE" ]] && command -v jq >/dev/null 2>&1; then
    local val
    val="$(jq -r --arg k "$key" '.[$k] // empty' "$CONFIG_FILE" 2>/dev/null || true)"
    if [[ -n "$val" ]]; then
      printf '%s' "$val"
      return 0
    fi
  fi
  printf '%s' "$fallback"
}

save_config() {
  local mode="$1"
  local ssid="$2"
  local pass="$3"
  mkdir -p "$CONFIG_DIR"
  local tmp
  tmp="$(mktemp "$CONFIG_DIR/.hotspot.XXXXXX")"
  chmod 600 "$tmp"
  # Write JSON with shell builtins so the passphrase never appears in any child argv.
  printf '{"mode":"%s","ssid":"%s","password":"%s"}\n' \
    "$(json_escape "$mode")" \
    "$(json_escape "$ssid")" \
    "$(json_escape "$pass")" > "$tmp"
  mv -f "$tmp" "$CONFIG_FILE"
  chmod 600 "$CONFIG_FILE"
}

derive_ap_mac() {
  local base_mac="$1"
  awk -F: '{
    b0 = strtonum("0x" $1)
    b5 = strtonum("0x" $6)
    b0 = or(and(b0, 0xFE), 0x02)
    b5 = (b5 + 1) % 256
    printf "%02x:%s:%s:%s:%s:%02x\n", b0, $2, $3, $4, $5, b5
  }' <<< "$base_mac"
}

validate_iface_name() {
  [[ "$1" =~ ^[A-Za-z0-9][A-Za-z0-9_.:-]{0,14}$ ]]
}

validate_mac() {
  [[ "$1" =~ ^([0-9a-fA-F]{2}:){5}[0-9a-fA-F]{2}$ ]]
}

ap_sta_is_running() {
  [[ -r "$RUN_DIR/wpa.pid" ]] || return 1
  local pid
  pid="$(cat "$RUN_DIR/wpa.pid" 2>/dev/null || true)"
  [[ -n "$pid" && -d "/proc/$pid" ]] || return 1
  ip link show dev "$AP_IFACE" >/dev/null 2>&1
}

active_ap_info() {
  # Returns: active|ap_iface|ap_ssid|ap_ip|ap_channel|mode
  if ap_sta_is_running; then
    local ap_ssid ap_ip ap_chan
    ap_ssid=""
    if [[ -r "$RUN_DIR/state.json" ]] && command -v jq >/dev/null 2>&1; then
      ap_ssid="$(jq -r '.ssid // empty' "$RUN_DIR/state.json" 2>/dev/null || true)"
    fi
    [[ -z "$ap_ssid" ]] && ap_ssid="$(iw dev "$AP_IFACE" info 2>/dev/null | awk '/ssid / { sub(/^[[:space:]]*ssid /, ""); print; exit }' || true)"
    ap_ip="$(ip -4 -o addr show dev "$AP_IFACE" 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -n 1 || true)"
    ap_chan="$(wifi_channel_of "$AP_IFACE" || true)"
    printf 'true|%s|%s|%s|%s|wifi-share' "$AP_IFACE" "$ap_ssid" "${ap_ip:-$AP_GATEWAY}" "$ap_chan"
    return 0
  fi

  local active_dev
  active_dev="$(nmcli -t -f NAME,DEVICE connection show --active 2>/dev/null | awk -F: -v c="$CONN_NAME" '$1 == c { print $2; exit }')"
  if [[ -z "$active_dev" ]]; then
    while IFS=: read -r cname cdev; do
      [[ -z "$cdev" ]] && continue
      local cmode
      cmode="$(nmcli -g 802-11-wireless.mode connection show "$cname" 2>/dev/null || true)"
      if [[ "$cmode" == "ap" ]]; then
        CONN_NAME="$cname"
        active_dev="$cdev"
        break
      fi
    done < <(nmcli -t -f NAME,DEVICE connection show --active 2>/dev/null || true)
  fi

  if [[ -z "$active_dev" ]]; then
    printf 'false|||||'
    return 0
  fi

  local ap_ssid ap_ip ap_chan
  ap_ssid="$(nmcli -g 802-11-wireless.ssid connection show "$CONN_NAME" 2>/dev/null | head -n 1 || true)"
  ap_ip="$(ip -4 -o addr show dev "$active_dev" 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -n 1 || true)"
  ap_chan="$(wifi_channel_of "$active_dev" || true)"
  printf 'true|%s|%s|%s|%s|direct' "$active_dev" "$ap_ssid" "$ap_ip" "$ap_chan"
}

count_clients() {
  local iface="$1"
  [[ -z "$iface" ]] && { printf '0'; return 0; }
  local n
  n="$(iw dev "$iface" station dump 2>/dev/null | grep -c '^Station ' || true)"
  printf '%s' "${n:-0}"
}

emit_device_json() {
  local mac="$1"
  local signal="$2"
  local lease_file="$3"
  local neigh_dump="$4"
  local is_first="$5"

  local ip="" name=""
  if [[ -r "$lease_file" ]]; then
    read -r ip name < <(awk -v m="$mac" 'tolower($2) == m { print $3, $4; exit }' "$lease_file" 2>/dev/null || true)
    [[ "$name" == "*" ]] && name=""
  fi
  if [[ -z "$ip" && -n "$neigh_dump" ]]; then
    ip="$(awk -v m="$mac" 'tolower($0) ~ m { print $1; exit }' <<< "$neigh_dump" || true)"
  fi
  name="${name:0:40}"
  ip="${ip:0:45}"
  signal="${signal:0:16}"

  [[ "$is_first" -eq 0 ]] && printf ','
  printf '{"mac":"%s","ip":"%s","name":"%s","signal":"%s"}' \
    "$(json_escape "$mac")" \
    "$(json_escape "$ip")" \
    "$(json_escape "$name")" \
    "$(json_escape "$signal")"
}

list_connected_devices_json() {
  local iface="$1"
  [[ -z "$iface" ]] && { printf '[]'; return 0; }

  local lease_file="$RUN_DIR/dnsmasq.leases"
  if [[ ! -r "$lease_file" ]]; then
    lease_file="/var/lib/NetworkManager/dnsmasq-${iface}.leases"
  fi
  local neigh_dump station_dump
  neigh_dump="$(ip neigh show dev "$iface" 2>/dev/null || true)"
  station_dump="$(iw dev "$iface" station dump 2>/dev/null || true)"

  local first=1
  local count=0
  local mac="" signal=""

  printf '['
  while IFS= read -r line; do
    if [[ "$line" =~ ^Station[[:space:]]+([0-9a-fA-F:]{17}) ]]; then
      if [[ -n "$mac" && "$count" -lt 32 ]]; then
        emit_device_json "$mac" "$signal" "$lease_file" "$neigh_dump" "$first"
        first=0
        count=$((count + 1))
      fi
      mac="${BASH_REMATCH[1],,}"
      signal=""
    elif [[ "$line" =~ signal:[[:space:]]+(-?[0-9]+)[[:space:]]+dBm ]]; then
      signal="${BASH_REMATCH[1]} dBm"
    fi
  done <<< "$station_dump"

  if [[ -n "$mac" && "$count" -lt 32 ]]; then
    emit_device_json "$mac" "$signal" "$lease_file" "$neigh_dump" "$first"
  fi
  printf ']'
}

list_blocked_devices_json() {
  local iface="$1"
  if [[ "$iface" != "$AP_IFACE" ]] || ! command -v wpa_cli >/dev/null 2>&1 || [[ ! -S "$RUN_DIR/wpa_ctrl/$AP_IFACE" ]]; then
    printf '[]'
    return 0
  fi

  local lease_file="$RUN_DIR/dnsmasq.leases"
  local first=1
  local count=0
  local line mac name

  printf '['
  while IFS= read -r line; do
    mac="$(printf '%s' "$line" | tr -d '[:space:]' | tr 'A-F' 'a-f')"
    if validate_mac "$mac" && [[ "$count" -lt 32 ]]; then
      name=""
      if [[ -r "$lease_file" ]]; then
        name="$(awk -v m="$mac" 'tolower($2) == m { print $4; exit }' "$lease_file" 2>/dev/null || true)"
        [[ "$name" == "*" ]] && name=""
      fi
      name="${name:0:40}"
      [[ "$first" -eq 0 ]] && printf ','
      printf '{"mac":"%s","name":"%s"}' "$(json_escape "$mac")" "$(json_escape "$name")"
      first=0
      count=$((count + 1))
    fi
  done < <(wpa_cli -p "$RUN_DIR/wpa_ctrl" -i "$AP_IFACE" deny_acl SHOW 2>/dev/null || true)
  printf ']'
}

cmd_status() {
  local wifi_if wifi_ssid wifi_chan concurrent has_dnsmasq has_qrencode
  wifi_if="$(find_wifi_iface || true)"
  wifi_ssid=""
  wifi_chan=""
  if [[ -n "$wifi_if" ]]; then
    wifi_ssid="$(wifi_ssid_of "$wifi_if" || true)"
    [[ "$wifi_ssid" == "--" ]] && wifi_ssid=""
    wifi_chan="$(wifi_channel_of "$wifi_if" || true)"
  fi

  if supports_ap_sta; then concurrent="true"; else concurrent="false"; fi
  if command -v dnsmasq >/dev/null 2>&1; then has_dnsmasq="true"; else has_dnsmasq="false"; fi
  if command -v qrencode >/dev/null 2>&1; then has_qrencode="true"; else has_qrencode="false"; fi

  local active ap_iface ap_ssid ap_ip ap_chan active_mode clients devices_json blocked_json
  IFS='|' read -r active ap_iface ap_ssid ap_ip ap_chan active_mode <<< "$(active_ap_info)"
  clients="$(count_clients "$ap_iface")"
  devices_json="$(list_connected_devices_json "$ap_iface")"
  blocked_json="$(list_blocked_devices_json "$ap_iface")"

  local default_ssid default_pass saved_ssid saved_pass saved_mode
  default_ssid="$(hostname 2>/dev/null | tr -cd 'A-Za-z0-9_-' | cut -c1-20)-Hotspot"
  [[ "$default_ssid" == "-Hotspot" ]] && default_ssid="Omarchy-Hotspot"
  default_pass="$(read_config_field "password" "")"
  if [[ -z "$default_pass" ]]; then
    default_pass="$(od -An -tx1 -N 16 /dev/urandom 2>/dev/null | tr -d ' \n' | cut -c1-12 || true)"
    [[ ${#default_pass} -lt 8 ]] && default_pass="Omarchy2026!"
  fi
  saved_ssid="$(read_config_field "ssid" "$default_ssid")"
  saved_pass="$default_pass"
  if [[ "$concurrent" == "true" ]]; then
    saved_mode="$(read_config_field "mode" "wifi-share")"
  else
    saved_mode="$(read_config_field "mode" "direct")"
  fi

  if [[ ! -f "$CONFIG_FILE" ]]; then
    save_config "$saved_mode" "$saved_ssid" "$saved_pass" 2>/dev/null || true
  fi

  local active_pass=""
  if [[ "$active" == "true" ]]; then
    if [[ "$active_mode" == "direct" ]]; then
      active_pass="$(nmcli -s -g 802-11-wireless-security.psk connection show "$CONN_NAME" 2>/dev/null | head -n 1 || true)"
    fi
    [[ -z "$active_pass" ]] && active_pass="$saved_pass"
  fi

  printf '{"active":%s,"mode":"%s","wifiIface":"%s","wifiSsid":"%s","wifiChannel":"%s","apIface":"%s","apSsid":"%s","apPassword":"%s","apIp":"%s","apChannel":"%s","clients":%s,"connectedDevices":%s,"blockedDevices":%s,"supportsConcurrent":%s,"hasDnsmasq":%s,"hasQrencode":%s,"savedSsid":"%s","savedPassword":"%s","savedMode":"%s"}\n' \
    "$active" \
    "$(json_escape "$active_mode")" \
    "$(json_escape "$wifi_if")" \
    "$(json_escape "$wifi_ssid")" \
    "$(json_escape "$wifi_chan")" \
    "$(json_escape "$ap_iface")" \
    "$(json_escape "$ap_ssid")" \
    "$(json_escape "$active_pass")" \
    "$(json_escape "$ap_ip")" \
    "$(json_escape "$ap_chan")" \
    "$clients" \
    "$devices_json" \
    "$blocked_json" \
    "$concurrent" \
    "$has_dnsmasq" \
    "$has_qrencode" \
    "$(json_escape "$saved_ssid")" \
    "$(json_escape "$saved_pass")" \
    "$(json_escape "$saved_mode")"
}

start_ap_sta_privileged() {
  local wifi_if="$1"
  local ap_mac="$2"
  local freq="$3"
  local ssid="$4"
  local pass="$5"

  validate_iface_name "$wifi_if" || { echo "Invalid interface name" >&2; return 1; }
  [[ -z "$ap_mac" ]] || validate_mac "$ap_mac" || { echo "Invalid AP MAC address" >&2; return 1; }
  [[ "$freq" =~ ^[0-9]{4,5}$ ]] || { echo "Invalid frequency" >&2; return 1; }

  local caller_gid script_self
  caller_gid="$(id -g)"
  script_self="$(readlink -f -- "${BASH_SOURCE[0]}")"

  # Pass SSID and passphrase over stdin (using the bash printf builtin) so
  # credentials never appear in pkexec or child process arguments.
  printf '%s\n%s\n' "$ssid" "$pass" \
    | pkexec bash "$script_self" _root-start "$wifi_if" "$ap_mac" "$freq" "$caller_gid"
}

cmd_root_start() {
  if [[ "$EUID" -ne 0 ]]; then
    echo "Privileged hotspot start requires root." >&2
    exit 1
  fi

  local WIFI_IF="${1:-}"
  local AP_MAC="${2:-}"
  local FREQ="${3:-}"
  local CALLER_GID="${4:-}"
  local AP_IF="$AP_IFACE"
  local AP_GW="$AP_GATEWAY"
  local AP_NET="$AP_SUBNET"
  local RDIR="$RUN_DIR"
  local NM_CONF="$NM_UNMANAGED_CONF"

  validate_iface_name "$WIFI_IF" || { echo "Invalid interface name" >&2; exit 1; }
  [[ -z "$AP_MAC" ]] || validate_mac "$AP_MAC" || { echo "Invalid AP MAC address" >&2; exit 1; }
  [[ "$FREQ" =~ ^[0-9]{4,5}$ ]] || { echo "Invalid frequency" >&2; exit 1; }
  [[ "$CALLER_GID" =~ ^[0-9]+$ ]] || { echo "Invalid group id" >&2; exit 1; }

  local SSID="" PASS=""
  IFS= read -r SSID || true
  IFS= read -r PASS || true
  SSID="${SSID%$'\r'}"
  PASS="${PASS%$'\r'}"
  if [[ ${#SSID} -lt 1 || ${#SSID} -gt 32 || ${#PASS} -lt 8 || ${#PASS} -gt 63 ]]; then
    echo "Invalid SSID or passphrase on stdin." >&2
    exit 1
  fi

  # 1. Stop any leftover hotspot daemons and stale virtual interface.
  for pf in "$RDIR/wpa.pid" "$RDIR/dnsmasq.pid"; do
    if [[ -r "$pf" ]]; then
      kill "$(cat "$pf" 2>/dev/null || true)" 2>/dev/null || true
    fi
  done
  rm -rf "$RDIR"
  mkdir -p "$RDIR"
  chmod 755 "$RDIR"

  # 2. Tell NetworkManager to leave ap0 unmanaged BEFORE creating it so NM
  #    never switches ap0 into managed mode (which violates #{ managed } <= 1).
  mkdir -p "$(dirname "$NM_CONF")"
  printf '[keyfile]\nunmanaged-devices=interface-name:%s\n' "$AP_IF" > "$NM_CONF"
  nmcli general reload conf >/dev/null 2>&1 || true

  if ip link show dev "$AP_IF" >/dev/null 2>&1; then
    iw dev "$AP_IF" del 2>/dev/null || true
  fi

  rfkill unblock wifi 2>/dev/null || true

  # 3. Create virtual AP interface with distinct locally-administered MAC.
  iw dev "$WIFI_IF" interface add "$AP_IF" type __ap
  if [[ -n "$AP_MAC" ]]; then
    ip link set dev "$AP_IF" address "$AP_MAC" 2>/dev/null || true
  fi
  ip addr flush dev "$AP_IF" 2>/dev/null || true
  ip addr add "${AP_GW}/24" dev "$AP_IF"
  ip link set dev "$AP_IF" up

  # 4. Write wpa_supplicant AP config (WPA2-PSK, mode=2) on the exact same channel.
  local WPA_CONF="$RDIR/wpa_ap.conf"
  local ESC_SSID ESC_PASS
  umask 077
  ESC_SSID="${SSID//\\/\\\\}"
  ESC_SSID="${ESC_SSID//\"/\\\"}"
  ESC_PASS="${PASS//\\/\\\\}"
  ESC_PASS="${ESC_PASS//\"/\\\"}"
  {
    printf 'ctrl_interface=DIR=%s/wpa_ctrl GROUP=%s\n' "$RDIR" "$CALLER_GID"
    printf 'ap_scan=2\n'
    printf 'network={\n'
    printf '    mode=2\n'
    printf '    proto=RSN\n'
    printf '    key_mgmt=WPA-PSK\n'
    printf '    pairwise=CCMP\n'
    printf '    group=CCMP\n'
    printf '    frequency=%s\n' "$FREQ"
    printf '    ssid="%s"\n' "$ESC_SSID"
    printf '    psk="%s"\n' "$ESC_PASS"
    printf '}\n'
  } > "$WPA_CONF"
  umask 022

  # 5. Start wpa_supplicant in AP mode and verify AP-ENABLED.
  wpa_supplicant -B -i "$AP_IF" -D nl80211 -c "$WPA_CONF" -P "$RDIR/wpa.pid" -f "$RDIR/wpa.log"
  local AP_OK=0
  for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16; do
    if grep -q "AP-ENABLED" "$RDIR/wpa.log" 2>/dev/null; then
      AP_OK=1
      break
    fi
    if [[ -r "$RDIR/wpa.pid" ]] && ! kill -0 "$(cat "$RDIR/wpa.pid")" 2>/dev/null; then
      break
    fi
    sleep 0.25
  done

  if [[ "$AP_OK" -ne 1 ]]; then
    local ERR_MSG
    ERR_MSG="$(grep -E "failed|Could not|not allowed|REJECT|ERROR|unavailable" "$RDIR/wpa.log" 2>/dev/null | tail -n 3 || true)"
    if [[ -r "$RDIR/wpa.pid" ]]; then
      kill "$(cat "$RDIR/wpa.pid" 2>/dev/null || true)" 2>/dev/null || true
    fi
    iw dev "$AP_IF" del 2>/dev/null || true
    rm -rf "$RDIR"
    rm -f "$NM_CONF"
    nmcli general reload conf >/dev/null 2>&1 || true
    if [[ -n "$ERR_MSG" ]]; then
      printf '%s\n' "$ERR_MSG" >&2
    else
      echo "wpa_supplicant failed to enable AP mode on $AP_IF (frequency $FREQ MHz)." >&2
    fi
    exit 1
  fi

  # 6. Start dnsmasq bound strictly to ap0 for DHCP + DNS.
  touch "$RDIR/dnsmasq.leases"
  chmod 644 "$RDIR/dnsmasq.leases"
  dnsmasq \
    --conf-file=/dev/null \
    --bind-interfaces \
    --interface="$AP_IF" \
    --except-interface=lo \
    --listen-address="$AP_GW" \
    --dhcp-range=10.42.0.10,10.42.0.250,255.255.255.0,12h \
    --dhcp-option=option:router,"$AP_GW" \
    --dhcp-leasefile="$RDIR/dnsmasq.leases" \
    --pid-file="$RDIR/dnsmasq.pid"

  # 7. Enable IPv4 forwarding + NAT + UFW rules so clients reach the internet.
  sysctl -w net.ipv4.ip_forward=1 >/dev/null 2>&1 || true
  iptables -t nat -C POSTROUTING -s "$AP_NET" -o "$WIFI_IF" -j MASQUERADE 2>/dev/null \
    || iptables -t nat -A POSTROUTING -s "$AP_NET" -o "$WIFI_IF" -j MASQUERADE
  iptables -C FORWARD -i "$AP_IF" -o "$WIFI_IF" -j ACCEPT 2>/dev/null \
    || iptables -I FORWARD 1 -i "$AP_IF" -o "$WIFI_IF" -j ACCEPT
  iptables -C FORWARD -i "$WIFI_IF" -o "$AP_IF" -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT 2>/dev/null \
    || iptables -I FORWARD 1 -i "$WIFI_IF" -o "$AP_IF" -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT

  if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "Status: active"; then
    ufw allow in on "$AP_IF" to any port 67 proto udp comment "omarchy-hotspot" >/dev/null 2>&1 || true
    ufw allow in on "$AP_IF" to any port 53 comment "omarchy-hotspot" >/dev/null 2>&1 || true
    ufw route allow in on "$AP_IF" out on "$WIFI_IF" comment "omarchy-hotspot" >/dev/null 2>&1 || true
  fi

  # Record non-secret metadata for status queries.
  printf '{"ssid":"%s","wifiIface":"%s","apIface":"%s","freq":"%s"}\n' \
    "$(json_escape "$SSID")" "$(json_escape "$WIFI_IF")" "$(json_escape "$AP_IF")" "$(json_escape "$FREQ")" > "$RDIR/state.json"
  chmod 644 "$RDIR/state.json"
}

stop_ap_sta_privileged() {
  pkexec bash -s -- "$AP_IFACE" "$AP_SUBNET" "$RUN_DIR" "$NM_UNMANAGED_CONF" <<'ROOTSCRIPT'
set -euo pipefail
AP_IF="$1"
AP_NET="$2"
RDIR="$3"
NM_CONF="$4"

WIFI_IF=""
if [[ -r "$RDIR/state.json" ]] && command -v jq >/dev/null 2>&1; then
  WIFI_IF="$(jq -r '.wifiIface // empty' "$RDIR/state.json" 2>/dev/null || true)"
fi

for pf in "$RDIR/dnsmasq.pid" "$RDIR/wpa.pid"; do
  if [[ -r "$pf" ]]; then
    kill "$(cat "$pf" 2>/dev/null || true)" 2>/dev/null || true
  fi
done
sleep 0.2

if [[ -n "$WIFI_IF" ]]; then
  iptables -t nat -D POSTROUTING -s "$AP_NET" -o "$WIFI_IF" -j MASQUERADE 2>/dev/null || true
  iptables -D FORWARD -i "$AP_IF" -o "$WIFI_IF" -j ACCEPT 2>/dev/null || true
  iptables -D FORWARD -i "$WIFI_IF" -o "$AP_IF" -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT 2>/dev/null || true
fi

if ip link show dev "$AP_IF" >/dev/null 2>&1; then
  ip link set dev "$AP_IF" down 2>/dev/null || true
  iw dev "$AP_IF" del 2>/dev/null || true
fi

rm -rf "$RDIR"
rm -f "$NM_CONF"
nmcli general reload conf >/dev/null 2>&1 || true
ROOTSCRIPT
}

ensure_ufw_direct_if_needed() {
  local ap_if="$1"
  validate_iface_name "$ap_if" || return 0
  if command -v ufw >/dev/null 2>&1 && systemctl is-active --quiet ufw 2>/dev/null; then
    if ! grep -q "omarchy-hotspot" /etc/ufw/user.rules 2>/dev/null; then
      pkexec bash -s -- "$ap_if" <<'ROOTSCRIPT'
set -euo pipefail
AP_IF="$1"
sysctl -w net.ipv4.ip_forward=1 >/dev/null 2>&1 || true
ufw allow in on "$AP_IF" to any port 67 proto udp comment "omarchy-hotspot" >/dev/null 2>&1 || true
ufw allow in on "$AP_IF" to any port 53 comment "omarchy-hotspot" >/dev/null 2>&1 || true
ufw route allow in on "$AP_IF" comment "omarchy-hotspot" >/dev/null 2>&1 || true
ROOTSCRIPT
    fi
  fi
}

cmd_start() {
  local mode="${1:-wifi-share}"
  local ssid="" pass=""
  IFS= read -r ssid || true
  IFS= read -r pass || true
  ssid="${ssid%$'\r'}"
  pass="${pass%$'\r'}"

  if [[ ${#ssid} -lt 1 || ${#ssid} -gt 32 ]]; then
    echo "Network name (SSID) must be 1 to 32 characters." >&2
    exit 1
  fi
  if [[ ${#pass} -lt 8 || ${#pass} -gt 63 ]]; then
    echo "Password must be 8 to 63 characters." >&2
    exit 1
  fi
  if ! command -v dnsmasq >/dev/null 2>&1; then
    echo "dnsmasq is required for hotspot DHCP/DNS. Install it with: omarchy-pkg-add dnsmasq" >&2
    exit 1
  fi

  save_config "$mode" "$ssid" "$pass"

  local wifi_if
  wifi_if="$(find_wifi_iface || true)"
  if [[ -z "$wifi_if" ]]; then
    echo "No Wi-Fi adapter detected." >&2
    exit 1
  fi

  # Tear down any previous direct NM hotspot profile.
  nmcli connection down "$CONN_NAME" >/dev/null 2>&1 || true
  nmcli connection delete "$CONN_NAME" >/dev/null 2>&1 || true

  if [[ "$mode" == "wifi-share" ]]; then
    if ! supports_ap_sta; then
      echo "This Wi-Fi adapter does not support simultaneous Wi-Fi + Hotspot (AP+STA). Switch to Direct AP mode." >&2
      exit 1
    fi

    local freq chan
    freq="$(wifi_freq_of "$wifi_if" || true)"
    chan="$(wifi_channel_of "$wifi_if" || true)"
    [[ -z "$freq" ]] && freq="2412"

    local base_mac ap_mac
    base_mac="$(cat "/sys/class/net/$wifi_if/address" 2>/dev/null || true)"
    ap_mac=""
    if [[ -n "$base_mac" ]]; then
      ap_mac="$(derive_ap_mac "$base_mac" || true)"
    fi

    if ! start_ap_sta_privileged "$wifi_if" "$ap_mac" "$freq" "$ssid" "$pass"; then
      if [[ -n "$chan" && "$chan" -gt 14 ]]; then
        echo "Could not start 5 GHz virtual AP (channel $chan). Intel Wi-Fi cards only allow AP+STA on 2.4 GHz networks." >&2
      fi
      exit 1
    fi

    cmd_status
    return 0
  fi

  # Direct AP mode via NetworkManager (best when sharing Ethernet).
  if ap_sta_is_running || ip link show dev "$AP_IFACE" >/dev/null 2>&1; then
    stop_ap_sta_privileged || true
  fi
  ensure_ufw_direct_if_needed "$wifi_if" || true

  nmcli connection add \
    type wifi \
    ifname "$wifi_if" \
    con-name "$CONN_NAME" \
    autoconnect no \
    ssid "$ssid" \
    802-11-wireless.mode ap \
    802-11-wireless.band bg \
    802-11-wireless-security.key-mgmt wpa-psk \
    ipv4.method shared \
    ipv6.method ignore >/dev/null

  # Set the WPA passphrase via nmcli interactive edit stdin so it never appears in argv.
  local edit_out=""
  if ! edit_out="$(printf 'set 802-11-wireless-security.psk %s\nsave\nquit\n' "$pass" \
      | nmcli connection edit "$CONN_NAME" 2>&1)" \
     || grep -q '^Error:' <<< "$edit_out"; then
    nmcli connection delete "$CONN_NAME" >/dev/null 2>&1 || true
    echo "Failed to configure hotspot passphrase in NetworkManager." >&2
    exit 1
  fi

  local up_err=""
  if ! up_err="$(nmcli connection up "$CONN_NAME" 2>&1)"; then
    nmcli connection delete "$CONN_NAME" >/dev/null 2>&1 || true
    printf '%s\n' "$up_err" >&2
    exit 1
  fi

  cmd_status
}

cmd_stop() {
  nmcli connection down "$CONN_NAME" >/dev/null 2>&1 || true
  nmcli connection delete "$CONN_NAME" >/dev/null 2>&1 || true

  if ap_sta_is_running || ip link show dev "$AP_IFACE" >/dev/null 2>&1 || [[ -e "$NM_UNMANAGED_CONF" ]]; then
    stop_ap_sta_privileged
  fi

  cmd_status
}

wifi_qr_escape() {
  local s="${1:-}"
  s="${s//\\/\\\\}"
  s="${s//;/\\;}"
  s="${s//,/\\,}"
  s="${s//:/\\:}"
  s="${s//\"/\\\"}"
  printf '%s' "$s"
}

cmd_qr() {
  local ssid="" pass=""
  IFS= read -r ssid || true
  IFS= read -r pass || true
  ssid="${ssid%$'\r'}"
  pass="${pass%$'\r'}"
  if ! command -v qrencode >/dev/null 2>&1 || [[ -z "$ssid" ]]; then
    exit 0
  fi
  local payload
  payload="WIFI:T:WPA;S:$(wifi_qr_escape "$ssid");P:$(wifi_qr_escape "$pass");;"
  # Pipe payload over stdin so the passphrase never appears in qrencode argv.
  printf '%s' "$payload" | qrencode -t ASCII -m 0 -l M 2>/dev/null | awk '{
    out = ""
    for (i = 1; i <= length($0); i += 2) {
      out = out (substr($0, i, 1) == "#" ? "1" : "0")
    }
    if (length(out) > 0) print out
  }'
}

cmd_save() {
  local mode="${1:-wifi-share}"
  local ssid="" pass=""
  IFS= read -r ssid || true
  IFS= read -r pass || true
  ssid="${ssid%$'\r'}"
  pass="${pass%$'\r'}"
  save_config "$mode" "$ssid" "$pass"
}

cmd_disconnect() {
  local mac="${1:-}"
  mac="${mac,,}"
  if ! validate_mac "$mac"; then
    echo "Invalid device MAC address." >&2
    exit 1
  fi

  local active ap_iface ap_ssid ap_ip ap_chan active_mode
  IFS='|' read -r active ap_iface ap_ssid ap_ip ap_chan active_mode <<< "$(active_ap_info)"
  if [[ "$active" != "true" || -z "$ap_iface" ]]; then
    echo "Hotspot is not active." >&2
    exit 1
  fi

  if [[ "$ap_iface" == "$AP_IFACE" ]] && command -v wpa_cli >/dev/null 2>&1 && [[ -S "$RUN_DIR/wpa_ctrl/$AP_IFACE" ]]; then
    # Add to session deny ACL so phones do not immediately auto-reconnect,
    # then deauthenticate and disassociate the station immediately.
    wpa_cli -p "$RUN_DIR/wpa_ctrl" -i "$AP_IFACE" deny_acl ADD_MAC "$mac" >/dev/null 2>&1 || true
    wpa_cli -p "$RUN_DIR/wpa_ctrl" -i "$AP_IFACE" deauthenticate "$mac" >/dev/null 2>&1 || true
    wpa_cli -p "$RUN_DIR/wpa_ctrl" -i "$AP_IFACE" disassociate "$mac" >/dev/null 2>&1 || true
  else
    validate_iface_name "$ap_iface" || { echo "Invalid AP interface." >&2; exit 1; }
    pkexec iw dev "$ap_iface" station del "$mac"
  fi

  sleep 0.25
  cmd_status
}

cmd_unblock() {
  local mac="${1:-}"
  mac="${mac,,}"
  if ! validate_mac "$mac"; then
    echo "Invalid device MAC address." >&2
    exit 1
  fi

  if command -v wpa_cli >/dev/null 2>&1 && [[ -S "$RUN_DIR/wpa_ctrl/$AP_IFACE" ]]; then
    wpa_cli -p "$RUN_DIR/wpa_ctrl" -i "$AP_IFACE" deny_acl DEL_MAC "$mac" >/dev/null 2>&1 || true
  fi

  cmd_status
}

case "${1:-status}" in
  status)      cmd_status ;;
  start)       shift; cmd_start "$@" ;;
  stop)        cmd_stop ;;
  disconnect)  shift; cmd_disconnect "$@" ;;
  unblock)     shift; cmd_unblock "$@" ;;
  save)        shift; cmd_save "$@" ;;
  qr)          cmd_qr ;;
  _root-start) shift; cmd_root_start "$@" ;;
  *)           echo "Usage: hotspot-ctl.sh {status|start|stop|disconnect|unblock|save|qr}" >&2; exit 2 ;;
esac
