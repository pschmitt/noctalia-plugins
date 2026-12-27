#!/usr/bin/env bash

usage() {
  printf 'Usage: %s [status|toggle|show|hide]\n' "$(basename "$0")"
}

is_running() {
  local pattern="$1"
  pgrep -u "$UID" -x "$pattern" >/dev/null
}

wait_for_state() {
  local pattern="$1"
  local want_running="$2"
  local attempt=0
  while (( attempt < 20 ))
  do
    if [[ "$want_running" == true ]]
    then
      is_running "$pattern" && return 0
    else
      is_running "$pattern" || return 0
    fi
    sleep 0.05
    attempt=$((attempt + 1))
  done
  if [[ "$want_running" == true ]]
  then
    is_running "$pattern"
  elif is_running "$pattern"
  then
    return 1
  else
    return 0
  fi
}

launch_squeekboard() {
  if command -v systemd-run >/dev/null 2>&1
  then
    systemd-run --user --collect -- squeekboard >/dev/null 2>&1 && return 0
  fi
  setsid squeekboard </dev/null >/dev/null 2>&1 &
}

main() {
  local schema=org.gnome.desktop.a11y.applications
  local key=screen-keyboard-enabled
  local action="${1:-toggle}"
  local pattern='^(squeekboard|\.squeekboard-wr)$'
  case "$action" in
    -h|--help) usage; return 0 ;;
    status|toggle|show|hide) ;;
    *) usage >&2; return 2 ;;
  esac
  # Include Nix's truncated wrapped process name; never match command lines.
  if [[ "$action" == toggle ]]
  then
    if is_running "$pattern"
    then
      action=hide
    else
      action=show
    fi
  fi
  case "$action" in
    show)
      gsettings set "$schema" "$key" true || return 1
      if ! is_running "$pattern"
      then
        launch_squeekboard || return 1
        wait_for_state "$pattern" true || return 1
      fi
      ;;
    hide)
      gsettings set "$schema" "$key" false || return 1
      local rc=0
      pkill -u "$UID" -x "$pattern" || rc=$?
      if (( rc != 0 && rc != 1 ))
      then
        return 1
      fi
      wait_for_state "$pattern" false || true
      ;;
  esac
  if is_running "$pattern"
  then
    printf 'enabled\n'
  else
    printf 'disabled\n'
  fi
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]
then
  main "$@"
fi

# vim: set ft=sh et ts=2 sw=2 :
