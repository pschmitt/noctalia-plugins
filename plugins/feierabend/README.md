# Feierabend Countdown

Lockscreen and bar indicator for the shutdown countdown armed by
`zhj feierabend countdown-start`
(`~/.config/zsh/plugins/local/homeassistant.zsh`, triggered by the
go-hass-agent "Feierabend Start" button or `zhj feierabend start`).

| Bar | Lock screen |
| --- | --- |
| ![Beer glass and 42s left in the bar.](./screenshots/bar.png) | ![Lock screen widget reading 42s before Feierabend.](./screenshots/widget.png) |

The countdown script writes the remaining seconds as plain text to a state
file (`~/.local/state/feierabend-countdown` by default) once a second while
armed, and removes it on stop/abort or once it reaches zero and hands off to
`sudo shutdown -h now`. Transient events are written to a separate event file
(`~/.local/state/feierabend-event` by default): cancellation shows
"🥲 Feierabend aborted!" and completion shows "🍻 FEIERABEND achieved" briefly
before the event is cleared, also surfacing a native Noctalia OSD toast.

External scripts can also push updates directly over IPC without waiting for
the poll interval:

```sh
noctalia msg plugin pschmitt/feierabend:poller countdown 120
noctalia msg plugin pschmitt/feierabend:poller cancelled
noctalia msg plugin pschmitt/feierabend:poller achieved
noctalia msg plugin pschmitt/feierabend:poller clear
```

Ported from the old hyprlock label
(`cmd[update:1000] cat ~/.local/state/feierabend-countdown`,
`home-manager/gui/hyprland/services/hyprlock.nix` in nixos-config) after
Noctalia replaced hyprlock as the session locker.

## Settings

- `state_file` — path to the countdown's state file.
- `event_file` — path to the short-lived `cancelled`/`achieved` event file.
- `poll_interval` — how often to re-read it, in seconds.
- `text_template` — shown while armed; `{seconds}` is substituted.
- `text_color` — a Noctalia color role (e.g. `error`) or a hex color.
- `font_size` — text size, in pixels (lockscreen widget).

## Entries

- `[[desktop_widget]] id = "lockscreen"` — reference as
  `pschmitt/feierabend:lockscreen` in a `lockscreen_widgets.widget` entry.
- `[[widget]] id = "bar"` — reference as `pschmitt/feierabend:bar` in a bar
  layout; stays hidden when no countdown or event is active.
