# Battery Icon

`pschmitt/battery-icon` is a compact, Android-inspired Noctalia bar widget.
It draws the charge percentage inside the battery silhouette, shows a charging
bolt, adapts to Battery Saver, flags a low-battery peripheral (mouse,
keyboard, headset, ...) with a small red dot on the icon, can play optional
plug/unplug sounds, and opens a compact power-control panel when clicked.

| Bar | Panel |
| --- | --- |
| ![Green battery pill showing 82% with a charging bolt.](./screenshots/bar.png) | ![Power control panel with battery health, time to full, charging threshold, peripheral battery levels, temperature, load average, TDP limit and a caffeine toggle.](./screenshots/panel.png) |

## Requirements

The Nix package bundles absolute paths for its command-line helpers:
ImageMagick, `powerprofilesctl`, `upower`, `busctl`, `systemctl`,
`systemd-inhibit`, `systemd-run`, `stdbuf`, and `find`.
It expects an UPower-compatible battery device (normally `BAT0`) and, for live
power state, the system D-Bus.

## Setup

Enable `pschmitt/battery-icon` in Noctalia and place
`pschmitt/battery-icon:bar` in a bar (or `pschmitt/battery-icon:lockscreen`
on the lockscreen). Its popup includes the system power-profile selector,
charge level/health/thresholds, other UPower peripheral battery levels, CPU
temperature and load average (via Noctalia's system monitor with sysfs/procfs
fallback), and a Caffeine toggle. Fan Auto/Full blast/Manual controls are shown
automatically on supported ThinkPad (`thinkpad_acpi`) and hwmon (`dell_smm`,
`gpdfan`) hardware; disable them with **Show fan controls** in
**Settings → Plugins → Battery Icon**.
An optional configurable TDP slider is available on supported AMD systems with
`ryzenadj`; enable it with **Show TDP control** and set its bounds with the TDP
minimum and maximum settings. Changing the limit authenticates through
PolicyKit.

The small gear in the popup's lower-right corner opens these plugin settings.
Use **Other devices icons** to choose device-type glyphs (for example, mouse
or touchpad) or battery glyphs that reflect each device's current charge state.

`full_at = 0` learns a sensible full-charge limit from the hardware. Enable
**Treat charge limit as full** to make the icon fill and color tiers reach full
at that limit; enable **Scale percentage to charge limit** separately if the
number inside the icon should be scaled too. Both are off by default. Set
`full_at` to an explicit percentage only when the automatic value does not
match a device's charge-preservation limit. Plug/unplug sounds also require
Noctalia's global `audio.enable_sounds` setting.
