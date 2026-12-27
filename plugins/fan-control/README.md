# Fan Control

A fan monitor and manual speed control for **Noctalia v5**. The bar widget
shows the current fan RPM (or temperature) and turns a warning color when the
fan is at full speed or a manual level. Clicking it opens a panel with
Auto/Full/Manual segmented controls, per-fan manual speed sliders, live
temperature, and the 1/5/15-minute load averages — no root needed at runtime.

| Bar | Panel |
| --- | --- |
| ![Fan glyph and 2480 RPM in the bar.](./screenshots/bar.png) | ![Fan control panel showing 2480 RPM, a manual speed slider, temperature and load average.](./screenshots/panel.png) |

> Fork of [piero-93/thinkpad-fan](https://github.com/noctalia-dev/community-plugins/tree/main/thinkpad-fan),
> generalized past `thinkpad_acpi` to also drive any fan exposed through the
> standard Linux hwmon PWM ABI.

## Supported hardware

- **ThinkPads** using the `thinkpad_acpi` kernel module (`/proc/acpi/ibm/fan`).
- **Dell** laptops using `dell-smm-hwmon` (hwmon chip name `dell_smm`).
- **GPD** handhelds (Pocket, Win, etc.) using `gpdfan` (hwmon chip name
  `gpdfan`).
- Any other chip exposing the standard hwmon `pwmN`/`pwmN_enable`/`fanN_input`
  attributes, via the "Extra hwmon chip name" setting.

The service auto-detects which backend applies once per load: `thinkpad_acpi`
first (its 0–7 levels are a distinct, richer control than plain PWM), then a
scan of `/sys/class/hwmon/hwmon*/name` for a known or configured chip name.
Both backends are normalized to the same **auto / full / manual 0–100%**
shape, so the widget and panel don't need to know which is active — and a
hwmon chip with multiple `pwmN` channels (e.g. `dell_smm`'s `pwm1`+`pwm2`) is
driven and reported as one unit.

## Plugin

Manifest id `pschmitt/fan-control`. Three entries share one state snapshot (no
Lua memory is shared between them):

- `service` — headless: detects the backend, polls fan speed(s) and telemetry
  using `noctalia.readFileAsync` and `noctalia.systemStats()`, and performs
  writes.
- `widget` — the bar widget: fan glyph + `NNNN RPM`, tinted by status, with
  OSD feedback on scroll and mode cycle.
- `panel` — the control surface: spinning fan glyph, Auto/Full/Manual
  segmented selector, manual speed slider(s), temperature, load average, and
  plugin settings button. Toggle it from a keybind with:

  ```sh
  noctalia msg panel-toggle pschmitt/fan-control:panel
  ```

## Features

- **Live RPM** in the bar, with a tooltip showing speed, mode, and
  temperature (and fan count for multi-channel hwmon chips).
- **Status coloring** — the widget turns red at full speed and uses the
  accent color under manual control (or colors by temperature/RPM threshold).
- **Manual control** — Auto, Full (uncapped/no software limit), or a 0–100%
  slider. Entering Manual preserves the current hwmon PWM duty where it is
  observable; controllers that cannot report it start at 50%. On
  `thinkpad_acpi` the slider's 101 positions are mapped onto the hardware's 8
  discrete levels (0–7); dragging it always feels smooth, only the value
  committed on release is quantized.
- **Alternate power-profile mode** — for firmware or power-profile-controlled
  machines where PWM writes have no useful effect. It keeps the RPM and
  temperature readouts, replaces direct PWM controls with Power saver,
  Balanced, and Performance controls, and leaves the widget's non-panel
  actions disabled.
- **Temperature and load readout** via Noctalia's system monitor with
  configurable thermal-zone and `/proc/loadavg` fallbacks.

## Requirements

- One of: a ThinkPad exposing `/proc/acpi/ibm/fan` through `thinkpad_acpi`
  (loaded with `fan_control=1`, see Setup), or a machine exposing a supported
  hwmon PWM chip (`dell_smm`, `gpdfan`, or one named via the "Extra hwmon
  chip name" setting).
- Reads use `noctalia.readFileAsync` and `noctalia.systemStats()` with zero
  subprocess spawns. Writes use `/bin/sh` with positional parameters (no shell
  interpolation). Alternate mode additionally uses `busctl` /
  `powerprofilesctl`.
- The bundled setup script additionally uses `sudo`, `bash`, `dirname`,
  `getent`, `groupadd`, `usermod`, `chgrp`, `chmod`, `udevadm` — all part of
  coreutils, shadow-utils, and systemd/udev.

## Setup (required for manual control)

Manual fan control needs write access to the relevant sysfs/procfs files for
your user, handled once by the included script — it sets up **both** backends
unconditionally (whichever one doesn't apply to your machine is a harmless
no-op), plus `thinkpad_acpi fan_control=1` if that module is present:

```sh
cd ~/.local/share/noctalia/plugins/fan-control/scripts
sudo ./setup-fan-permissions.sh [extra-hwmon-chip-name ...]
```

Pass any additional hwmon chip name(s) you also set in the plugin's "Extra
hwmon chip name" setting, so the udev rule covers them too.

The script is idempotent, and it makes these changes to your system:

| Change | Detail |
|--------|--------|
| Creates a group | `fan_ctl`, and adds you to it with `usermod -aG` |
| Installs a udev rule (thinkpad) | `/etc/udev/rules.d/99-noctalia-fan-control-thinkpad.rules` — `chgrp fan_ctl` + `chmod 0664` on `/proc/acpi/ibm/fan` at every module bind |
| Installs a udev rule (hwmon) | `/etc/udev/rules.d/99-noctalia-fan-control-hwmon.rules` — `chgrp fan_ctl` + `chmod 0664` on every `pwm*` file of a matching hwmon device at every bind |
| Installs a modprobe option | `/etc/modprobe.d/99-noctalia-fan-control.conf` — `options thinkpad_acpi fan_control=1` |

Write access is granted to the `fan_ctl` group only — the files are **not**
made world-writable, so other local processes cannot drive your fan.

Then **log out and back in** so the group membership applies, and reboot (or
reload `thinkpad_acpi`) if the script had to enable `fan_control=1`. Without
this setup the RPM/temperature readout still works, but changing the mode or
speed will fail (the panel shows a notification).

> ⚠️ "Full" (uncapped/no software limit) or a low manual percentage can let
> the machine overheat under load. Use manual control with care; **Auto**
> returns control to firmware/EC.

### NixOS

`/etc/udev/rules.d` is generated from system config on NixOS, so the script
exits instead of writing to it. Add the equivalent declaratively — this is
safe to apply on every host regardless of which backend (if any) is actually
present there:

```nix
users.groups.fan_ctl = { };
users.users.<you>.extraGroups = [ "fan_ctl" ];
boot.extraModprobeConfig = ''
  options thinkpad_acpi fan_control=1
'';
services.udev.extraRules = ''
  ACTION=="add|bind", SUBSYSTEM=="platform", DRIVER=="thinkpad_acpi", RUN+="${pkgs.coreutils}/bin/chgrp fan_ctl /proc/acpi/ibm/fan", RUN+="${pkgs.coreutils}/bin/chmod 0664 /proc/acpi/ibm/fan"
  SUBSYSTEM=="hwmon", ATTR{name}=="dell_smm", RUN+="${pkgs.bash}/bin/sh -c 'for f in /sys/%p/pwm*; do ${pkgs.coreutils}/bin/chgrp fan_ctl \"$$f\"; ${pkgs.coreutils}/bin/chmod 0664 \"$$f\"; done'"
  SUBSYSTEM=="hwmon", ATTR{name}=="gpdfan", RUN+="${pkgs.bash}/bin/sh -c 'for f in /sys/%p/pwm*; do ${pkgs.coreutils}/bin/chgrp fan_ctl \"$$f\"; ${pkgs.coreutils}/bin/chmod 0664 \"$$f\"; done'"
'';
```

## Usage

Install the plugin from Noctalia's plugin manager, then add the **Fan
Control** widget from the bar's Add-widget picker.

**Contributors only** — to run it from a checkout instead, register that
checkout as a development source:

```sh
noctalia msg plugins source add dev path /path/to/noctalia-plugins/plugins
noctalia msg plugins enable pschmitt/fan-control
```

`.luau` edits hot-reload; `plugin.toml` changes apply on the next config reload.

## Settings

| Setting | Type | Default | Description |
|---------|------|---------|--------------|
| Bar display | select | `rpm` | What to show next to the icon: fan speed, temperature, or nothing |
| Show units in bar | bool | `true` | Show "RPM"/"°C" next to the number in the bar |
| Bar icon | select | `fan` | Fan or thermometer glyph for the bar widget |
| Alternate mode | bool | `false` | For power-profile-controlled hosts; replaces direct fan writes with power-profiles-daemon controls while retaining RPM/temperature reporting |
| Enable animations | bool | `true` | Rotate the panel header fan icon proportionally to RPM |
| Speed step (%) | int | `10` | Slider granularity, and the increase/decrease actions' step |
| Idle poll interval (s) | int | `10` | Background polling interval while the panel is closed (2.5 s while open) |
| Left/Right/Middle click, Scroll up/down | select | see below | Action for each input: open panel, cycle Auto→Full→Manual, increase/decrease speed, or nothing. Defaults: left=panel, right=cycle_mode, scroll up=increase, scroll down=decrease, middle=none |
| Colorize icon / Colorize text | bool | `true` | Whether the icon/text are tinted at all |
| Color by | select | `mode` | What decides the tint: Mode (Auto/Manual/Full), Temperature threshold, or Fan-speed threshold |
| Auto/Manual/Full color | color | theme default | Used when Color by = Mode |
| High load color | color | `error` | Used for load-average values exceeding the host CPU count |
| Low/Mid/High temperature threshold + color | int / color | `60`/`80` °C | Used when Color by = Temperature |
| Low/Mid/High fan-speed threshold + color | int / color | `2000`/`4000` RPM | Used when Color by = Fan speed |
| Thermal zone | string | `thermal_zone0` | sysfs thermal zone for the temperature |
| Extra hwmon chip name | string | (empty) | Additional `/sys/class/hwmon/hwmon*/name` to treat as a controllable fan, alongside the built-in `dell_smm`/`gpdfan` |

## What it does to your system

For review transparency (this plugin is trusted, unsandboxed Luau):

- **Reads** (every `poll_interval` while closed, 2.5 s while open): reads
  `/proc/acpi/ibm/fan` (thinkpad) or each detected hwmon channel's
  `pwmN`/`pwmN_enable`/`fanN_input` via `noctalia.readFileAsync`, plus
  temperature and load averages via `noctalia.systemStats()` (with async
  sysfs/procfs fallback). No subprocesses are spawned for reads.
- **Backend detection** runs once per load (or on settings change) via
  `noctalia.listDir` + `noctalia.readFileAsync`, comparing `hwmon_name`
  verbatim in Luau without invoking a shell.
- **Writes**, only when Alternate mode is disabled and you pick
  Auto/Full/Manual or drag the slider: writes `level <value>` to
  `/proc/acpi/ibm/fan` (thinkpad) or `2` (auto) / `1` (manual) to `pwmN_enable`
  and `0`–`255` to `pwmN` (hwmon) using argv `/bin/sh -c` with positional
  parameters — zero shell interpolation.
- **No network access**.
- The **setup script** is never invoked by the plugin; you run it yourself
  with `sudo`. Its system changes are listed in Setup above.

## License

GPL-3.0-only, inherited from the original `piero-93/thinkpad-fan`.
