#!/usr/bin/env python3
"""Prepare an isolated demo environment (mock binaries, sysfs, configs, staged plugins)
for automated headless Noctalia plugin screenshots.
"""

from __future__ import annotations

import argparse
import datetime
import json
import os
import shutil
import stat
import subprocess
import sys
from pathlib import Path


INDIGO_DARK = {
    "mPrimary": "#B6C4FF",
    "mOnPrimary": "#11131A",
    "mSecondary": "#8FA8FF",
    "mOnSecondary": "#11131A",
    "mTertiary": "#C9B6FF",
    "mOnTertiary": "#11131A",
    "mError": "#FF6B81",
    "mOnError": "#11131A",
    "mSurface": "#11131A",
    "mOnSurface": "#E8E8F0",
    "mSurfaceVariant": "#1E1F27",
    "mOnSurfaceVariant": "#9A9AAE",
    "mOutline": "#33333F",
    "mShadow": "#000000",
    "mHover": "#262733",
    "mOnHover": "#E8E8F0",
    "terminal": {
        "background": "#11131A",
        "foreground": "#E8E8F0",
        "cursor": "#B6C4FF",
        "cursorText": "#11131A",
        "selectionBg": "#262733",
        "selectionFg": "#E8E8F0",
        "normal": {
            "black": "#11131A",
            "red": "#FF6B81",
            "green": "#8FA8FF",
            "yellow": "#C9B6FF",
            "blue": "#B6C4FF",
            "magenta": "#C9B6FF",
            "cyan": "#8FA8FF",
            "white": "#E8E8F0",
        },
        "bright": {
            "black": "#33333F",
            "red": "#FF6B81",
            "green": "#8FA8FF",
            "yellow": "#C9B6FF",
            "blue": "#B6C4FF",
            "magenta": "#C9B6FF",
            "cyan": "#8FA8FF",
            "white": "#FFFFFF",
        },
    },
}

INDIGO_PALETTE = {
    "dark": INDIGO_DARK,
    "light": INDIGO_DARK,
}


def write_exec(path: Path, content: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(content, encoding="utf-8")
    path.chmod(path.stat().st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)


def find_font_file() -> str:
    candidates = [
        shutil.which("fc-match"),
    ]
    if candidates[0]:
        for query in ("JetBrains Mono:style=Bold", "DejaVu Sans:style=Bold", "sans:style=Bold"):
            res = subprocess.run([candidates[0], "-f", "%{file}\n", query], capture_output=True, text=True)
            p = res.stdout.strip()
            if p and Path(p).is_file():
                return p
    return ""


def create_obs_preview_image(dst: Path) -> None:
    dst.parent.mkdir(parents=True, exist_ok=True)
    if shutil.which("magick"):
        subprocess.run(
            [
                "magick",
                "-size",
                "480x270",
                "gradient:#1c233b-#10131e",
                "-font",
                find_font_file(),
                "-fill",
                "#262b42",
                "-draw",
                "roundrectangle 24,24 456,246 14,14",
                "-fill",
                "#b6c4ff",
                "-pointsize",
                "22",
                "-gravity",
                "center",
                "-annotate",
                "+0-14",
                "Scene: Coding",
                "-fill",
                "#ff6b81",
                "-pointsize",
                "14",
                "-annotate",
                "+0+18",
                "REC  00:24:18  •  1080p60",
                str(dst),
            ],
            check=False,
        )


def build_sysfs(sysfs_root: Path) -> None:
    bat = sysfs_root / "sys/class/power_supply/BAT0"
    bat.mkdir(parents=True, exist_ok=True)
    files = {
        "capacity": "82\n",
        "status": "Charging\n",
        "type": "Battery\n",
        "charge_control_end_threshold": "95\n",
        "energy_full": "56400000\n",
        "energy_full_design": "60000000\n",
        "power_now": "14800000\n",
        "voltage_now": "12400000\n",
        "current_now": "1193548\n",
        "online": "1\n",
    }
    for k, v in files.items():
        (bat / k).write_text(v, encoding="utf-8")

    ac = sysfs_root / "sys/class/power_supply/AC"
    ac.mkdir(parents=True, exist_ok=True)
    (ac / "online").write_text("1\n", encoding="utf-8")
    (ac / "type").write_text("Mains\n", encoding="utf-8")

    hwmon = sysfs_root / "sys/class/hwmon/hwmon0"
    hwmon.mkdir(parents=True, exist_ok=True)
    for k, v in {
        "name": "thinkpad\n",
        "fan1_input": "2480\n",
        "fan1_min": "0\n",
        "fan1_max": "5200\n",
        "pwm1": "145\n",
        "pwm1_enable": "1\n",
        "temp1_input": "54000\n",
    }.items():
        (hwmon / k).write_text(v, encoding="utf-8")

    thermal = sysfs_root / "sys/class/thermal/thermal_zone0"
    thermal.mkdir(parents=True, exist_ok=True)
    (thermal / "type").write_text("x86_pkg_temp\n", encoding="utf-8")
    (thermal / "temp").write_text("54000\n", encoding="utf-8")

    proc_net = sysfs_root / "proc/net"
    proc_net.mkdir(parents=True, exist_ok=True)
    (proc_net / "wireless").write_text(
        "Inter-| sta-|   Quality        |   Discarded packets               | Missed | WE\n"
        " face | tus | link level noise |  nwid  crypt   frag  retry   misc | beacon | 22\n"
        "wlan0: 0000   64.  -46.  -256        0      0      0      0      0        0\n",
        encoding="utf-8",
    )
    (sysfs_root / "proc/loadavg").write_text("0.72 1.18 1.34 2/412 12345\n", encoding="utf-8")


def build_timew_export() -> tuple[list[dict], list[dict]]:
    now = datetime.datetime.now(datetime.timezone.utc).replace(second=0, microsecond=0)
    fmt = "%Y%m%dT%H%M%SZ"

    def iso(dt: datetime.datetime) -> str:
        return dt.strftime(fmt)

    # Active interval started 3h 42m ago + two completed intervals earlier today
    active_start = now - datetime.timedelta(hours=3, minutes=42)
    i2_end = active_start - datetime.timedelta(minutes=35)
    i2_start = i2_end - datetime.timedelta(hours=1, minutes=20)
    i1_end = i2_start - datetime.timedelta(minutes=15)
    i1_start = i1_end - datetime.timedelta(hours=1, minutes=45)

    today_intervals = [
        {"id": 3, "start": iso(i1_start), "end": iso(i1_end), "tags": ["noctalia", "review"]},
        {"id": 2, "start": iso(i2_start), "end": iso(i2_end), "tags": ["infra", "nixos"]},
        {"id": 1, "start": iso(active_start), "tags": ["noctalia", "plugins"]},
    ]

    all_intervals = []
    # Add 10 prior days of realistic work intervals
    durations_h = [7.5, 6.8, 8.2, 7.1, 5.4, 0.0, 0.0, 7.9, 6.4, 7.6, 8.4, 6.2]
    next_id = 4
    for offset, dur in enumerate(durations_h, start=1):
        if dur <= 0:
            continue
        day_base = (now - datetime.timedelta(days=offset)).replace(hour=8, minute=30)
        end_dt = day_base + datetime.timedelta(hours=dur)
        all_intervals.append(
            {
                "id": next_id,
                "start": iso(day_base),
                "end": iso(end_dt),
                "tags": ["work", "engineering"],
            }
        )
        next_id += 1

    all_intervals.extend(today_intervals)
    return today_intervals, all_intervals


def build_mock_bin(mock_bin: Path, obs_preview: Path) -> None:
    today_iv, all_iv = build_timew_export()
    today_json = json.dumps(today_iv)
    all_json = json.dumps(all_iv)

    # timew mock
    write_exec(
        mock_bin / "timew",
        f"""#!/usr/bin/env bash
args="$*"
case "$args" in
  *"export :day"*)
    printf '%s\\n' '{today_json}'
    ;;
  *"export"*)
    printf '%s\\n' '{all_json}'
    ;;
  *"summary :week"*)
    printf '29:15:00\\n'
    ;;
  *"summary :month"*)
    printf '124:40:00\\n'
    ;;
  *"summary :year"*)
    printf '1412:20:00\\n'
    ;;
  *)
    printf 'Tracking noctalia plugins\\n'
    ;;
esac
""",
    )

    # obs-cli mock
    write_exec(
        mock_bin / "obs-cli",
        f"""#!/usr/bin/env bash
args="$*"
case "$args" in
  *"scene current"*)
    printf 'Coding\\n'
    ;;
  *"scene list"*)
    printf '[{{"sceneIndex":0,"sceneName":"Coding"}},{{"sceneIndex":1,"sceneName":"Camera"}},{{"sceneIndex":2,"sceneName":"Browser"}},{{"sceneIndex":3,"sceneName":"BRB"}}]\\n'
    ;;
  *"record status"*|*"filter status"*)
    exit 0
    ;;
  *"stream status"*|*"virtualcam status"*)
    exit 1
    ;;
  *"is-muted"*)
    printf 'disabled\\n'
    ;;
  *"source screenshot"*)
    # Copy the synthetic preview to the path given with -o
    while [[ $# -gt 0 ]]
    do
      if [[ "$1" == "-o" ]]
      then
        cp -f "{obs_preview}" "$2"
        break
      fi
      shift
    done
    ;;
  *)
    printf 'OK\\n'
    ;;
esac
""",
    )

    # lan-mouse mock (`cli input-state [--watch]` prints one JSON line)
    def lan_mouse_state(incoming: list[str]) -> str:
        return json.dumps(
            {
                "capture_enabled": True,
                "emulation_enabled": True,
                "incoming": incoming,
                "outgoing": None,
                "peers": [
                    {"id": 1, "hostname": "workstation", "position": "right", "active": True, "connected": True},
                    {"id": 2, "hostname": "laptop", "position": "left", "active": True, "connected": True},
                    {"id": 3, "hostname": "tablet", "position": "bottom", "active": False, "connected": False},
                ],
            }
        )

    write_exec(
        mock_bin / "lan-mouse",
        f"""#!/usr/bin/env bash
case "$*" in
  "cli input-state"*)
    # The return button only shows while another computer sends input here
    if [[ -e "{mock_bin}/lan-mouse-incoming" ]]
    then
      printf '%s\\n' '{lan_mouse_state(["workstation"])}'
    else
      printf '%s\\n' '{lan_mouse_state([])}'
    fi
    if [[ "$*" == *--watch* ]]
    then
      sleep 3600
    fi
    ;;
esac
""",
    )

    # systemctl mock
    write_exec(
        mock_bin / "systemctl",
        """#!/usr/bin/env bash
args="$*"
case "$args" in
  *"is-active"*"lan-mouse"*)
    exit 0
    ;;
  *"is-active"*"caffeine"*)
    exit 3
    ;;
  *)
    exit 0
    ;;
esac
""",
    )

    # systemd-inhibit / systemd-run / udevadm / pkexec / ryzenadj-tdp / powerprofilesctl
    write_exec(
        mock_bin / "systemd-inhibit",
        "#!/usr/bin/env bash\nexit 0\n",
    )
    write_exec(mock_bin / "systemd-run", "#!/usr/bin/env bash\nexit 0\n")
    write_exec(
        mock_bin / "pkexec",
        """#!/usr/bin/env bash
exec "$@"
""",
    )
    write_exec(
        mock_bin / "ryzenadj-tdp",
        """#!/usr/bin/env bash
printf '|        Name         |   Value   |\\n| STAPM LIMIT         |    15.000 |\\n'
""",
    )
    write_exec(
        mock_bin / "powerprofilesctl",
        """#!/usr/bin/env bash
case "${1:-get}" in
  get)
    printf 'balanced\\n'
    ;;
  list)
    printf '  performance:\\n* balanced:\\n  power-saver:\\n'
    ;;
  *)
    exit 0
    ;;
esac
""",
    )

    # busctl mock (handles UPower + PowerProfiles)
    write_exec(
        mock_bin / "busctl",
        """#!/usr/bin/env bash
args="$*"
case "$args" in
  *"wait"*)
    sleep 3600
    ;;
  *"ActiveProfile"*)
    printf 's "balanced"\\n'
    ;;
  *"OnBattery"*)
    printf 'b false\\n'
    ;;
  *"ChargeThresholdEnabled"*)
    printf 'b true\\n'
    ;;
  *"ChargeEndThreshold"*)
    printf 'u 95\\n'
    ;;
  *"Percentage"*)
    printf 'd 82\\n'
    ;;
  *"State"*)
    printf 'u 1\\n'
    ;;
  *"Capacity"*)
    printf 'd 94\\n'
    ;;
  *"Online"*)
    printf 'b true\\n'
    ;;
  *"EnergyRate"*)
    printf 'd 14.8\\n'
    ;;
  *"TimeToFull"*)
    printf 'x 2280\\n'
    ;;
  *"TimeToEmpty"*)
    printf 'x 0\\n'
    ;;
  *)
    printf 's ""\\n'
    ;;
esac
""",
    )

    # upower mock (includes demo mouse & keyboard peripherals!)
    write_exec(
        mock_bin / "upower",
        """#!/usr/bin/env bash
if [[ "${1:-}" == "-e" ]]; then
  printf '/org/freedesktop/UPower/devices/battery_BAT0\\n'
  printf '/org/freedesktop/UPower/devices/mouse_demo_1\\n'
  printf '/org/freedesktop/UPower/devices/keyboard_demo_2\\n'
  exit 0
fi
if [[ "${1:-}" == "-i" ]]; then
  case "${2:-}" in
    *mouse_demo_1*)
      cat <<'EOF'
  native-path:          hidpp_battery_0
  model:                MX Master 3S
  serial:               demo-mouse
  mouse
    present:            yes
    state:              discharging
    percentage:         74%
EOF
      ;;
    *keyboard_demo_2*)
      cat <<'EOF'
  native-path:          hidpp_battery_1
  model:                Keychron Q1 Pro
  serial:               demo-kbd
  keyboard
    present:            yes
    state:              discharging
    percentage:         91%
EOF
      ;;
    *)
      cat <<'EOF'
  battery
    present:            yes
    state:              charging
    percentage:         82%
    capacity:           94%
EOF
      ;;
  esac
fi
""",
    )

    # nmcli & ip mock (sanitized Wi-Fi networks!)
    write_exec(
        mock_bin / "nmcli",
        """#!/usr/bin/env bash
args="$*"
case "$args" in
  *"-f TYPE,STATE,DEVICE,CONNECTION dev"*)
    printf 'wifi:connected:wlan0:Studio-5G\\n'
    printf 'ethernet:unavailable:eth0:\\n'
    ;;
  *"-f IN-USE,SSID,SIGNAL,SECURITY,CHAN,FREQ dev wifi"*)
    printf '*:Studio-5G:92:WPA2:36:5180 MHz\\n'
    printf ' :Cafe-WiFi:78:WPA2:11:2462 MHz\\n'
    printf ' :Office-Guest:64:WPA2:1:2412 MHz\\n'
    printf ' :Library-Free:51::6:2437 MHz\\n'
    ;;
  *"-f NAME connection show"*)
    printf 'Studio-5G\\nCafe-WiFi\\n'
    ;;
  *"radio wifi"*)
    printf 'enabled\\n'
    ;;
  *)
    exit 0
    ;;
esac
""",
    )
    write_exec(
        mock_bin / "ip",
        """#!/usr/bin/env bash
printf 'wlan0            UP             192.0.2.42/24\\n'
""",
    )

    # pw-cli / pw-link / pactl / noctalia-mic-meter mocks (screencast + mic-state)
    write_exec(
        mock_bin / "pw-cli",
        """#!/usr/bin/env bash
args="$*"
case "$args" in
  *"ls Node"*)
    cat <<'EOF'
	id 42, type PipeWire:Interface:Node/3
		node.name = "xdg-desktop-portal-hyprland"
		media.class = "Video/Source"
		application.name = "xdg-desktop-portal-hyprland"
	id 43, type PipeWire:Interface:Node/3
		node.name = "Firefox"
		media.class = "Stream/Input/Video"
		application.name = "Firefox"
		application.process.id = "4242"
	id 51, type PipeWire:Interface:Node/3
		node.name = "rnnoise_source"
		media.class = "Audio/Source"
		node.description = "Voice (RNNoise)"
	id 52, type PipeWire:Interface:Node/3
		node.name = "alsa_input.usb-podcast-mic"
		media.class = "Audio/Source"
		node.description = "USB Podcast Mic"
	id 53, type PipeWire:Interface:Node/3
		node.name = "alsa_input.headset-mic"
		media.class = "Audio/Source"
		node.description = "Headset Mic"
EOF
    ;;
  *"ls Link"*)
    cat <<'EOF'
	id 99, type PipeWire:Interface:Link/3
		link.output.node = "42"
		link.input.node = "43"
EOF
    ;;
esac
""",
    )

    write_exec(
        mock_bin / "pw-link",
        """#!/usr/bin/env bash
cat <<'EOF'
capture.rnnoise_source:input_FL
  |<- alsa_input.usb-podcast-mic:capture_FL
capture.rnnoise_source:input_FR
  |<- alsa_input.usb-podcast-mic:capture_FR
EOF
""",
    )

    pactl_sources = json.dumps(
        [
            {
                "index": 51,
                "name": "rnnoise_source",
                "description": "Voice (RNNoise)",
                "mute": False,
                "volume": {"front-left": {"value_percent": "84%"}, "front-right": {"value_percent": "84%"}},
                "properties": {"media.class": "Audio/Source"},
            },
            {
                "index": 52,
                "name": "alsa_input.usb-podcast-mic",
                "description": "USB Podcast Mic",
                "mute": False,
                "volume": {"front-left": {"value_percent": "88%"}},
                "properties": {"media.class": "Audio/Source", "device.api": "alsa"},
            },
            {
                "index": 53,
                "name": "alsa_input.headset-mic",
                "description": "Headset Mic",
                "mute": False,
                "volume": {"front-left": {"value_percent": "75%"}},
                "properties": {"media.class": "Audio/Source", "device.api": "alsa"},
            },
            {
                "index": 54,
                "name": "alsa_input.builtin-mic",
                "description": "Built-in Array Mic",
                "mute": False,
                "volume": {"front-left": {"value_percent": "60%"}},
                "properties": {"media.class": "Audio/Source", "device.api": "alsa"},
            },
        ]
    )
    write_exec(
        mock_bin / "pactl",
        f"""#!/usr/bin/env bash
args="$*"
case "$args" in
  *"subscribe"*)
    sleep 3600
    ;;
  *"list sources"*)
    printf '%s\\n' '{pactl_sources}'
    ;;
  *"get-default-source"*)
    printf 'rnnoise_source\\n'
    ;;
  *)
    exit 0
    ;;
esac
""",
    )

    write_exec(
        mock_bin / "noctalia-mic-meter",
        """#!/usr/bin/env bash
while true; do
  printf '0.620000\\n'
  sleep 0.12
  printf '0.540000\\n'
  sleep 0.12
  printf '0.680000\\n'
  sleep 0.12
done
""",
    )

    # hyprctl mock (for screencast window lookup & mickey cursorpos)
    hypr_clients = json.dumps(
        [
            {
                "address": "0x1234",
                "pid": 4242,
                "class": "firefox",
                "title": "Meet — Design Review",
                "workspace": {"id": 2, "name": "2"},
            }
        ]
    )
    write_exec(
        mock_bin / "hyprctl",
        f"""#!/usr/bin/env bash
args="$*"
case "$args" in
  *"cursorpos"*)
    printf '{{"x": 960, "y": 540}}\\n'
    ;;
  *"clients"*)
    printf '%s\\n' '{hypr_clients}'
    ;;
  *)
    printf 'ok\\n'
    ;;
esac
""",
    )

    write_exec(mock_bin / "mickey", "#!/usr/bin/env bash\nexit 0\n")
    write_exec(
        mock_bin / "touch-keyboard",
        """#!/usr/bin/env bash
printf 'disabled\\n'
""",
    )


def stage_plugins(repo_root: Path, staged_dir: Path, mock_bin: Path) -> None:
    if staged_dir.exists():
        shutil.rmtree(staged_dir)
    staged_dir.mkdir(parents=True, exist_ok=True)

    font_path = find_font_file()
    replacements = {
        "@busctl@": str(mock_bin / "busctl"),
        "@upower@": str(mock_bin / "upower"),
        "@systemctl@": str(mock_bin / "systemctl"),
        "@systemd_inhibit@": str(mock_bin / "systemd-inhibit"),
        "@systemd_run@": str(mock_bin / "systemd-run"),
        "@systemd-run@": str(mock_bin / "systemd-run"),
        "@powerprofilesctl@": str(mock_bin / "powerprofilesctl"),
        "@pkexec@": str(mock_bin / "pkexec"),
        "@ryzenadj_tdp@": str(mock_bin / "ryzenadj-tdp"),
        "@hyprctl@": str(mock_bin / "hyprctl"),
        "@mickey@": str(mock_bin / "mickey"),
        "@touch_keyboard@": str(mock_bin / "touch-keyboard"),
        "@noctalia_mic_meter@": str(mock_bin / "noctalia-mic-meter"),
        "@mic_meter@": str(mock_bin / "noctalia-mic-meter"),
        "@pw_cli@": str(mock_bin / "pw-cli"),
        "@pw-cli@": str(mock_bin / "pw-cli"),
        "@pw_link@": str(mock_bin / "pw-link"),
        "@pactl@": str(mock_bin / "pactl"),
        "@nmcli@": str(mock_bin / "nmcli"),
        "@ip@": str(mock_bin / "ip"),
        "@magick@": shutil.which("magick") or "magick",
        "@rsvgConvert@": shutil.which("rsvg-convert") or "rsvg-convert",
        "@find@": shutil.which("find") or "find",
        "@sed@": shutil.which("sed") or "sed",
        "@sleep@": shutil.which("sleep") or "sleep",
        "@nproc@": shutil.which("nproc") or "nproc",
        "@stdbuf@": shutil.which("stdbuf") or "stdbuf",
        "@socat@": shutil.which("socat") or "socat",
        "@font@": font_path,
        "@cacheKey@": "demo",
    }

    for plugin_dir in sorted((repo_root / "plugins").iterdir()):
        if not (plugin_dir / "plugin.toml").is_file():
            continue
        dst = staged_dir / plugin_dir.name
        shutil.copytree(
            plugin_dir,
            dst,
            ignore=shutil.ignore_patterns("screenshots", "__pycache__", "*.pyc"),
        )
        # The Nix packages rasterize these at build time (Noctalia's own SVG
        # loader drops gradients and masks).
        if plugin_dir.name == "syncthing":
            for svg in (dst / "assets").glob("status-*.svg"):
                subprocess.run(
                    ["rsvg-convert", "-w", "256", "-h", "256", "-o", str(svg.with_suffix(".png")), str(svg)],
                    check=True,
                )
        if plugin_dir.name == "mic-state":
            shutil.copy2(mock_bin / "noctalia-mic-meter", dst / "noctalia-mic-meter")
        for luau in dst.rglob("*.luau"):
            text = luau.read_text(encoding="utf-8")
            changed = False
            for k, v in replacements.items():
                if k in text:
                    text = text.replace(k, v)
                    changed = True
            if changed:
                luau.write_text(text, encoding="utf-8")


def write_demo_configs(
    work_dir: Path,
    staged_plugins: Path,
    ha_port: int,
    syncthing_port: int,
    bar_widgets: list[str],
    enable_desktop_widgets: bool,
    bar_transparent: bool,
) -> Path:
    cfg_dir = work_dir / "config/noctalia"
    cfg_dir.mkdir(parents=True, exist_ok=True)

    # Custom Indigo palette
    palettes_dir = cfg_dir / "palettes"
    palettes_dir.mkdir(parents=True, exist_ok=True)
    (palettes_dir / "Indigo.json").write_text(json.dumps(INDIGO_PALETTE, indent=2) + "\n", encoding="utf-8")

    # HA credentials + demo ha.yaml
    ha_server_file = work_dir / "ha-server.txt"
    ha_token_file = work_dir / "ha-token.txt"
    ha_server_file.write_text(f"http://127.0.0.1:{ha_port}\n", encoding="utf-8")
    ha_token_file.write_text("demo-ha-token\n", encoding="utf-8")

    (cfg_dir / "ha.yaml").write_text(
        """bar:
  - entity_id: light.office_desk
    widget: icon
  - entity_id: sensor.office_temperature
    label: Office
  - entity_id: sensor.washer_status
    widget: progress
    state_template: "{{ state_attr('sensor.washer_status', 'remaining') }}"
    total_entity_id: sensor.washer_total
    state_format: short_duration
    details: [sensor.washer_temperature, sensor.washer_energy]

sections:
  - id: office
    title: Office
    entities:
      - entity_id: light.office_desk
      - entity_id: fan.office_fan
      - entity_id: cover.office_blinds
      - entity_id: sensor.office_temperature
  - id: home
    title: Home
    entities:
      - entity_id: light.living_room
      - entity_id: climate.living_room
      - entity_id: switch.espresso_machine
      - entity_id: lock.front_door
      - entity_id: camera.front_door
      - entity_id: sensor.home_power

attention:
  - entity_id: lock.front_door
    state: unlocked
    message: Front door is unlocked
""",
        encoding="utf-8",
    )

    # OBS custom buttons demo YAML (default location: $XDG_CONFIG_HOME/noctalia/obs-studio.yaml)
    obs_buttons = cfg_dir / "obs-studio.yaml"
    obs_buttons.write_text(
        """buttons:
  - label: Mic Mute
    icon: microphone
    command: ["obs-cli", "input", "mute", "toggle"]
  - label: Replay
    icon: history
    command: ["obs-cli", "replaybuffer", "save"]
""",
        encoding="utf-8",
    )

    # Feierabend demo state file (12 minutes remaining)
    feierabend_state = work_dir / "feierabend.state"
    feierabend_event = work_dir / "feierabend.event"
    feierabend_state.write_text("42\n", encoding="utf-8")
    feierabend_event.write_text("", encoding="utf-8")

    # Syncthing demo config.xml
    st_cfg_dir = work_dir / "config/syncthing"
    st_cfg_dir.mkdir(parents=True, exist_ok=True)
    (st_cfg_dir / "config.xml").write_text(
        f"""<configuration version="37">
  <gui enabled="true">
    <address>127.0.0.1:{syncthing_port}</address>
    <apikey>demo-syncthing-key</apikey>
  </gui>
</configuration>
""",
        encoding="utf-8",
    )

    # All enabled plugins
    plugin_ids = [
        "pschmitt/battery-icon",
        "pschmitt/duo-status",
        "pschmitt/fan-control",
        "pschmitt/feierabend",
        "pschmitt/ha",
        "pschmitt/ha-ai-usage",
        "pschmitt/lan-mouse",
        "pschmitt/mic-state",
        "pschmitt/mickey",
        "pschmitt/obs-studio",
        "pschmitt/screencast",
        "pschmitt/syncthing",
        "pschmitt/timewarrior",
        "pschmitt/touch-keyboard",
    ]
    enabled_toml = ", ".join(f'"{pid}"' for pid in plugin_ids)

    widget_defs = {
        "battery-icon": 'type = "pschmitt/battery-icon:bar"',
        "duo-status": 'type = "pschmitt/duo-status:bar"',
        "fan-control": 'type = "pschmitt/fan-control:widget"',
        "feierabend": 'type = "pschmitt/feierabend:bar"',
        "ha": 'type = "pschmitt/ha:bar"',
        "ha-ai-usage": 'type = "pschmitt/ha-ai-usage:bar"',
        "lan-mouse": 'type = "pschmitt/lan-mouse:bar"',
        "mic-state": 'type = "pschmitt/mic-state:bar"',
        "obs-studio": 'type = "pschmitt/obs-studio:bar"',
        "screencast": 'type = "pschmitt/screencast:bar"',
        "syncthing": 'type = "pschmitt/syncthing:bar"',
        "timewarrior": 'type = "pschmitt/timewarrior:bar"',
        "touch-keyboard": 'type = "pschmitt/touch-keyboard:bar"',
    }

    bar_members = ", ".join(f'"{w}"' for w in bar_widgets)
    bar_opacity = "0.0" if bar_transparent else "1.0"
    desktop_section = ""
    if enable_desktop_widgets:
        desktop_section = """
[desktop_widgets]
enabled = true
widget_order = ["feierabend_demo", "mickey_demo", "lan_mouse_demo", "syncthing_demo"]

[desktop_widgets.widget.feierabend_demo]
type = "pschmitt/feierabend:lockscreen"
output = "HEADLESS-1"
cx = 200.0
cy = 150.0

[desktop_widgets.widget.mickey_demo]
type = "pschmitt/mickey:lockscreen"
output = "HEADLESS-1"
cx = 600.0
cy = 150.0

[desktop_widgets.widget.lan_mouse_demo]
type = "pschmitt/lan-mouse:lockscreen"
output = "HEADLESS-1"
cx = 200.0
cy = 400.0

[desktop_widgets.widget.syncthing_demo]
type = "pschmitt/syncthing:desktop"
output = "HEADLESS-1"
cx = 600.0
cy = 400.0
"""

    widget_blocks = "\n".join(
        f"[widget.{name}]\n{defn}\n"
        for name, defn in widget_defs.items()
    )

    config_toml = f"""[accessibility]
ui_scale = 1.0
font_scale = 1.0

[shell]
corner_radius_scale = 1.0
font_family = "JetBrains Mono"
telemetry_enabled = false
polkit_agent = false
setup_wizard_enabled = false
clipboard_enabled = false

[shell.animation]
enabled = false

[shell.panel]
transparency_mode = "solid"
borders = true
border_color = "outline_variant"
border_width = 1.0
shadow = false

[wallpaper]
enabled = false

[theme]
mode = "dark"
source = "custom"
custom_palette = "Indigo"

[theme.templates]
enable_builtin_templates = false
enable_community_templates = false

[notification]
enable_daemon = false

[system.monitor]
enabled = true

[plugins]
enabled = [{enabled_toml}]

[[plugins.source]]
name = "local-demo"
kind = "path"
location = "{staged_plugins}"
enabled = true

[bar.main]
position = "top"
thickness = 40
background_opacity = {bar_opacity}
compositor_blur = false
radius = 12
margin_ends = 40
margin_edge = 12
padding = 14
widget_spacing = 14
shadow = false
capsule = true
capsule_fill = "surface_container"
capsule_padding = 10
start = []
center = [{bar_members}]
end = []

{widget_blocks}
{desktop_section}

[plugin_settings."pschmitt/battery-icon"]
battery_device = "BAT0"
show_fan_controls = true
show_tdp_controls = true
animations_enabled = false
power_placement = "floating"
power_position = "center"

[plugin_settings."pschmitt/duo-status"]
battery_device = "BAT0"
animations_enabled = false
panel_placement = "floating"
panel_position = "center"

[plugin_settings."pschmitt/fan-control"]
hwmon_name = "thinkpad"
animations_enabled = false
panel_placement = "floating"
panel_position = "center"

[plugin_settings."pschmitt/feierabend"]
state_file = "{feierabend_state}"
event_file = "{feierabend_event}"
poll_interval = 1

[plugin_settings."pschmitt/ha"]
server_file = "{ha_server_file}"
token_file = "{ha_token_file}"
bar_display_mode = "single"
animations_enabled = false
panel_placement = "floating"
panel_position = "center"

[plugin_settings."pschmitt/ha-ai-usage"]
server_file = "{ha_server_file}"
token_file = "{ha_token_file}"
animations_enabled = false
panel_placement = "floating"
panel_position = "center"

[plugin_settings."pschmitt/lan-mouse"]
animations_enabled = false
panel_placement = "floating"
panel_position = "center"

[plugin_settings."pschmitt/mic-state"]
panel_placement = "floating"
panel_position = "center"

[plugin_settings."pschmitt/obs-studio"]
animations_enabled = false
panel_placement = "floating"
panel_position = "center"

[plugin_settings."pschmitt/screencast"]
animations_enabled = false
panel_placement = "floating"
panel_position = "center"

[plugin_settings."pschmitt/syncthing"]
url = "http://127.0.0.1:{syncthing_port}"
api_key = "demo-syncthing-key"
animations_enabled = false
panel_placement = "floating"
panel_position = "center"

[plugin_settings."pschmitt/timewarrior"]
animations_enabled = false
panel_placement = "floating"
panel_position = "center"
"""
    cfg_path = cfg_dir / "config.toml"
    cfg_path.write_text(config_toml, encoding="utf-8")
    return cfg_path


def main() -> int:
    parser = argparse.ArgumentParser(description="Stage demo environment for Noctalia screenshots")
    parser.add_argument("--repo-root", type=Path, required=True)
    parser.add_argument("--work-dir", type=Path, required=True)
    parser.add_argument("--ha-port", type=int, default=18123)
    parser.add_argument("--syncthing-port", type=int, default=18384)
    parser.add_argument("--bar-widgets", default="")
    parser.add_argument("--bar-transparent", action="store_true")
    parser.add_argument("--desktop-widgets", action="store_true")
    parser.add_argument("--config-only", action="store_true")
    args = parser.parse_args()

    mock_bin = args.work_dir / "mock-bin"
    sysfs_root = args.work_dir / "sysfs"
    staged_plugins = args.work_dir / "staged-plugins"
    obs_preview = args.work_dir / "obs-preview.jpg"

    if not args.config_only:
        create_obs_preview_image(obs_preview)
        build_sysfs(sysfs_root)
        build_mock_bin(mock_bin, obs_preview)
        stage_plugins(args.repo_root, staged_plugins, mock_bin)

    widgets = [w for w in args.bar_widgets.split(",") if w]
    write_demo_configs(
        args.work_dir,
        staged_plugins,
        args.ha_port,
        args.syncthing_port,
        widgets,
        args.desktop_widgets,
        args.bar_transparent,
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
