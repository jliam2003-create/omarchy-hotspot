# Wi-Fi Hotspot (`io.github.jliam2003-create.hotspot`)

![Wi-Fi Hotspot preview](preview.jpg)

An Omarchy shell bar widget for creating and managing a Wi-Fi hotspot — including **simultaneous Wi-Fi + Hotspot (AP+STA)** over a single Wi-Fi adapter via a virtual `ap0` interface, plus direct AP mode.

## Features

- **Share Wi-Fi (AP+STA):** Keeps your laptop connected to Wi-Fi while broadcasting a hotspot on a virtual `ap0` interface on the same channel (when supported by your Wi-Fi adapter).
- **Direct AP mode:** Broadcasts directly on your Wi-Fi adapter (ideal when sharing an Ethernet connection).
- **Hotspot password & QR code:** Displays the active SSID and password (with show/hide toggle and one-click copy) alongside a scannable Wi-Fi QR code.
- **Connected users & kick/allow:** Shows the live connected user count in the bar (`󰀂 2`), lists connected devices (hostname from DHCP lease, IP address, MAC, and signal strength), and lets you disconnect any user in one click (blocking immediate auto-reconnect for the session, with an **Allow** button to let them back in).
- **Theme & language native:** Follows the Omarchy palette, corner rounding, motion settings, and translations live.
- **Event-driven:** Reacts to `nmcli monitor` events with zero idle polling.

## Dependencies

- `networkmanager` (`nmcli`, pre-installed on Omarchy)
- `dnsmasq` — **required** for NetworkManager hotspot DHCP & DNS:
  ```bash
  omarchy-pkg-add dnsmasq
  ```
- `iw` and `iproute2` (pre-installed on Omarchy)
- `qrencode` (optional, for the Wi-Fi QR code; pre-installed on Omarchy)
- `polkit` (`pkexec`) — invokes the root-owned, SHA-256 verified helper installed at `/usr/local/libexec/omarchy-hotspot-helper` for Share Wi-Fi (AP+STA), UFW rules, and Direct AP station disconnects.

## Installation

```bash
omarchy plugin add https://github.com/jliam2003-create/omarchy-hotspot --enable
omarchy bar put io.github.jliam2003-create.hotspot --section right
```

Install the narrowly scoped privileged helper once (required for **Share Wi-Fi (AP+STA)** mode and UFW rules):

```bash
sudo install -D -o root -g root -m 0755 \
  ~/.config/omarchy/plugins/io.github.jliam2003-create.hotspot/scripts/hotspot-root-helper.sh \
  /usr/local/libexec/omarchy-hotspot-helper
```

Before invoking `pkexec /usr/local/libexec/omarchy-hotspot-helper`, the widget verifies that the helper is a root-owned (`0:0`), non-symlink executable whose SHA-256 matches the bundled `scripts/hotspot-root-helper.sh`.

## Usage

- **Left-click** the bar icon (`󰯡` / `󰀂`) to open the hotspot card (configure SSID/password, switch mode, view password/QR code, and see connected users).
- **Right-click** the bar icon to quickly start or stop the hotspot.
- Credentials are saved with `0600` permissions in `~/.config/omarchy/hotspot.json`, passphrases are sent exclusively over `stdin` (never in process arguments), and the password display defaults to hidden.

> **Note for Intel (`iwlwifi`) adapters:** Simultaneous Wi-Fi + Hotspot (`AP+STA`) requires matching the upstream Wi-Fi channel and typically works on **2.4 GHz** networks (channels 1–11), as Intel firmware restricts AP beacons on 5 GHz.

## Removal

```bash
omarchy bar remove io.github.jliam2003-create.hotspot
omarchy plugin remove io.github.jliam2003-create.hotspot
sudo rm -f /usr/local/libexec/omarchy-hotspot-helper
rm -f ~/.config/omarchy/hotspot.json
```

## License

MIT — see [LICENSE](LICENSE).
