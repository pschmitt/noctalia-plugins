# Touch Keyboard

Bar button to toggle or dismiss the Squeekboard on-screen keyboard.

| Bar |
| --- |
| ![Keyboard icon in the bar.](./screenshots/bar.png) |

## Behavior

- **Left click**: toggle Squeekboard on or off (`toggle`).
- **Right click**: dismiss Squeekboard (`hide`).
- Status polling uses Noctalia's zero-fork `processMatches` check for
  `squeekboard` / `.squeekboard-wr`, so nothing is forked while idle.
- Squeekboard is launched detached via `systemd-run --user --collect --`
  (falling back to `setsid`) so restarting `noctalia.service` does not kill the
  keyboard.
- Toggling or dismissing displays Noctalia's native OSD confirmation.

## Packaging

The Nix derivation (`pkgs/noctalia-touch-keyboard`) wraps `keyboard.sh` with
`glib`, `procps`, `util-linux`, `systemd`, `squeekboard`, and `coreutils` and
substitutes the helper path directly into `service.luau`.
