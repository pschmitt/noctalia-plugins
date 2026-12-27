# Noctalia plugins

[![circus](https://build.brkn.lol/badge/noctalia-plugins.svg)](https://build.brkn.lol/badge/noctalia-plugins)

![Noctalia plugins interface screenshot](./assets/noctalia-plugins-hero.png)

Personal [Noctalia](https://github.com/noctalia-dev/noctalia) plugins by
[@pschmitt](https://github.com/pschmitt), packaged as a Nix flake.

## Plugins

| Plugin | Description |
| --- | --- |
| [`pschmitt/battery-icon`](./plugins/battery-icon) | Android-inspired battery indicator with percentage, charging state, optional sounds, and configurable power controls. |
| [`pschmitt/duo-status`](./plugins/duo-status) | iPhone Duo-inspired circular battery & Wi-Fi indicator with power profiles and inline Wi-Fi switcher. |
| [`pschmitt/fan-control`](./plugins/fan-control) | Fan RPM indicator with manual speed control and a load-average panel. |
| [`pschmitt/feierabend`](./plugins/feierabend) | End-of-workday reminder and status widget. |
| [`pschmitt/ha-ai-usage`](./plugins/ha-ai-usage) | Dynamically discovered AI plan quotas (Claude, Codex, Copilot, Gemini) sourced from Home Assistant. |
| [`pschmitt/ha`](./plugins/ha) | Status, controls, search and launcher provider for a chosen handful of Home Assistant entities, scoped and paginated so it works on large instances. |
| [`pschmitt/lan-mouse`](./plugins/lan-mouse) | Lan Mouse peer controls, service status, and a lockscreen input recovery action. |
| [`pschmitt/mic-state`](./plugins/mic-state) | Native-style microphone indicator that tracks the RNNoise voice source separately from the meeting mix. |
| [`pschmitt/mickey`](./plugins/mickey) | Mickey input destination and recall controls on the lock screen. |
| [`pschmitt/obs-studio`](./plugins/obs-studio) | Current scene, recording/streaming/virtual-camera status, a scene switcher panel, and configurable quick actions for OBS Studio (via obs-cli and host-configured commands). |
| [`pschmitt/screencast`](./plugins/screencast) | Red `REC` indicator while a portal screencast is active. |
| [`pschmitt/syncthing`](./plugins/syncthing) | Syncthing status, controls, launcher provider, shortcut, and desktop widget. |
| [`pschmitt/timewarrior`](./plugins/timewarrior) | Current Timewarrior task duration and detail panel. |
| [`pschmitt/touch-keyboard`](./plugins/touch-keyboard) | Touch-friendly on-screen keyboard toggle for Squeekboard. |

The detail panels, as actually rendered:

![Grid of plugin detail panels.](./assets/plugins-at-a-glance.png)

## Development

Run `nix flake check` to validate every plugin. It checks Noctalia's plugin
settings lint, TOML manifests, translation JSON, screenshot image integrity,
and the packaged plugin set. GitHub Actions runs it on pushes and pull
requests.

`nix run .#screenshots` regenerates every screenshot in this repository. It
starts Noctalia in a headless Wayland session with mocked services and made-up
data, so it needs no running desktop and shows nothing personal. It ends with a
list of the plugin problems Noctalia logged. Use `--only ha,syncthing` for some
plugins and `--help` for the other options.

## Nix usage

Add the flake input and make it follow your existing `nixpkgs`:

```nix
noctalia-plugins = {
  url = "github:pschmitt/noctalia-plugins";
  inputs.nixpkgs.follows = "nixpkgs";
};
```

The flake exposes the individual packages under
`packages.${system}.noctalia-<name>`. Point Noctalia plugin sources at the
package's `share/noctalia-plugins` directory, for example:

```nix
let
  noctaliaPlugins = inputs.noctalia-plugins.packages.${pkgs.stdenv.hostPlatform.system};
in
{
  programs.noctalia.settings.plugins.source = [
    {
      name = "pschmitt-syncthing";
      kind = "path";
      location = "${noctaliaPlugins.noctalia-syncthing}/share/noctalia-plugins";
      enabled = true;
    }
  ];
}
```

### Timewarrior requirement

`pschmitt/timewarrior` requires the `timew` executable from
[Timewarrior](https://timewarrior.net/) on Noctalia's service `PATH`. Its
manifest declares that CLI requirement, and the plugin calls `timew export`
directly through Noctalia's argument-array API. It parses the JSON export with
`noctalia.json`, so it has no jq dependency and no companion Nix helper.

For Nix/Home Manager, install `pkgs.timewarrior` for the user running
Noctalia.

## License and attribution

This repository is licensed under GPL-3.0-or-later; see [LICENSE](./LICENSE).

`plugins/syncthing` is a fork of Marco Ziliani's `rylos/syncthing` plugin from
[noctalia-dev/community-plugins](https://github.com/noctalia-dev/community-plugins/tree/main/syncthing).
Its upstream `plugin.toml` declares the code MIT-licensed. The original MIT
notice is retained in [LICENSES/MIT.txt](./LICENSES/MIT.txt) and the fork's
[NOTICE](./plugins/syncthing/NOTICE). The GPL applies to this collection and
its pschmitt-authored changes without removing the upstream MIT permissions.

The other plugins are original ports or implementations maintained here. See
individual plugin manifests for their runtime dependencies and metadata.
