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
- `polkit` (`pkexec`) — prompted once when creating/removing the virtual `ap0` interface or adding UFW DHCP/DNS/routing rules.

## Installation

```bash
omarchy plugin add https://github.com/jliam2003-create/omarchy-hotspot --enable
omarchy bar put io.github.jliam2003-create.hotspot --section right
```

## Usage

- **Left-click** the bar icon (`󰯡` / `󰀂`) to open the hotspot card (configure SSID/password, switch mode, view password/QR code, and see connected users).
- **Right-click** the bar icon to quickly start or stop the hotspot.
- Credentials are saved with `0600` permissions in `~/.config/omarchy/hotspot.json`.

> **Note for Intel (`iwlwifi`) adapters:** Simultaneous Wi-Fi + Hotspot (`AP+STA`) requires matching the upstream Wi-Fi channel and typically works on **2.4 GHz** networks (channels 1–11), as Intel firmware restricts AP beacons on 5 GHz.

## Removal

```bash
omarchy bar remove io.github.jliam2003-create.hotspot
omarchy plugin remove io.github.jliam2003-create.hotspot
rm -f ~/.config/omarchy/hotspot.json
```

## License

MIT — see [LICENSE](LICENSE).
