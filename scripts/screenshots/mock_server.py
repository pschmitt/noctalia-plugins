#!/usr/bin/env python3
"""Self-contained mock HTTP and Unix-socket backend for Noctalia plugin screenshots.

Serves realistic, privacy-safe demo data for:
  - Home Assistant (`pschmitt/ha` and `pschmitt/ha-ai-usage`)
  - Syncthing (`pschmitt/syncthing`)
  - Mickey control socket (`pschmitt/mickey`)
"""

from __future__ import annotations

import argparse
import base64
import datetime
import functools
import hashlib
import json
import re
import os
import signal
import socket
import struct
import subprocess
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import parse_qs, unquote, urlparse


def utc_iso(delta_seconds: float) -> str:
    dt = datetime.datetime.now(datetime.timezone.utc) + datetime.timedelta(seconds=delta_seconds)
    return dt.strftime("%Y-%m-%dT%H:%M:%S+00:00")


def build_ha_ai_usage_response() -> dict:
    """Return rich multi-provider AI usage payload matching ha-ai-usage discoveryTemplate."""
    items = [
        # Claude Pro
        {
            "integration": "claude",
            "entity_id": "sensor.claude_usage_pro_session_usage",
            "state": "18",
            "name": "Claude Pro Session Usage",
            "icon": "",
            "reset_time": utc_iso(3 * 3600 + 24 * 60),
            "resets_at": "",
            "quota_reset_date_utc": "",
            "primary_reset_time": "",
            "secondary_reset_time": "",
            "pace": "",
            "reset_credits_available": "",
            "reset_credits_next_expiry": "",
        },
        {
            "integration": "claude",
            "entity_id": "sensor.claude_usage_pro_week_usage",
            "state": "42",
            "name": "Claude Pro Weekly Usage",
            "icon": "",
            "reset_time": utc_iso(4 * 86400 + 11 * 3600),
            "resets_at": "",
            "quota_reset_date_utc": "",
            "primary_reset_time": "",
            "secondary_reset_time": "",
            "pace": "-6%/day",
            "reset_credits_available": "",
            "reset_credits_next_expiry": "",
        },
        # Codex Plus
        {
            "integration": "codex",
            "entity_id": "sensor.codex_usage_plus_5h_used",
            "state": "31",
            "name": "Codex Plus 5h Used",
            "icon": "",
            "reset_time": "",
            "resets_at": utc_iso(2 * 3600 + 48 * 60),
            "quota_reset_date_utc": "",
            "primary_reset_time": utc_iso(2 * 3600 + 48 * 60),
            "secondary_reset_time": "",
            "pace": "",
            "reset_credits_available": "",
            "reset_credits_next_expiry": "",
        },
        {
            "integration": "codex",
            "entity_id": "sensor.codex_usage_plus_weekly_used",
            "state": "64",
            "name": "Codex Plus Weekly Used",
            "icon": "",
            "reset_time": "",
            "resets_at": utc_iso(2 * 86400 + 19 * 3600),
            "quota_reset_date_utc": "",
            "primary_reset_time": "",
            "secondary_reset_time": utc_iso(2 * 86400 + 19 * 3600),
            "pace": "+4%/day",
            "reset_credits_available": "2",
            "reset_credits_next_expiry": utc_iso(18 * 86400),
        },
        # GitHub Copilot
        {
            "integration": "copilot",
            "entity_id": "sensor.github_copilot_premium_requests_used",
            "state": "27",
            "name": "GitHub Copilot Premium Requests Used",
            "icon": "",
            "reset_time": "",
            "resets_at": "",
            "quota_reset_date_utc": utc_iso(12 * 86400 + 6 * 3600),
            "primary_reset_time": "",
            "secondary_reset_time": "",
            "pace": "-2%/day",
            "reset_credits_available": "",
            "reset_credits_next_expiry": "",
        },
        # Google Antigravity
        {
            "integration": "antigravity",
            "entity_id": "sensor.google_antigravity_gemini_session_usage",
            "state": "22",
            "name": "Antigravity Gemini Session Usage",
            "icon": "",
            "reset_time": utc_iso(4 * 3600 + 15 * 60),
            "resets_at": "",
            "quota_reset_date_utc": "",
            "primary_reset_time": "",
            "secondary_reset_time": "",
            "pace": "",
            "reset_credits_available": "",
            "reset_credits_next_expiry": "",
        },
        {
            "integration": "antigravity",
            "entity_id": "sensor.google_antigravity_gemini_weekly_usage",
            "state": "46",
            "name": "Antigravity Gemini Weekly Usage",
            "icon": "",
            "reset_time": utc_iso(5 * 86400 + 6 * 3600),
            "resets_at": "",
            "quota_reset_date_utc": "",
            "primary_reset_time": "",
            "secondary_reset_time": "",
            "pace": "",
            "reset_credits_available": "",
            "reset_credits_next_expiry": "",
        },
    ]
    return {
        "items": items,
        "live_entries": ["claude-1", "codex-1", "copilot-1", "antigravity-1"],
    }


def format_ha_status_tsv(tmpl: str) -> str:
    """Return 30-column TSV rows matching plugins/ha/service.luau parseStatusResponse."""
    now_ts = int(time.time())
    lines = []
    for eid, ent in HA_ENTITIES.items():
        if eid not in tmpl:
            continue
        attrs = ent["attributes"]
        state = ent["state"]
        unit = attrs.get("unit_of_measurement", "")
        display = attrs.get("remaining") or (f"{state} {unit}".strip() if unit else state)
        rgb = attrs.get("rgb_color") or ["", "", ""]
        modes = ",".join(attrs.get("supported_color_modes") or [])
        osc = ""
        if "oscillating" in attrs:
            osc = "true" if attrs["oscillating"] else "false"
        fields = [
            eid,
            str(state),
            str(attrs.get("friendly_name", eid)),
            str(display),
            str(attrs.get("brightness", "")),
            str(attrs.get("percentage", "")),
            str(attrs.get("current_position", "")),
            str(attrs.get("volume_level", "")),
            "false",
            str(attrs.get("media_title", "")),
            str(attrs.get("media_artist", "")),
            str(rgb[0]),
            str(rgb[1]),
            str(rgb[2]),
            str(now_ts - ent.get("age", 900)),
            osc,
            str(attrs.get("supported_features", "")),
            str(attrs.get("icon", "")),
            modes,
            str(attrs.get("color_temp_kelvin", "")),
            str(attrs.get("min_color_temp_kelvin", "")),
            str(attrs.get("max_color_temp_kelvin", "")),
            str(unit),
            str(attrs.get("temperature", "")),
            str(attrs.get("current_temperature", "")),
            str(attrs.get("min_temp", "")),
            str(attrs.get("max_temp", "")),
            str(attrs.get("target_temp_step", "")),
            str(attrs.get("hvac_action", "")),
            str(attrs.get("device_class", "")) if eid.startswith(("cover.", "sensor.", "binary_sensor.")) else "",
        ]
        lines.append("\t".join(fields))
    return "\n".join(lines) + ("\n" if lines else "")


HA_ENTITIES: dict[str, dict] = {
    "camera.front_door": {
        "entity_id": "camera.front_door",
        "state": "idle",
        "attributes": {"friendly_name": "Front Door Camera"},
    },
    "light.office_desk": {
        "entity_id": "light.office_desk",
        "state": "on",
        "attributes": {
            "friendly_name": "Desk Lamp",
            "brightness": 204,
            "color_mode": "rgb",
            "rgb_color": [255, 196, 128],
            "supported_color_modes": ["color_temp", "rgb"],
            "icon": "mdi:desk-lamp",
        },
    },
    "light.living_room": {
        "entity_id": "light.living_room",
        "state": "on",
        "attributes": {
            "friendly_name": "Living Room",
            "brightness": 166,
            "color_mode": "color_temp",
            "color_temp_kelvin": 3200,
            "min_color_temp_kelvin": 2200,
            "max_color_temp_kelvin": 6500,
            "supported_color_modes": ["color_temp"],
            "icon": "mdi:ceiling-light",
        },
    },
    "fan.office_fan": {
        "entity_id": "fan.office_fan",
        "state": "on",
        "attributes": {
            "friendly_name": "Office Fan",
            "percentage": 60,
            "oscillating": True,
            "direction": "forward",
            "supported_features": 7,
            "icon": "mdi:fan",
        },
    },
    "climate.living_room": {
        "entity_id": "climate.living_room",
        "state": "heat",
        "attributes": {
            "friendly_name": "Thermostat",
            "current_temperature": 21.6,
            "temperature": 22.0,
            "min_temp": 16.0,
            "max_temp": 28.0,
            "hvac_action": "heating",
            "hvac_modes": ["off", "heat", "auto"],
            "icon": "mdi:thermostat",
        },
    },
    "cover.office_blinds": {
        "entity_id": "cover.office_blinds",
        "state": "open",
        "age": 8 * 3600,
        "attributes": {
            "friendly_name": "Office Blinds",
            "current_position": 75,
            "supported_features": 15,
            "icon": "mdi:blinds-open",
        },
    },
    "switch.espresso_machine": {
        "entity_id": "switch.espresso_machine",
        "state": "off",
        "attributes": {
            "friendly_name": "Espresso Machine",
            "icon": "mdi:coffee-maker",
        },
    },
    "lock.front_door": {
        "entity_id": "lock.front_door",
        "state": "unlocked",
        "attributes": {
            "friendly_name": "Front Door",
        },
    },
    "sensor.office_temperature": {
        "entity_id": "sensor.office_temperature",
        "state": "21.8",
        "attributes": {
            "friendly_name": "Office Temp",
            "unit_of_measurement": "°C",
            "device_class": "temperature",
            "icon": "mdi:thermometer",
        },
    },
    "sensor.washer_status": {
        "entity_id": "sensor.washer_status",
        "state": "rinsing",
        "attributes": {"friendly_name": "Washer", "icon": "mdi:washing-machine", "remaining": "0:38:00"},
    },
    "sensor.washer_total": {
        "entity_id": "sensor.washer_total",
        "state": "95",
        "attributes": {"friendly_name": "Washer total time", "unit_of_measurement": "min"},
    },
    "sensor.washer_temperature": {
        "entity_id": "sensor.washer_temperature",
        "state": "40",
        "attributes": {"friendly_name": "Water", "unit_of_measurement": "°C", "device_class": "temperature"},
    },
    "sensor.washer_energy": {
        "entity_id": "sensor.washer_energy",
        "state": "0.6",
        "attributes": {"friendly_name": "Energy", "unit_of_measurement": "kWh", "device_class": "energy"},
    },
    "sensor.home_power": {
        "entity_id": "sensor.home_power",
        "state": "342",
        "attributes": {
            "friendly_name": "Home Power",
            "unit_of_measurement": "W",
            "device_class": "power",
            "icon": "mdi:flash",
        },
    },
}


# Entities that Home Assistant knows but the demo panel does not show.
HA_OTHER_ENTITIES = [
    ("light.office_shelf", "off", "Office Shelf", {"icon": "mdi:lightbulb"}),
    ("scene.office_focus", "unknown", "Office Focus", {}),
    ("script.office_goodbye", "off", "Office Goodbye", {}),
    ("automation.office_lights_off", "on", "Office lights off when empty", {}),
    ("binary_sensor.office_window", "off", "Office Window", {"device_class": "window"}),
    ("binary_sensor.office_motion", "on", "Office Motion", {"device_class": "motion"}),
    ("sensor.office_humidity", "41", "Office Humidity", {"device_class": "humidity", "unit_of_measurement": "%"}),
    ("sensor.office_printer_energy", "1.2", "Office Printer Energy", {"device_class": "energy", "unit_of_measurement": "kWh"}),
    ("cover.garage", "closed", "Garage", {"device_class": "garage", "current_position": 0}),
]


def format_ha_search_tsv(tmpl: str) -> str:
    """Return the 8-column rows of plugins/ha/service.luau's entitySearchTemplate."""
    match = re.search(r"set needle = '(.*?)' -%}", tmpl)
    terms = re.split(r"[ ._-]+", match.group(1).strip()) if match else []
    known = [(e["entity_id"], e["state"], e["attributes"].get("friendly_name", ""), e["attributes"]) for e in HA_ENTITIES.values()]
    lines = []
    for eid, state, name, attrs in known + HA_OTHER_ENTITIES:
        if all(term in f"{eid} {name} {state}".lower() for term in terms):
            keys = ("current_position", "unit_of_measurement", "device_class", "icon", "brightness")
            lines.append("\t".join([eid, str(state), name] + [str(attrs.get(key, "")) for key in keys]))
    return "\n".join(lines)


def apply_ha_service(service: str, data: dict) -> None:
    """Let the demo entities follow the few services the panel's widgets call."""
    print(f"service {service} {json.dumps(data, sort_keys=True)}", flush=True)
    ent = HA_ENTITIES.get(str(data.get("entity_id")))
    if ent is None:
        return
    attrs = ent["attributes"]
    if service == "homeassistant/toggle":
        is_off = ent["state"] == "off"
        ent["state"] = ("heat" if data["entity_id"].startswith("climate.") else "on") if is_off else "off"
    elif service == "light/turn_on" and "brightness" in data:
        ent["state"] = "on" if data["brightness"] > 0 else "off"
        attrs["brightness"] = data["brightness"]
    elif service == "light/turn_on" and "rgb_color" in data:
        ent["state"] = "on"
        attrs["rgb_color"] = data["rgb_color"]
        attrs.pop("color_temp_kelvin", None)
    elif service == "light/turn_on" and "color_temp_kelvin" in data:
        ent["state"] = "on"
        attrs["color_temp_kelvin"] = data["color_temp_kelvin"]
    elif service == "climate/set_temperature":
        attrs["temperature"] = data["temperature"]
    elif service == "cover/set_cover_position":
        attrs["current_position"] = data["position"]
        ent["state"] = "open" if data["position"] > 0 else "closed"
    elif service.endswith(("/turn_on", "/turn_off")):
        ent["state"] = service.rsplit("_", 1)[1]
    elif service in ("lock/lock", "lock/unlock"):
        ent["state"] = service.split("/")[1] + "ed"


DEMO_USER = "0123456789abcdef0123456789abcdef"


def demo_habit_log(start: str, end: str) -> list:
    """The blinds were closed around this time of day on every one of the last days."""
    first = datetime.datetime.fromisoformat(start)
    last = datetime.datetime.fromisoformat(end)
    rows = []
    for days in range(1, 12):
        moment = datetime.datetime.now(datetime.timezone.utc) - datetime.timedelta(days=days, minutes=days % 4)
        if first <= moment < last:
            rows.append({"when": moment.isoformat(), "entity_id": "cover.office_blinds", "state": "closed", "context_user_id": DEMO_USER})
    return rows


@functools.lru_cache(maxsize=None)
def camera_frame(step: int) -> bytes:
    """A drawn front door in the evening; the cat moves a little."""
    cat = 402 + step * 14
    svg = f"""<svg xmlns="http://www.w3.org/2000/svg" width="640" height="360">
    <defs><linearGradient id="w" x1="0" y1="0" x2="1" y2="1"><stop offset="0" stop-color="#5b6478"/><stop offset="1" stop-color="#2c3242"/></linearGradient>
    <radialGradient id="l" cx="0.5" cy="0.5" r="0.5"><stop offset="0" stop-color="#ffd58a" stop-opacity="0.75"/><stop offset="1" stop-color="#ffd58a" stop-opacity="0"/></radialGradient></defs>
    <rect width="640" height="360" fill="url(#w)"/><rect y="286" width="640" height="74" fill="#23262f"/>
    <path d="M190 286h260l40 74H150z" fill="#4a4d57"/>
    <rect x="232" y="62" width="150" height="226" rx="4" fill="#1d2027"/><rect x="242" y="72" width="130" height="216" rx="3" fill="#7a3f33"/>
    <rect x="258" y="90" width="42" height="66" rx="2" fill="#5f2f27"/><rect x="314" y="90" width="42" height="66" rx="2" fill="#5f2f27"/>
    <rect x="258" y="174" width="42" height="92" rx="2" fill="#5f2f27"/><rect x="314" y="174" width="42" height="92" rx="2" fill="#5f2f27"/>
    <circle cx="360" cy="186" r="5" fill="#e0b465"/><rect x="246" y="290" width="122" height="14" rx="3" fill="#8a7350"/>
    <rect x="414" y="104" width="16" height="30" rx="4" fill="#ffe2a8"/><circle cx="422" cy="130" r="150" fill="url(#l)"/>
    <path d="M96 300l10-54h62l10 54z" fill="#8d5a3c"/><path d="M137 250c-60-20-50-90-34-104 6 30 16 44 28 56-4-40 4-70 22-84 8 40 4 62-2 88 14-18 26-26 42-28-4 40-24 64-56 72z" fill="#3f7a52"/>
    <g fill="#14161c"><ellipse cx="{cat}" cy="306" rx="24" ry="17"/><circle cx="{cat + 22}" cy="288" r="11"/><path d="M{cat + 13} 282l2-13 8 8zM{cat + 23} 277l8-8 2 13z"/><path d="M{cat - 22} 306q-20-6-14-28" stroke="#14161c" stroke-width="6" fill="none" stroke-linecap="round"/></g>
    </svg>"""
    return subprocess.run(["magick", "svg:-", "-quality", "90", "jpg:-"], input=svg.encode(), capture_output=True, check=True).stdout


class HAMockHandler(BaseHTTPRequestHandler):
    def log_message(self, format: str, *args) -> None:
        return

    def _send_json(self, payload: object, status: int = 200) -> None:
        body = json.dumps(payload).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def _send_text(self, text: str, status: int = 200) -> None:
        body = text.encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "text/plain; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def _serve_camera(self) -> None:
        self.send_response(200)
        self.send_header("Content-Type", "multipart/x-mixed-replace; boundary=--frameboundary")
        self.end_headers()
        try:
            for step in range(100_000):
                picture = camera_frame(step % 3)
                self.wfile.write(b"--frameboundary\r\nContent-Type: image/jpeg\r\n")
                self.wfile.write(f"Content-Length: {len(picture)}\r\n\r\n".encode() + picture + b"\r\n")
                time.sleep(0.5)
        except OSError:
            pass

    def _serve_websocket(self) -> None:
        """Just the commands that the plugin's helpers send."""
        digest = hashlib.sha1((self.headers["Sec-WebSocket-Key"] + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").encode()).digest()
        self.wfile.write(
            b"HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
            b"Sec-WebSocket-Accept: " + base64.b64encode(digest) + b"\r\n\r\n"
        )
        self.close_connection = True

        def send(message: dict) -> None:
            data = json.dumps(message).encode()
            size = bytes([len(data)]) if len(data) < 126 else b"\x7e" + struct.pack("!H", len(data))
            self.wfile.write(b"\x81" + size + data)

        send({"type": "auth_required"})
        while len(head := self.rfile.read(2)) == 2 and head[0] & 0x0F == 1:
            length = head[1] & 0x7F
            if length == 126:
                length = struct.unpack("!H", self.rfile.read(2))[0]
            mask = self.rfile.read(4)
            message = json.loads(bytes(byte ^ mask[i % 4] for i, byte in enumerate(self.rfile.read(length))))
            results = {"auth/current_user": {"id": DEMO_USER, "name": "Demo"}, "search/related": {}}
            if message["type"] == "auth":
                send({"type": "auth_ok"})
            elif message["type"] in results:
                send({"id": message["id"], "type": "result", "success": True, "result": results[message["type"]]})
            else:
                send({"id": message["id"], "type": "result", "success": False, "error": {"message": "not supported"}})

    def do_GET(self) -> None:
        parsed = urlparse(self.path)
        path = parsed.path
        qs = parse_qs(parsed.query)

        if path == "/api/websocket":
            self._serve_websocket()
            return

        if path.startswith("/api/camera_proxy_stream/"):
            self._serve_camera()
            return

        if path == "/api/" or path == "/api":
            self._send_json({"message": "API running."})
            return

        if path == "/api/config/config_entries/entry":
            domain = (qs.get("domain") or [""])[0]
            entries = {
                "hass_claude_usage": [{"entry_id": "claude-1", "domain": "hass_claude_usage", "title": "Claude Pro", "state": "loaded"}],
                "openai_usage_monitor": [{"entry_id": "codex-1", "domain": "openai_usage_monitor", "title": "Codex Plus", "state": "loaded"}],
                "github_copilot_usage": [{"entry_id": "copilot-1", "domain": "github_copilot_usage", "title": "GitHub Copilot", "state": "loaded"}],
                "google_antigravity_usage": [{"entry_id": "antigravity-1", "domain": "google_antigravity_usage", "title": "Google Antigravity", "state": "loaded"}],
            }
            self._send_json(entries.get(domain, []))
            return

        if path == "/api/states":
            self._send_json(list(HA_ENTITIES.values()))
            return

        if path.startswith("/api/states/"):
            eid = path[len("/api/states/"):]
            if eid in HA_ENTITIES:
                self._send_json(HA_ENTITIES[eid])
            elif other := next((e for e in HA_OTHER_ENTITIES if e[0] == eid), None):
                self._send_json({"entity_id": eid, "state": other[1], "attributes": {"friendly_name": other[2], **other[3]}})
            else:
                self._send_json({"message": "Entity not found."}, status=404)
            return

        if path.startswith("/api/history/period"):
            points = []
            for idx in range(24):
                points.append(
                    {
                        "entity_id": "sensor.office_temperature",
                        "state": f"{20.8 + (idx % 6) * 0.25:.1f}",
                        "last_changed": utc_iso(-(24 - idx) * 3600),
                    }
                )
            self._send_json([points])
            return

        if path.startswith("/api/logbook") and qs.get("end_time"):
            self._send_json(demo_habit_log(unquote(path.rsplit("/", 1)[1]), qs["end_time"][0]))
            return

        if path.startswith("/api/logbook"):
            self._send_json(
                [
                    {
                        "when": utc_iso(-1800),
                        "name": "Desk Lamp",
                        "state": "on",
                        "entity_id": "light.office_desk",
                    },
                    {
                        "when": utc_iso(-7200),
                        "name": "Office Fan",
                        "state": "on",
                        "entity_id": "fan.office_fan",
                    },
                ]
            )
            return

        self._send_json({})

    def do_POST(self) -> None:
        length = int(self.headers.get("Content-Length") or "0")
        raw = self.rfile.read(length).decode("utf-8", errors="replace") if length > 0 else ""
        parsed = urlparse(self.path)
        path = parsed.path

        if path == "/api/template":
            try:
                body = json.loads(raw)
            except json.JSONDecodeError:
                body = {}
            tmpl = str(body.get("template") or "")

            # ha-ai-usage discovery template
            if "hass_claude_usage" in tmpl or "openai_usage_monitor" in tmpl or "live_entries" in tmpl:
                self._send_text(json.dumps(build_ha_ai_usage_response()))
                return

            # ha plugin live search template
            if "set needle = " in tmpl:
                self._send_text(format_ha_search_tsv(tmpl))
                return

            # ha plugin status template (30-column TSV)
            self._send_text(format_ha_status_tsv(tmpl))
            return

        if path.startswith("/api/services/"):
            try:
                apply_ha_service(path.removeprefix("/api/services/"), json.loads(raw or "{}"))
            except json.JSONDecodeError:
                pass
            self._send_json([])
            return

        self._send_json({})


SYNCTHING_MY_ID = "DEMOAAA-BBBBBBB-CCCCCCC-DDDDDDD-EEEEEEE-FFFFFFF-GGGGGGG-HHHHHHH"
SYNCTHING_DEVICES = [
    {"deviceID": SYNCTHING_MY_ID, "name": "desktop", "paused": False},
    {"deviceID": "WORK111-1111111-1111111-1111111-1111111-1111111-1111111-1111111", "name": "workstation", "paused": False},
    {"deviceID": "LAPT222-2222222-2222222-2222222-2222222-2222222-2222222-2222222", "name": "laptop", "paused": False},
    {"deviceID": "NASS333-3333333-3333333-3333333-3333333-3333333-3333333-3333333", "name": "nas", "paused": False},
    {"deviceID": "PHON444-4444444-4444444-4444444-4444444-4444444-4444444-4444444", "name": "phone", "paused": True},
]
SYNCTHING_FOLDERS = [
    {"id": "documents", "label": "Documents", "path": "/tmp/demo-sync/Documents", "paused": False, "devices": [{"deviceID": d["deviceID"]} for d in SYNCTHING_DEVICES]},
    {"id": "photos", "label": "Photos", "path": "/tmp/demo-sync/Photos", "paused": False, "devices": [{"deviceID": d["deviceID"]} for d in SYNCTHING_DEVICES]},
    {"id": "projects", "label": "Projects", "path": "/tmp/demo-sync/Projects", "paused": False, "devices": [{"deviceID": d["deviceID"]} for d in SYNCTHING_DEVICES[:3]]},
    {"id": "backups", "label": "Backups", "path": "/tmp/demo-sync/Backups", "paused": False, "devices": [{"deviceID": d["deviceID"]} for d in SYNCTHING_DEVICES[:4]]},
]


class SyncthingMockHandler(BaseHTTPRequestHandler):
    def log_message(self, format: str, *args) -> None:
        return

    def _send_json(self, payload: object, status: int = 200) -> None:
        body = json.dumps(payload).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self) -> None:
        parsed = urlparse(self.path)
        path = parsed.path
        qs = parse_qs(parsed.query)

        if path == "/rest/noauth/health":
            self._send_json({"status": "OK"})
            return
        if path == "/rest/system/status":
            self._send_json({"myID": SYNCTHING_MY_ID, "uptime": 86420})
            return
        if path == "/rest/system/version":
            self._send_json({"version": "v1.29.2", "os": "linux", "arch": "amd64"})
            return
        if path == "/rest/config":
            self._send_json({"folders": SYNCTHING_FOLDERS, "devices": SYNCTHING_DEVICES})
            return
        if path == "/rest/system/connections":
            now_bytes = int(time.time() * 420_000)
            self._send_json(
                {
                    "total": {
                        "inBytesTotal": now_bytes,
                        "outBytesTotal": now_bytes // 3,
                    },
                    "connections": {
                        SYNCTHING_DEVICES[1]["deviceID"]: {
                            "connected": True,
                            "paused": False,
                            "address": "192.168.1.20:22000",
                            "type": "tcp-client",
                            "inBytesTotal": now_bytes // 2,
                            "outBytesTotal": now_bytes // 5,
                        },
                        SYNCTHING_DEVICES[2]["deviceID"]: {
                            "connected": True,
                            "paused": False,
                            "address": "192.168.1.24:22000",
                            "type": "quic-client",
                            "inBytesTotal": now_bytes // 2,
                            "outBytesTotal": now_bytes // 6,
                        },
                        SYNCTHING_DEVICES[3]["deviceID"]: {
                            "connected": True,
                            "paused": False,
                            "address": "192.168.1.10:22000",
                            "type": "tcp-server",
                            "inBytesTotal": 1024000,
                            "outBytesTotal": 512000,
                        },
                        SYNCTHING_DEVICES[4]["deviceID"]: {
                            "connected": False,
                            "paused": True,
                            "address": "",
                            "type": "",
                            "inBytesTotal": 0,
                            "outBytesTotal": 0,
                        },
                    },
                }
            )
            return
        if path == "/rest/db/status":
            folder = (qs.get("folder") or [""])[0]
            if folder == "photos":
                self._send_json(
                    {
                        "state": "syncing",
                        "globalBytes": 4_800_000_000,
                        "inSyncBytes": 3_264_000_000,
                        "needBytes": 1_536_000_000,
                        "needFiles": 14,
                        "needItems": 14,
                        "globalFiles": 1280,
                        "localFiles": 1266,
                        "errors": 0,
                        "pullErrors": 0,
                    }
                )
            else:
                self._send_json(
                    {
                        "state": "idle",
                        "globalBytes": 1_200_000_000,
                        "inSyncBytes": 1_200_000_000,
                        "needBytes": 0,
                        "needFiles": 0,
                        "needItems": 0,
                        "globalFiles": 420,
                        "localFiles": 420,
                        "errors": 0,
                        "pullErrors": 0,
                    }
                )
            return
        if path == "/rest/db/completion":
            dev = (qs.get("device") or [""])[0]
            if dev == SYNCTHING_DEVICES[2]["deviceID"]:
                self._send_json({"completion": 74.5, "needBytes": 410_000_000, "needItems": 6})
            else:
                self._send_json({"completion": 100, "needBytes": 0, "needItems": 0})
            return
        if path == "/rest/db/need":
            self._send_json({"progress": [], "queued": [], "rest": []})
            return
        if path == "/rest/folder/errors":
            self._send_json({"errors": []})
            return
        if path == "/rest/events/disk":
            self._send_json([])
            return
        self._send_json({})

    def do_POST(self) -> None:
        length = int(self.headers.get("Content-Length") or "0")
        if length > 0:
            self.rfile.read(length)
        self._send_json({})


def run_mickey_socket(sock_path: Path, stop_event: threading.Event) -> None:
    sock_path.parent.mkdir(parents=True, exist_ok=True)
    if sock_path.exists():
        sock_path.unlink()
    srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    srv.bind(str(sock_path))
    srv.listen(8)
    srv.settimeout(0.5)

    def handle_client(conn: socket.socket) -> None:
        try:
            conn.settimeout(1.0)
            try:
                _ = conn.recv(1024)
            except socket.timeout:
                pass
            # Same line as `follow` on the real socket: focus, here, peers
            payload = b"1\telsewhere\tonline:workstation\tonline:laptop\n"
            conn.sendall(payload)
            while not stop_event.is_set():
                time.sleep(0.5)
        except OSError:
            pass
        finally:
            conn.close()

    try:
        while not stop_event.is_set():
            try:
                conn, _ = srv.accept()
            except socket.timeout:
                continue
            except OSError:
                break
            threading.Thread(target=handle_client, args=(conn,), daemon=True).start()
    finally:
        srv.close()
        if sock_path.exists():
            try:
                sock_path.unlink()
            except OSError:
                pass


def main() -> int:
    parser = argparse.ArgumentParser(description="Mock backend for Noctalia plugin screenshots")
    parser.add_argument("--ha-port", type=int, default=18123)
    parser.add_argument("--syncthing-port", type=int, default=18384)
    parser.add_argument("--mickey-socket", type=Path, required=True)
    parser.add_argument("--ready-file", type=Path)
    args = parser.parse_args()

    stop_event = threading.Event()
    ha_server = ThreadingHTTPServer(("127.0.0.1", args.ha_port), HAMockHandler)
    st_server = ThreadingHTTPServer(("127.0.0.1", args.syncthing_port), SyncthingMockHandler)

    threads = [
        threading.Thread(target=ha_server.serve_forever, kwargs={"poll_interval": 0.2}, daemon=True),
        threading.Thread(target=st_server.serve_forever, kwargs={"poll_interval": 0.2}, daemon=True),
        threading.Thread(target=run_mickey_socket, args=(args.mickey_socket, stop_event), daemon=True),
    ]
    for t in threads:
        t.start()

    if args.ready_file:
        args.ready_file.write_text("ready\n", encoding="utf-8")

    def on_signal(_signum: int, _frame) -> None:
        stop_event.set()
        ha_server.shutdown()
        st_server.shutdown()

    signal.signal(signal.SIGTERM, on_signal)
    signal.signal(signal.SIGINT, on_signal)

    while not stop_event.is_set():
        time.sleep(0.2)
    return 0


if __name__ == "__main__":
    sys.exit(main())
