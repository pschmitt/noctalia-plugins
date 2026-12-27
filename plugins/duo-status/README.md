# Duo Status

`pschmitt/duo-status` is an iPhone Duo-inspired status widget and popup panel for Noctalia.
It combines the battery gauge, connectivity type, and signal strength into a single circular visual badge in the bar, and opens an integrated power & network management panel when clicked.

| Bar | Panel |
| --- | --- |
| ![Circular Duo status indicator with battery arc, Wi-Fi icon and signal dots.](./screenshots/bar.png) | ![Combined status panel with battery level, power profiles and network details.](./screenshots/panel.png) |

## Features

- **Circular Duo Indicator**:
  - **Outer Arc**: Sweeps 270° around the top and sides, displaying battery percentage with theme-aware color-coded states (normal, charging green with lightning bolt, Low Power yellow, critical red).
  - **Center Glyph**: Displays the current network type (Wi-Fi, Ethernet, or Disconnected).
  - **Bottom Signal Dots**: 4 curved dots filling the lower gap of the circle, showing wireless link quality (0 to 4 dots).
- **Zero-Overhead Vector Rendering**:
  - Dynamically rendered as a theme-aware SVG on state or palette changes and served via `ui.image`, ensuring pixel-perfect sharpness at any display scale.
- **Combined Control Panel**:
  - **Power Section**: Circular battery ring, percentage, charging rate in Watts, estimated time remaining, and segmented power-profile switcher (`Saver`, `Balanced`, `Turbo`).
  - **Network Section**: Current SSID, IP address, device, signal percentage, Wi-Fi radio toggle, rescan button, nearby available networks with inline password prompt and right-click context menu (Connect, Disconnect, Forget, Copy IP), and a shortcut to Noctalia's Control Center Network view.

## Requirements

- Linux with `/sys/class/power_supply/` and `/proc/net/wireless`.
- NetworkManager (`nmcli`) and `ip` for Wi-Fi management, IP detection, and network enumeration.
- `busctl` and `powerprofilesctl` for power profile switching.
