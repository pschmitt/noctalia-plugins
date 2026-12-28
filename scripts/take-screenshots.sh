#!/usr/bin/env bash

usage() {
  cat <<EOF
Usage: $(basename "$0") [OPTIONS]

Capture deterministic, privacy-safe screenshots of all Noctalia plugins inside
an isolated headless Wayland session (sway + grim + ImageMagick) with demo data.

Options:
  --only LIST         Comma-separated plugin names to capture (default: all)
  --no-composites     Skip rebuilding assets/noctalia-plugins-hero.png and
                      assets/plugins-at-a-glance.png
  --scale N           Wayland output scale factor (default: 2)
  --width N           Output width in pixels (default: 2600)
  --height N          Output height in pixels (default: 2000)
  --keep-tmp          Preserve the temporary runtime workspace for debugging
  --debug             Print verbose progress logs
  --trace             Enable bash execution tracing (set -x)
  -h, --help          Show this help message
EOF
}

log() {
  if [[ -n "${DEBUG:-}" ]]
  then
    printf '[screenshots] %s\n' "$*" >&2
  fi
}

info() {
  printf '[screenshots] %s\n' "$*" >&2
}

err() {
  printf '[screenshots] ERROR: %s\n' "$*" >&2
}

# Mapping: plugin -> panel entry id (empty if no panel)
panel_id_for() {
  case "$1" in
    battery-icon)
      printf 'pschmitt/battery-icon:power'
      ;;
    duo-status)
      printf 'pschmitt/duo-status:panel'
      ;;
    fan-control)
      printf 'pschmitt/fan-control:panel'
      ;;
    ha)
      printf 'pschmitt/ha:panel'
      ;;
    ha-ai-usage)
      printf 'pschmitt/ha-ai-usage:panel'
      ;;
    lan-mouse)
      printf 'pschmitt/lan-mouse:panel'
      ;;
    mic-state)
      printf 'pschmitt/mic-state:panel'
      ;;
    obs-studio)
      printf 'pschmitt/obs-studio:panel'
      ;;
    screencast)
      printf 'pschmitt/screencast:panel'
      ;;
    syncthing)
      printf 'pschmitt/syncthing:panel'
      ;;
    timewarrior)
      printf 'pschmitt/timewarrior:panel'
      ;;
    *)
      printf ''
      ;;
  esac
}

has_bar_widget() {
  case "$1" in
    battery-icon|duo-status|fan-control|feierabend|ha|ha-ai-usage|lan-mouse|mic-state|obs-studio|screencast|syncthing|timewarrior|touch-keyboard)
      return 0
      ;;
    *)
      return 1
      ;;
  esac
}

plugin_selected() {
  local name="$1"
  if [[ -z "${ONLY_LIST:-}" ]]
  then
    return 0
  fi
  local item
  local IFS=","
  for item in $ONLY_LIST
  do
    if [[ "$item" == "$name" ]]
    then
      return 0
    fi
  done
  return 1
}

wait_for_file() {
  local target="$1"
  local max_tries="${2:-50}"
  local i=0
  while [[ $i -lt $max_tries ]]
  do
    if [[ -e "$target" ]]
    then
      return 0
    fi
    sleep 0.1
    i=$((i + 1))
  done
  return 1
}

wait_for_noctalia_ipc() {
  local tries=0
  while [[ $tries -lt 80 ]]
  do
    if noctalia msg plugins list >/dev/null 2>&1
    then
      return 0
    fi
    sleep 0.15
    tries=$((tries + 1))
  done
  return 1
}

stop_noctalia() {
  if [[ -n "${NOCTALIA_PID:-}" ]]
  then
    kill "$NOCTALIA_PID" 2>/dev/null || true
    wait "$NOCTALIA_PID" 2>/dev/null || true
    NOCTALIA_PID=""
  fi
}

start_noctalia() {
  stop_noctalia
  noctalia >>"${WORK_DIR}/noctalia.log" 2>&1 &
  NOCTALIA_PID=$!
  if ! wait_for_noctalia_ipc
  then
    err "Noctalia failed to start; see ${WORK_DIR}/noctalia.log"
    tail -n 40 "${WORK_DIR}/noctalia.log" >&2 || true
    return 1
  fi
  # Give plugin services time to finish initial HTTP/CLI polls.
  sleep 2.2
}

# Timezone in which it is mid-afternoon now, so that the demo day (tracked
# time, quota resets) never wraps around midnight.
demo_timezone() {
  local offset=$(( 16 - 10#$(date -u +%H) ))
  if [[ $offset -gt 14 ]]
  then
    offset=14
  fi
  # Etc/GMT names have the sign inverted: Etc/GMT-2 is UTC+2
  if [[ $offset -ge 0 ]]
  then
    printf 'Etc/GMT-%s' "$offset"
  else
    printf 'Etc/GMT+%s' "$(( -offset ))"
  fi
}

# Plugin problems Noctalia only reports in its log: ignored props, missing
# images, script errors and callbacks over their CPU budget.
report_plugin_problems() {
  local problems
  problems="$(sed -E 's/\x1b\[[0-9;]*m//g; s/^[0-9:.]+ //' "${WORK_DIR}/noctalia.log" |
    grep -E 'CPU budget|\[ui-tree\]|\[(WRN|ERR)\] \[(script|plugin)|unknown setting' |
    sort | uniq -c)" || true
  if [[ -n "$problems" ]]
  then
    err "Noctalia reported plugin problems:"
    printf '%s\n' "$problems" >&2
  fi
}

# Software rendering can block Noctalia's main thread for seconds, and it then
# shows half-laid-out widgets. IPC is answered on that thread, so capture only
# after several prompt answers in a row, and two identical frames.
wait_until_idle() {
  local prompt=0 start
  local deadline=$(( SECONDS + 30 ))
  while [[ $prompt -lt 4 && $SECONDS -lt $deadline ]]
  do
    start="$(date +%s%3N)"
    if noctalia msg plugins list >/dev/null 2>&1 &&
      [[ $(( $(date +%s%3N) - start )) -lt 150 ]]
    then
      prompt=$(( prompt + 1 ))
    else
      prompt=0
    fi
    sleep 0.1
  done
}

capture_frame() {
  local dst="$1"
  wait_until_idle
  grim -o HEADLESS-1 "$dst"
  for _ in 1 2 3 4 5
  do
    sleep 0.3
    grim -o HEADLESS-1 "${dst}.next"
    if cmp -s "$dst" "${dst}.next"
    then
      break
    fi
    # Live content (such as the microphone meter) never settles
    mv -f "${dst}.next" "$dst"
  done
  rm -f "${dst}.next"
}

cleanup() {
  stop_noctalia
  if [[ -n "${SWAY_PID:-}" ]]
  then
    kill "$SWAY_PID" 2>/dev/null || true
    wait "$SWAY_PID" 2>/dev/null || true
  fi
  if [[ -n "${MOCK_PID:-}" ]]
  then
    kill "$MOCK_PID" 2>/dev/null || true
    wait "$MOCK_PID" 2>/dev/null || true
  fi
  if [[ -n "${DBUS_PID:-}" ]]
  then
    kill "$DBUS_PID" 2>/dev/null || true
  fi
  if [[ -n "${WORK_DIR:-}" && -d "${WORK_DIR}" && -z "${KEEP_TMP:-}" ]]
  then
    rm -rf "${WORK_DIR}"
  fi
}

run_capture() {
  local script_dir
  script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  local repo_root
  repo_root="$(cd "${script_dir}/.." && pwd)"

  local tool
  for tool in sway swaymsg grim magick python3 noctalia dbus-daemon
  do
    if ! command -v "$tool" >/dev/null 2>&1
    then
      err "Required tool not found on PATH: ${tool}"
      return 1
    fi
  done

  WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/noctalia-screenshots.XXXXXXXX")"
  trap cleanup EXIT INT TERM

  info "Workspace: ${WORK_DIR}"

  local runtime_dir="${WORK_DIR}/runtime"
  mkdir -p "${runtime_dir}" "${WORK_DIR}/config" "${WORK_DIR}/data" "${WORK_DIR}/state" "${WORK_DIR}/cache" "${WORK_DIR}/frames"
  chmod 700 "${runtime_dir}"

  TZ="$(demo_timezone)"
  export TZ

  local ha_port=18123
  local st_port=18384
  local mickey_sock="${runtime_dir}/mickey/control.sock"
  local mock_ready="${WORK_DIR}/mock.ready"

  # Start isolated session D-Bus
  local dbus_sock="${runtime_dir}/bus"
  dbus-daemon --session --address="unix:path=${dbus_sock}" --nofork --nopidfile >"${WORK_DIR}/dbus.log" 2>&1 &
  DBUS_PID=$!
  wait_for_file "${dbus_sock}" 40 || {
    err "Failed to start isolated D-Bus daemon"
    return 1
  }

  # Start mock HTTP + Unix socket server
  python3 "${script_dir}/screenshots/mock_server.py" \
    --ha-port "${ha_port}" \
    --syncthing-port "${st_port}" \
    --mickey-socket "${mickey_sock}" \
    --ready-file "${mock_ready}" \
    >"${WORK_DIR}/mock.log" 2>&1 &
  MOCK_PID=$!
  wait_for_file "${mock_ready}" 50 || {
    err "Mock backend failed to start"
    return 1
  }

  # Stage mock binaries, sysfs, and plugins
  local hero_bar_widgets="ha-ai-usage,fan-control,timewarrior,ha,syncthing,obs-studio,screencast,mic-state,lan-mouse,touch-keyboard,battery-icon"
  python3 "${script_dir}/screenshots/setup_mocks.py" \
    --repo-root "${repo_root}" \
    --work-dir "${WORK_DIR}" \
    --ha-port "${ha_port}" \
    --syncthing-port "${st_port}" \
    --bar-widgets "${hero_bar_widgets}"

  # Write headless Sway config with unique chroma backdrop (#010203)
  local sway_cfg="${WORK_DIR}/sway.conf"
  cat >"${sway_cfg}" <<EOF
output HEADLESS-1 resolution ${OUT_WIDTH}x${OUT_HEIGHT} scale ${OUT_SCALE} bg #010203 solid_color
default_border none
EOF

  export XDG_RUNTIME_DIR="${runtime_dir}"
  export XDG_CONFIG_HOME="${WORK_DIR}/config"
  export XDG_DATA_HOME="${WORK_DIR}/data"
  export XDG_STATE_HOME="${WORK_DIR}/state"
  export XDG_CACHE_HOME="${WORK_DIR}/cache"
  export LC_ALL="C.UTF-8"
  export LC_TIME="C"
  export DBUS_SESSION_BUS_ADDRESS="unix:path=${dbus_sock}"
  export NOCTALIA_SYSFS_ROOT="${WORK_DIR}/sysfs"
  export PATH="${WORK_DIR}/mock-bin:${PATH}"
  export WLR_BACKENDS="headless"
  export WLR_LIBINPUT_NO_DEVICES="1"
  export WLR_RENDERER="pixman"
  export LIBGL_ALWAYS_SOFTWARE="1"
  export SWAYSOCK="${runtime_dir}/sway.sock"

  sway -c "${sway_cfg}" >"${WORK_DIR}/sway.log" 2>&1 &
  SWAY_PID=$!

  local wayland_sock=""
  local tries=0
  while [[ $tries -lt 60 ]]
  do
    for candidate in "${runtime_dir}"/wayland-*
    do
      if [[ -S "$candidate" && "$candidate" != *.lock ]]
      then
        wayland_sock="$(basename "$candidate")"
        break 2
      fi
    done
    sleep 0.1
    tries=$((tries + 1))
  done

  if [[ -z "$wayland_sock" ]]
  then
    err "Headless sway did not create a Wayland socket; see ${WORK_DIR}/sway.log"
    tail -n 30 "${WORK_DIR}/sway.log" >&2 || true
    return 1
  fi

  export WAYLAND_DISPLAY="${wayland_sock}"
  info "Headless Wayland display ready: ${WAYLAND_DISPLAY} (${OUT_WIDTH}x${OUT_HEIGHT} @ ${OUT_SCALE}x)"

  # Pass 1: Full bar strip + all floating panels
  start_noctalia || return 1

  local bar_max_y=$(( 76 * OUT_SCALE ))
  local panel_top_skip=$(( 78 * OUT_SCALE ))
  local hero_bar_frame="${WORK_DIR}/frames/hero-bar-raw.png"
  local hero_bar_crop="${WORK_DIR}/frames/hero-bar.png"
  capture_frame "${hero_bar_frame}"
  python3 "${script_dir}/screenshots/compose.py" crop \
    "${hero_bar_frame}" "${hero_bar_crop}" \
    --max-y "${bar_max_y}" --pad 0 || true

  local all_plugins=(
    battery-icon
    duo-status
    fan-control
    feierabend
    ha
    ha-ai-usage
    lan-mouse
    mic-state
    mickey
    obs-studio
    screencast
    syncthing
    timewarrior
    touch-keyboard
  )

  local plugin
  for plugin in "${all_plugins[@]}"
  do
    if ! plugin_selected "$plugin"
    then
      continue
    fi
    local pid
    pid="$(panel_id_for "$plugin")"
    if [[ -z "$pid" ]]
    then
      continue
    fi
    info "Capturing panel: ${plugin} (${pid})"
    noctalia msg panel-open "$pid" >/dev/null 2>&1 || true
    # The service polls again once it knows that its panel is open
    sleep 2
    local raw="${WORK_DIR}/frames/${plugin}-panel-raw.png"
    local dst="${repo_root}/plugins/${plugin}/screenshots/panel.png"
    capture_frame "${raw}"
    if ! python3 "${script_dir}/screenshots/compose.py" crop \
      "${raw}" "${dst}" \
      --top-skip "${panel_top_skip}" --pad 0
    then
      err "Failed to crop panel for ${plugin}"
    fi
    noctalia msg panel-close "$pid" >/dev/null 2>&1 || true
    sleep 0.25
  done

  # The small popups that the Home Assistant bar icons open; they start right at the bar
  if plugin_selected ha
  then
    local popup entity
    for popup in lamp:light.office_desk blinds:cover.office_blinds washer:sensor.washer_status camera:camera.front_door
    do
      entity="${popup#*:}"
      popup="${popup%%:*}"
      info "Capturing popup: ha ${popup}"
      noctalia msg panel-open pschmitt/ha:flyout "$entity" >/dev/null 2>&1 || true
      # A camera needs a moment for its first picture
      if [[ "$popup" == camera ]]
      then
        sleep 4
      else
        sleep 1
      fi
      raw="${WORK_DIR}/frames/ha-popup-${popup}-raw.png"
      capture_frame "${raw}"
      if ! python3 "${script_dir}/screenshots/compose.py" crop \
        "${raw}" "${repo_root}/plugins/ha/screenshots/popup-${popup}.png" \
        --top-skip "$(( 52 * OUT_SCALE ))" --pad 0
      then
        err "Failed to crop popup ${popup}"
      fi
      noctalia msg panel-close pschmitt/ha:flyout >/dev/null 2>&1 || true
      sleep 0.25
    done
  fi

  # Pass 2: Individual bar widgets (centered alone on the bar for exact zero-clip crops)
  for plugin in "${all_plugins[@]}"
  do
    if ! plugin_selected "$plugin"
    then
      continue
    fi
    if ! has_bar_widget "$plugin"
    then
      continue
    fi
    info "Capturing bar widget: ${plugin}"
    python3 "${script_dir}/screenshots/setup_mocks.py" \
      --repo-root "${repo_root}" \
      --work-dir "${WORK_DIR}" \
      --ha-port "${ha_port}" \
      --syncthing-port "${st_port}" \
      --bar-widgets "${plugin}" \
      --bar-transparent \
      --config-only
    # Noctalia hot-reloads config.toml via inotify; wait for settle.
    sleep 1.2
    local raw="${WORK_DIR}/frames/${plugin}-bar-raw.png"
    local dst="${repo_root}/plugins/${plugin}/screenshots/bar.png"
    capture_frame "${raw}"
    if ! python3 "${script_dir}/screenshots/compose.py" crop \
      "${raw}" "${dst}" \
      --max-y "${bar_max_y}" --pad 0
    then
      err "Failed to crop bar widget for ${plugin}"
    fi
  done

  # Pass 3: Desktop / lockscreen widgets (feierabend, mickey, lan-mouse, syncthing)
  if plugin_selected "feierabend" || plugin_selected "mickey" ||
    plugin_selected "lan-mouse" || plugin_selected "syncthing"
  then
    info "Capturing desktop/lockscreen widgets"
    touch "${WORK_DIR}/mock-bin/lan-mouse-incoming"
    python3 "${script_dir}/screenshots/setup_mocks.py" \
      --repo-root "${repo_root}" \
      --work-dir "${WORK_DIR}" \
      --ha-port "${ha_port}" \
      --syncthing-port "${st_port}" \
      --bar-widgets "" \
      --desktop-widgets \
      --config-only
    start_noctalia || return 1

    local dw_raw="${WORK_DIR}/frames/desktop-widgets-raw.png"
    capture_frame "${dw_raw}"

    # One widget per cell below the bar (positions: setup_mocks.py)
    local quad_w=$(( 400 * OUT_SCALE ))
    local quad_h=$(( 210 * OUT_SCALE ))
    local top_y=$(( 90 * OUT_SCALE ))
    local entry name file col row quad
    for entry in \
      feierabend:widget:0:0 \
      mickey:lockscreen:1:0 \
      lan-mouse:lockscreen:0:1 \
      syncthing:desktop:1:1
    do
      IFS=: read -r name file col row <<<"$entry"
      if ! plugin_selected "$name"
      then
        continue
      fi
      quad="${WORK_DIR}/frames/q-${name}.png"
      magick "${dw_raw}" \
        -crop "${quad_w}x${quad_h}+$(( col * quad_w ))+$(( top_y + row * quad_h ))" \
        +repage "${quad}"
      if ! python3 "${script_dir}/screenshots/compose.py" crop \
        "${quad}" "${repo_root}/plugins/${name}/screenshots/${file}.png" --pad 0
      then
        err "Failed to crop ${file} widget for ${name}"
      fi
    done
  fi

  stop_noctalia

  if [[ -z "${NO_COMPOSITES:-}" ]]
  then
    info "Building README hero and at-a-glance composites"
    local bar_arg=()
    if [[ -f "${hero_bar_crop}" ]]
    then
      bar_arg=(--bar-strip "${hero_bar_crop}")
    fi
    python3 "${script_dir}/screenshots/compose.py" composites \
      --repo-root "${repo_root}" \
      "${bar_arg[@]}"
  fi

  report_plugin_problems
  info "Done."
}

main() {
  ONLY_LIST=""
  NO_COMPOSITES=""
  OUT_SCALE=2
  OUT_WIDTH=2600
  OUT_HEIGHT=2000
  KEEP_TMP=""
  DEBUG=""

  while [[ -n "${1:-}" ]]
  do
    case "$1" in
      -h|--help)
        usage
        return 0
        ;;
      --only)
        if [[ -z "${2:-}" ]]
        then
          err "Missing value for --only"
          usage >&2
          return 2
        fi
        ONLY_LIST="$2"
        shift 2
        ;;
      --no-composites)
        NO_COMPOSITES=1
        shift
        ;;
      --scale)
        if [[ -z "${2:-}" ]]
        then
          err "Missing value for --scale"
          usage >&2
          return 2
        fi
        OUT_SCALE="$2"
        shift 2
        ;;
      --width)
        if [[ -z "${2:-}" ]]
        then
          err "Missing value for --width"
          usage >&2
          return 2
        fi
        OUT_WIDTH="$2"
        shift 2
        ;;
      --height)
        if [[ -z "${2:-}" ]]
        then
          err "Missing value for --height"
          usage >&2
          return 2
        fi
        OUT_HEIGHT="$2"
        shift 2
        ;;
      --keep-tmp)
        KEEP_TMP=1
        shift
        ;;
      --debug)
        DEBUG=1
        shift
        ;;
      --trace)
        set -x
        shift
        ;;
      *)
        err "Unknown option: $1"
        usage >&2
        return 2
        ;;
    esac
  done

  run_capture
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]
then
  main "$@"
fi

# vim: set ft=sh et ts=2 sw=2 :
