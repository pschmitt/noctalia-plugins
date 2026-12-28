# Home Assistant AI Usage

Home Assistant-backed AI plan usage for the Noctalia bar and an attached detail panel. It reads the quota entities that Home Assistant already collects, so the desktop does not need separate provider CLIs, OAuth stores, or direct API calls.

| Bar | Panel |
| --- | --- |
| ![Claude, Codex and Copilot icons, each with a usage bar.](./screenshots/bar.png) | ![Usage panel with Claude, Codex, GitHub Copilot and Google Antigravity quotas and reset times.](./screenshots/panel.png) |

## Discovery

The plugin first reads Home Assistant's integration registry and recognises loaded instances of Claude Usage, OpenAI Usage Monitor (Codex), GitHub Copilot Usage, and Google Antigravity Usage. It then asks Home Assistant only for the correct active metrics for those integrations; it never downloads the complete state registry. Disabled integrations and unavailable entities are ignored automatically.

There is no user-maintained provider or sensor list. Each supported integration has its own appropriate metric and reset handling, while labels and icons come directly from Home Assistant. Codex's manually redeemable rate-limit resets ("banked resets") are also surfaced on its panel card when the underlying entity reports any as available, along with the soonest expiry.

## Broken integrations

When an account stops reporting, the bar shows a red warning triangle (with a count if more than one is affected) and the panel lists each affected account above the cards, with a button to open the integration's page in Home Assistant (it shows a pending re-authentication as well as setup errors; the plugin cannot see whether a Repairs issue exists). Since the Repairs list and re-auth flows are only on HA's websocket API, the plugin detects the problem from what the REST API and templates show:

- a config entry that is not loaded (`setup_error`, `migration_error`, `failed_unload`, or stuck in `not_loaded` / `setup_retry` for more than 5 minutes so HA restarts and integration reloads do not trigger false alerts), shown with HA's reason;
- a loaded config entry none of whose entities has a value for more than 10 minutes (shorter gaps happen after every HA restart). This is what an expired key or token looks like (`ConfigEntryAuthFailed`): HA keeps the entry loaded, raises a re-authentication repair and every sensor becomes unavailable.

Disabled config entries are ignored.

## Usage

Add `pschmitt/ha-ai-usage:bar` to a Noctalia bar. Left click opens the attached panel; right click refreshes Home Assistant data immediately. Set **Bar: Display mode** to **Icon(s) only** for the requested compact mode: the bar shows only discovered metric icons while retaining the tooltip, refresh action, and full detail panel.

Settings are prefixed by what they affect -- **Connection:** (server/token/refresh), **Bar:** (bar-widget-only), **Panel:** (popup-panel-only), or **Shared:** (both) -- so it's clear at a glance which surface a given toggle changes.

`server_file` and `token_file` point to files containing the Home Assistant URL and a long-lived access token. They are read only at request time and are supplied by sops-nix runtime secret files here.

The panel header's link icon opens `server_file`'s URL plus **Panel: Home Assistant link path** (default `/`) in the desktop's default browser — point it at a dashboard, e.g. `/mi-casa/data#ai-quotas`.

Enable **Panel: Compact mode** to fit more providers in the same panel height: smaller rings, tighter card padding/spacing/fonts -- pace, the relative reset countdown, and the absolute reset time all stay. Codex's banked reset count and next expiry remain beside its name. Disable **Panel: Show all metrics** to drop each card down to just its headline session/weekly windows (or its promoted primary quota for a category-only provider like Copilot), hiding Copilot's Chat/Completions rows.

**Panel: Metric columns** controls whether metrics stay on separate wide rows (`1`, the default) or use two balanced widgets per row (`2`) in both compact and regular modes. A final unmatched metric in two-column mode remains narrow instead of stretching across the card.

**Panel: Cards** works like **Bar: Cards** -- the same comma-separated, case-insensitive account-fragment matching -- but independently filters and orders the popup panel instead of the bar, and defaults to empty (every card, unreordered). Order matters: `Codex, Pro` puts the Codex card first even though the panel's own provider-then-label sort would otherwise put a Claude Pro card ahead of it.

**Shared: Card icon colors** (`card_icon_colors`) maps case-insensitive card name fragments (such as `Work`, `Pro`, or `Codex`, longest matching fragment wins) to hex colors (`#af87ff` or `af87ff`) to tint provider logos consistently across both the bar and panel. Monochrome SVG logos (Claude, and Antigravity when explicitly overridden) are recolored as cached vector SVGs in the plugin data directory; glyph-based providers (Codex, Copilot) also accept Noctalia palette role names.

Set **Bar: Quota window** to **Both (stacked)** to show the 5h/session and weekly bars together, one above the other, instead of picking a single window. A card with only category quotas (Copilot) still shows one bar, not the same number duplicated twice.

Set **Bar: Metric** (`bar_metric_mode`) to **Usage pace** to display pace instead of raw quota usage in the bar. Pace comes from Home Assistant's `*_pace` sensors (percentage points ahead of or behind a flat linear schedule); because Home Assistant only publishes pace for weekly and monthly/category quotas, `5h / session` and `Both (stacked)` automatically fall back to a single weekly pace row per card. Enable **Bar: Show progress bar** for a center-zero diverging bar (center tick = `0%`, filling left for under budget and right for over budget, scaled to `±50%`), **Bar: Show percentage** for a compact signed percentage (`-23%`, `+11%`, `0%`), or both together.

The default bar is deliberately compact: glyphs plus progress bars, with values and labels kept in the tooltip and panel. The tooltip is the at-a-glance view and ignores **Bar: Cards**, **Bar: Metric limit** and **Bar: Quota window** entirely: it lists every discovered account with one short line per headline quota (`Weekly 21%`) — each account's fixed-length session/weekly windows (including Antigravity's Gemini, 3P, and Argon buckets), never Copilot's per-category counters, and falling back to the primary quota for providers that expose no time window at all. Lines are kept narrow on purpose — the tooltip ellipsizes wide values — so reset times stay in the panel.

What the bar shows is configured plugin-wide (Settings -> Plugins -> Home Assistant AI Usage), not per bar instance: **Bar: Quota window** picks 5h/session, weekly or both, **Bar: Cards** filters which discovered accounts appear, and **Bar: Metric limit**, **Bar: Display mode**, names, percentages, reset text, and used-versus-remaining labels round it out. Only the bar's pixel geometry (**Bar: Icon size**, progress width/height, spacing) stays a per-widget setting. That split is deliberate: on a declaratively managed Noctalia these keys must be settable from `plugin_settings."pschmitt/ha-ai-usage"`, which per-widget settings are not.

Reset times support relative countdowns and three configurable local-date formats.

## Network and privacy

On each refresh (every 60 seconds by default), the service queries Home Assistant's config-entry list once per supported integration domain (`GET /api/config/config_entries/entry?domain=...`) to discover loaded and faulted instances, followed by one authenticated `POST /api/template` request for the active quota metrics. Home Assistant filters the active metric set server-side before returning it, and no provider endpoint is contacted from the desktop. The data remains in Noctalia's in-memory plugin state and is not written to disk.

## IPC

```sh
noctalia msg plugin pschmitt/ha-ai-usage:poller all refresh
```

## The reset-countdown rings

Each card's countdown ring is rendered with Noctalia's native GPU `ui.ring` control, warming up from the normal color through the warning and critical bands as the quota window approaches its reset. No ring images are generated or cached on disk.
