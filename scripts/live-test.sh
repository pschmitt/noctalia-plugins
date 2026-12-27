#!/usr/bin/env bash
# Run a second, headless Noctalia with this machine's real config, hardware and
# services, and the plugins of this checkout. The desktop is not touched and
# nothing is clicked. See the "Verification" section of AGENTS.md.

usage() {
  cat <<USAGE
Usage: $(basename "$0") [OPTIONS]

  --only ID[,ID...]   Only open the panels of these plugins (e.g. syncthing)
  --starts N          Start Noctalia N times and check the log of each (default 2)
  --settle SECONDS    Wait this long before the first screenshot (default 8)
  --out DIR           Where to put screenshots and logs
                      (default \$XDG_CACHE_HOME/noctalia-live-test)
  --noctalia BIN      Noctalia to run (default: the installed one)

The output shows real data. Never commit it.
Exits 1 when a plugin was rejected, logged an error or exceeded its CPU budget.
USAGE
}

only=""
starts=2
settle=8
noctalia_bin="noctalia"
cache="${XDG_CACHE_HOME:-$HOME/.cache}"
out="$cache/noctalia-live-test"
real_config="${XDG_CONFIG_HOME:-$HOME/.config}/noctalia"
real_state="${XDG_STATE_HOME:-$HOME/.local/state}/noctalia"
plugins_dir="${NOCTALIA_PLUGINS_DIR:-}"

while [[ $# -gt 0 ]]
do
  case "$1" in
    --only) only="$2"; shift 2 ;;
    --starts) starts="$2"; shift 2 ;;
    --settle) settle="$2"; shift 2 ;;
    --out) out="$2"; shift 2 ;;
    --noctalia) noctalia_bin="$2"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown option: $1" >&2; usage >&2; exit 2 ;;
  esac
done

if [[ -z "$plugins_dir" ]]
then
  echo "NOCTALIA_PLUGINS_DIR is not set. Run this with: nix run .#live-test" >&2
  exit 2
fi
if [[ ! -r "$real_config/config.toml" ]]
then
  echo "No Noctalia config found in $real_config" >&2
  exit 2
fi
noctalia_bin="$(command -v "$noctalia_bin")" || {
  echo "Noctalia not found, pass --noctalia" >&2
  exit 2
}

export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
export DBUS_SESSION_BUS_ADDRESS="${DBUS_SESSION_BUS_ADDRESS:-unix:path=$XDG_RUNTIME_DIR/bus}"
unset DISPLAY HYPRLAND_INSTANCE_SIGNATURE SWAYSOCK

umask 077
mkdir -p "$cache" "$out"
rm -f "$out"/*.png "$out"/noctalia-*.log "$out/sway.log"
# Holds copies of the real config, which may include tokens
run="$(mktemp -d "$cache/noctalia-live-test.XXXXXXXX")" || exit 1
sway_pid=""
noctalia_pid=""

# shellcheck disable=SC2329  # called by the trap
cleanup() {
  local pid
  for pid in "$noctalia_pid" "$sway_pid"
  do
    [[ -n "$pid" ]] || continue
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
  done
  chmod -R u+w "$run"
  rm -rf "$run"
}
trap cleanup EXIT

mkdir -p "$run/config/noctalia" "$run/state/noctalia/plugins" "$run/cache"
for item in ha.yaml palettes
do
  [[ -e "$real_config/$item" ]] && cp -rL "$real_config/$item" "$run/config/noctalia/"
done
[[ -d "$real_state/plugins/data" ]] && cp -rL "$real_state/plugins/data" "$run/state/noctalia/plugins/"
chmod -R u+w "$run"

# Writes the test config and prints the panel ids of the enabled plugins
panels="$(python3 -I - "$real_config/config.toml" "$plugins_dir" "$run/config/noctalia/config.toml" "$only" <<'PY'
import json
import pathlib
import sys
import tomllib

source, plugins_dir, target, only = sys.argv[1:]
plugins_dir = pathlib.Path(plugins_dir)
only = {name for name in only.split(",") if name}
config = tomllib.loads(pathlib.Path(source).read_text())

# Nothing that competes with the real shell
for key in ("calendar", "location", "weather", "lockscreen_widgets", "control_center", "battery", "audio", "wallpaper"):
    config.pop(key, None)
config["notification"] = {"enable_daemon": False}
config["lockscreen"] = {"enabled": False}
config.setdefault("shell", {}).update(
    polkit_agent=False, telemetry_enabled=False, setup_wizard_enabled=False, clipboard_enabled=False
)
config.setdefault("theme", {})["templates"] = {
    "enable_builtin_templates": False,
    "enable_community_templates": False,
}

manifests = {}
for manifest in sorted(plugins_dir.glob("*/plugin.toml")):
    data = tomllib.loads(manifest.read_text())
    manifests[data["id"]] = data
plugins = config.setdefault("plugins", {})
plugins["enabled"] = [name for name in plugins.get("enabled", []) if name in manifests]
if not plugins["enabled"]:
    sys.exit("None of these plugins is enabled in the config")
plugins["source"] = [{"name": "live-test", "kind": "path", "location": str(plugins_dir)}]


def value(item):
    if isinstance(item, dict):
        return "{" + ", ".join(f"{json.dumps(k)} = {value(v)}" for k, v in item.items()) + "}"
    if isinstance(item, list):
        return "[" + ", ".join(map(value, item)) + "]"
    if isinstance(item, (str, bool, int, float)):
        return json.dumps(item, ensure_ascii=False)
    return str(item)


pathlib.Path(target).write_text("".join(f"{json.dumps(k)} = {value(v)}\n" for k, v in config.items()))

for name in plugins["enabled"]:
    if only and name.split("/")[-1] not in only:
        continue
    for panel in manifests[name].get("panel", []):
        print(f"{name}:{panel['id']}")
PY
)" || exit 2

export XDG_CONFIG_HOME="$run/config" XDG_STATE_HOME="$run/state" XDG_CACHE_HOME="$run/cache"

list_displays() {
  find "$XDG_RUNTIME_DIR" -maxdepth 1 -name 'wayland-*' ! -name '*.lock' -printf '%f\n' | sort
}

echo 'output HEADLESS-1 resolution 1600x1400 scale 1.25 bg #202030 solid_color' > "$run/sway.conf"
before="$(list_displays)"
WLR_BACKENDS=headless WLR_LIBINPUT_NO_DEVICES=1 \
  sway --unsupported-gpu -c "$run/sway.conf" > "$out/sway.log" 2>&1 &
sway_pid=$!
WAYLAND_DISPLAY=""
for _ in {1..50}
do
  WAYLAND_DISPLAY="$(comm -13 <(echo "$before") <(list_displays) | head -n1)"
  [[ -n "$WAYLAND_DISPLAY" ]] && break
  sleep 0.1
done
if [[ -z "$WAYLAND_DISPLAY" ]]
then
  echo "Headless sway did not start:" >&2
  tail -n 5 "$out/sway.log" >&2
  exit 1
fi
export WAYLAND_DISPLAY

ticks() {
  awk '{ print $14 + $15 }' "/proc/$noctalia_pid/stat"
}

# CPU use of the shell over $1 seconds
cpu() {
  local start end
  start="$(ticks)"
  sleep "$1"
  end="$(ticks)"
  awk -v d="$((end - start))" -v s="$1" -v hz="$(getconf CLK_TCK)" 'BEGIN { printf "%.1f%%", 100 * d / hz / s }'
}

failed=0
for ((start = 1; start <= starts; start++))
do
  log="$out/noctalia-$start.log"
  "$noctalia_bin" > "$log" 2>&1 &
  noctalia_pid=$!
  sleep "$settle"
  if ! kill -0 "$noctalia_pid" 2>/dev/null
  then
    echo "Noctalia exited:" >&2
    tail -n 5 "$log" >&2
    exit 1
  fi

  if [[ "$start" -eq 1 ]]
  then
    grim -o HEADLESS-1 "$out/bar.png" || failed=1
    echo "closed: $(cpu 4) CPU"
    while IFS= read -r panel
    do
      [[ -n "$panel" ]] || continue
      reply="$("$noctalia_bin" msg panel-open "$panel" 2>&1 < /dev/null)"
      if [[ "$reply" != ok* ]]
      then
        echo "$panel: could not open: ${reply:0:200}"
        failed=1
        continue
      fi
      sleep 1.6
      name="${panel##*/}"
      grim -o HEADLESS-1 "$out/${name/:/-}.png" || failed=1
      echo "$panel: $(cpu 1) CPU"
      "$noctalia_bin" msg panel-close "$panel" > /dev/null 2>&1 < /dev/null
      sleep 0.2
    done <<< "$panels"
  fi

  kill "$noctalia_pid" 2>/dev/null
  wait "$noctalia_pid" 2>/dev/null
  noctalia_pid=""

  sed -i -E 's/\x1b\[[0-9;]*m//g' "$log"
  echo "== start $start: warnings and errors"
  sed -E 's/^[0-9:.]+ //' "$log" | grep -E '\[(WRN|ERR)\]|CPU budget' | sort | uniq -c | cut -c1-240
  grep -qE '\[ERR\]|exceeded its CPU budget|ignoring plugin' "$log" && failed=1
done

echo "Screenshots and logs (real data, do not commit): $out"
exit "$failed"
