# Home Assistant

Status and one-click toggle in the Noctalia bar for a small, explicitly chosen set of Home Assistant entities, plus a panel to browse Home Assistant and pick more.

| Bar | Panel |
| --- | --- |
| ![Home Assistant logo, a lamp, a temperature and the washer progress in the bar.](./screenshots/bar.png) | ![Home Assistant panel with grouped lights, a fan, blinds, sensors and a thermostat.](./screenshots/panel.png) |

## Why this exists

The community `pozzoo/hassio` plugin's entity browser asks Home Assistant to render every entity in one `/api/template` call and, when that is rejected, falls back to downloading and decoding the complete `/api/states` response in a single script callback. On a small Home Assistant instance that works fine. On a large one it does not: Home Assistant itself caps template output length and rejects the request, and even when it doesn't, decoding a multi-megabyte JSON response outruns Noctalia's per-callback CPU budget outright and the plugin crashes before it ever becomes usable. Verified against a 7000+ entity instance: both failure modes reproduce, in that order.

This plugin never makes either kind of unbounded request. The bar/status query names only the entities you've configured, however few. The "Add entity" browser pages through Home Assistant's entity list a bounded chunk at a time (see **Advanced: Browser page size**), optionally scoped to one domain, so every single request stays small regardless of how many entities the instance has.

The optional top-level `automations` list watches state transitions for explicitly named entities. It currently supports Home Assistant-style state triggers and the `notify` action, which creates a Noctalia notification. Rules only fire after the initial state snapshot, so loading or restarting the plugin does not replay existing states.

```yaml
automations:
  - alias: Example finished
    trigger:
      - platform: state
        entity_id: binary_sensor.example_done
        to: "on"
    action:
      - service: notify
        data:
          title: Example
          message: "{{ trigger.entity_id }} changed from {{ trigger.from_state.state }} to {{ trigger.to_state.state }}"
```

Notification text accepts `{{ trigger.entity_id }}`, `{{ trigger.from_state.state }}`, and `{{ trigger.to_state.state }}` placeholders. A trigger may omit `from` or `to` to match any state transition; multiple triggers on one automation are combined with OR semantics.

The status query also carries a light's brightness, a fan's speed and a cover's position along with each entity's state, so the bar tooltip and each panel card can show e.g. "on · 62%" or "open · 40%" instead of a bare state word, with no extra request per entity.

## Usage

Add `pschmitt/ha:bar` to a Noctalia bar. By default it shows one icon per configured entity, tinted to reflect its state, with a tooltip listing names and states grouped by section. Set **Bar: Display mode** to **Single icon** for a fixed bar slot instead — the real Home Assistant logo by default, that never grows, shrinks or recolors as entities are added or change state. **Bar: Single icon glyph** swaps that logo for a plain Tabler glyph instead, if you'd rather have that; leave it at its own default (`smart-home`) to keep the logo.

What each bar interaction does is independently configurable -- **Bar: Left/Right/Middle click** and **Bar: Scroll up/down**, each a choice of Open panel, Refresh now, Open Home Assistant, Control entity or Nothing. Defaults: left click opens the panel, right click refreshes, middle click opens Home Assistant, scrolling does nothing. **Control entity** sends the gesture to the entity marked with `bar_target: true` in the layout. Its defaults are toggle on right click and brightness up/down on scroll for lights; play/pause and volume up/down for media players; and toggle and percentage up/down for fans. Add a `bar_actions` mapping to that entity to override a gesture with one of those aliases or a literal Home Assistant `domain.service` name.

**Enable animations** controls visual plugin animations. It is on by default and currently rotates active fans' default propeller icons; custom entity icons remain static.

The panel header shows the real Home Assistant mark, a small connection status line (a colored dot + Connecting…/Connected/Error, with a small external-link button that opens Home Assistant itself in the desktop's default browser -- **Panel: Home Assistant link path**, default `/`, picks what page), an **Edit** button and a settings button. The panel itself has two views:

- **My entities** — the configured list, each entity in its own card, showing its current state and domain-appropriate controls:
  - **Needs attention**: entities that match an `attention` rule of `ha.yaml`, such as an unlocked front door, are shown first, with a button that locks, closes or turns them off. See [Declarative layout and state](#declarative-layout-and-state).
  - **Last used section first**: the panel opens with the section you last controlled something in at the top, expanded. The other sections keep their order, and nothing moves while the panel is open. Turn this off with **Panel: Last used section first**.
  - **Widgets**: lights, thermostats and window coverings are drawn as visual widgets, two or three side by side at the top of their section, when a section has at least two of them. A lamp fills up with its brightness in its own color: drag it up or down, or click the icon to switch it. The mouse wheel over a lamp dims it in 5% steps. The heating dial shows the target and current temperature, with buttons for the target. The blinds hang in a window: drag them to a position; covers without position support open with a click on the upper half and close with a click on the lower half, and a stop button appears while they move. Garage doors, gates and doors, entities with custom `panel_controls`, search results and edit mode keep the plain cards. **Panel: Show visual widgets** turns the widgets off. **Panel: Compact mode** (on by default) makes them slim tiles, two per row, with these changes: a lamp is dragged sideways from anywhere on the tile, and a tap on its icon switches it. Pull window coverings up or down to set a position, or click them to open or close them; the arrows always open or close, and a right-click on them shows the menu. A single widget then becomes a tile too, and cards get less padding.
  - Section headers show small glyphs for the entities in that section that are currently active, with an overflow count when needed.
  - If **Panel: Show entity search** is enabled, the main view has a search bar. While you type, the list shows matching rooms, devices, scenes, rules and sensors, each with its own icon, and chips above the results narrow them to one kind. Terms are fuzzy-matched across names, entity IDs, sections and states. Click a result to open its details, or use its small button to switch it directly. Up/Down selects a result, Enter runs it.
    - **Commands**: a name followed by a value or a verb offers to do it, and shows the state before and after: `desk lamp 40`, `heating 21`, `blinds close`, `turn off fan`. A room's name does it for all its lights: `office 40`, `office off`. Enter runs the first command.
    - **Domains**: prefix a query with a domain and dot to restrict results, for example `light.marr` matches lights whose names or entity IDs contain “marr”, and `light.` lists lights. A colored domain chip marks the active domain qualifier.
    - **Other entities**: Home Assistant is queried live (debounced while typing), and entities that are not in your layout appear below the configured ones (at most 25). Opening one shows the same details and controls as a configured entity, with **Add to dashboard** when you decide to keep it.
    - **Panel: Entity search position** places the search at the top or bottom (the bottom position stays visible while the list scrolls). **Panel: Preserve state between openings** controls whether the search term, section collapse state, and open entity details page survive closing and reopening the panel.
  - **cover** gets a dedicated open/stop/close row instead of a toggle, plus a position slider when Home Assistant reports `current_position`. Favorite positions can be configured per entity with `favorite_positions: [0, 50, 100]` and appear as a segmented shortcut control in the details view.
  - **light** gets a state-aware bulb/bulb-off entity icon and a native stateful on/off switch, plus a brightness slider under the row whenever it's on and Home Assistant reports a brightness (i.e. it's dimmable).
  - Color-capable **lights** show a **Color** button beside their on/off toggle in the list (opening Noctalia's native color picker) and an inline color picker with swatches inside the details view.
  - **fan** gets a propeller/propeller-off entity icon, a plain toggle, and an oscillation toggle whenever Home Assistant reports the `oscillating` attribute; it also gets a speed slider under the row whenever it's on and Home Assistant reports a percentage (i.e. it supports speed control).
  - **lock** gets one state-aware Lock or Unlock button in the entity list. The details view adds the same state-aware button plus an **Open door** button only when Home Assistant reports the lock's optional unlatch capability.
  - **camera** shows its live picture in the details view and in the [popup](#popups), see [Live cameras](#live-cameras).
  - **Habits**: the panel suggests what you usually do around this time, or right after what you just did, see [Habits](#habits).
  - The details view includes the last 24 hours of Home Assistant Activity (the Logbook), showing the newest 50 entries for that entity in a compact timeline grouped by day.
  - Numeric **sensors** (as well as numbers, counters, and any entity with a numeric state) display an interactive 24-hour history line graph in their details view, with current, min, and max values, unit of measurement, and hover/pointer inspection.
  - Sliders only call Home Assistant once dragging ends, not on every intermediate value, so dragging never floods it with requests.
  - The header's **Edit** button switches the whole list into edit mode at once: every card's normal controls (toggle, cover buttons, sliders) hide and a rename (pencil) and remove (trash) button take their place, so there's no risk of nudging a light while trying to rename it. **Done** switches back. Renaming only overrides what this plugin displays; it never touches the entity in Home Assistant.
  - **Add entity** and **Section** appear in the edit footer. **Panel: Hide edit button** removes the header button and disables panel layout editing; it is off by default.
- **Add entity** (via the footer's **+ Add** button) — a search box, independent Domain and Area dropdowns, and paginated results with an Add button per row. Selecting both a domain and an area combines them with AND semantics. Areas come from Home Assistant's own area registry (fetched once when the browser opens). **Load more** fetches another bounded page; it never fetches everything at once.

### Popups

| Lamp | Blinds | Appliance | Camera |
| --- | --- | --- | --- |
| ![Popup with a lamp that fills up to its brightness, and color swatches.](./screenshots/popup-lamp.png) | ![Popup with a window whose blinds are partly down.](./screenshots/popup-blinds.png) | ![Popup with the time a washer has left.](./screenshots/popup-washer.png) | ![Popup with the live picture of a front door camera.](./screenshots/popup-camera.png) |

Click an entity's icon or progress in the bar to open a small popup with only its controls. Click it again to close it, or another icon to switch.

- **Lights**: pull the lamp up and down to dim it, and pick a white tone or a color.
- **Window coverings, thermostats**: the large widgets of the panel. Coverings also get buttons for a few positions (their `favorite_positions`, when set).
- **Fans, media players, locks, switches**: their main controls. Sensors show their value.
- **Cameras**: the live picture.
- **Appliances** (bar items with `widget: progress`): the time left, when it will be done, and the entities listed under `details`.

Icons at the bottom switch to the other devices of the same section, and the ⋮ button opens the details in the panel. **Bar: Popup per icon** turns the popups off, and the click action **Open control entity popup** opens the one of the `bar_target` entity from anywhere on the widget. A key binding can open any of them: `noctalia msg panel-open pschmitt/ha:flyout light.desk_lamp`.

In **Single icon** mode only the entities listed under `bar` have an icon of their own. `widget: icon` adds one without any text:

```yaml
bar:
  - entity_id: light.desk_lamp
    widget: icon
  - entity_id: sensor.washer_status
    widget: progress
    state_template: "{{ states('sensor.washer_time_remaining') }}"
    total_entity_id: sensor.washer_total_time
    state_format: short_duration
    details: [sensor.washer_temperature, sensor.washer_energy]
```

### Live cameras

The picture starts with Home Assistant's picture stream, which often has only one picture a second, and switches to the camera's video (up to 15 pictures a second) a few seconds later when it has one. The video runs a few seconds behind. There is no sound. Nothing is loaded while no camera is on screen.

An `attention` rule can show a camera, for example while somebody is at the door:

```yaml
attention:
  - entity_id: binary_sensor.front_door_person
    state: on
    message: Someone is at the door
    camera: camera.front_door
```

This needs Python 3 and `ffmpeg`; the Nix package brings both.

### Habits

The panel can suggest what you usually do, such as closing the blinds in the evening or turning on a lamp after you close them. A suggestion appears at the top of the panel, at most two at a time, and only when it would change something. Nothing ever runs by itself.

- It learns from Home Assistant's logbook, from changes made by the user your token belongs to. Automations and wall switches do not count.
- It looks at the lights, covers, switches, fans and input booleans of your layout. Something is a habit when you did it on at least 4 days, and on at least 60% of all days, weekdays or weekends, within the same 90 minutes. Two things belong together when they were at most 10 minutes apart at least 60% of the time, on at least 4 days.
- Home Assistant forgets after about 10 days, so the plugin keeps its own list for 8 weeks in `habits.json` in its data directory. Expect the first suggestions after one or two weeks.
- The × hides a suggestion for today, and for good after the third time. Right-click it to hide it for good right away. Delete `habits-hidden.json` in the data directory to get hidden suggestions back.
- **Panel: Suggest habits** turns it off.

### Launcher

Type `/ha` in the Noctalia launcher, followed by a space, to search the same way without opening the panel: `/ha desk lamp`, `/ha office 40`, `/ha blinds close`. Without a search term it lists what needs attention, then the section you used last. Enter does what the result says: it switches a light, starts a scene, runs a command, or opens the entity's details in the panel. Selecting a room lists its devices.

A plain Enter never unlocks a door or opens a garage door or gate; write the command for that (`front door unlock`).

### Declarative layout and state

The base layout is an optional YAML file at
`~/.config/noctalia/ha.yaml`. The plugin-owned state overlay is
`~/.local/state/noctalia/plugins/data/pschmitt/ha/layout.yaml`; it has
precedence over the base, just like Noctalia's `config.toml` and
`settings.toml`. The panel writes only the state overlay, so the declarative
file can be a read-only Home Manager file. Remove the state file to reapply
changes from the base file.

The supported layout is intentionally small and readable:

```yaml
entities:
  - light.example_office_lamp
  - entity_id: sensor.example_status
    state_attr: current_program_guess
  - entity_id: switch.example_pump
    conditions:
      entity: input_boolean.example_mode
      state: "on"
  - entity_id: cover.example_blind
    favorite_positions: [0, 50, 100]
sections:
  - name: Example room
    collapsed: true
    entities:
      - entity_id: light.example_office_lamp
        bar_target: true
  - name: Example garden
    conditions:
      entity: input_boolean.example_mode
      state: "on"
    entities:
      - switch.example_pump
bar:
  - entity_id: sensor.example_washer_state
    widget: progress
    icon: mdi:washing-machine
    state_template: "{{ states('sensor.example_time_remaining') }}"
    total_entity_id: sensor.example_total_time
    total_unit: minutes
  - entity_id: binary_sensor.example_washer_done
    widget: badge
    color: "#ff0000"
    position: top_right
    conditions:
      entity: binary_sensor.example_washer_done
      state: "on"
homeassistant:
  customize:
    light.example_office_lamp:
      friendly_name: Example lamp
      icon: mdi:desk-lamp
```

An entity listed in a section is selected automatically, so the top-level
`entities` list may be omitted when every entity belongs to a section. Set
`bar_target: true` on one configured entity to make it the target for bar
interactions set to **Control entity**. Optional `bar_actions` entries use
`left_click`, `right_click`, `middle_click`, `scroll_up`, and `scroll_down` as
keys; values can be the built-in aliases or a literal `domain.service` name.
Set a value to `none` to disable that gesture. Set
`state_attr` on an entity entry to display one of that entity's Home Assistant
attributes in place of its normal state; the real state remains available for
conditions, coloring, and controls. `state_template` accepts an HA-style Jinja
expression, with or without the surrounding `{{ }}`, and can use functions
such as `states()`, `state_attr()`, and `is_state()`; it replaces `state_attr`
when both are present. The real state remains available for conditions,
coloring, and controls. An entity or section `conditions` block compares
another entity's current state; use `not: true` to invert it. `if` is accepted
as a shorthand alias when reading a hand-written file, but the plugin writes
`conditions`. The condition entity is queried together with the selected
entities, so this remains bounded and does not fetch all of HA. Section-less
entities are shown first, followed by the last used section and the other
sections in file order. `collapsed` is
the initial state for each panel open; clicking a section header changes it
for the current panel session.

The optional top-level `attention` list names what should catch your eye at the
top of the panel. A rule shows its entity while all of its tests match:

```yaml
attention:
  - entity_id: lock.example_front_door
    state: unlocked
    message: Front door is unlocked
  - entity_id: cover.example_garage
    state: closed
    not: true
    for: "00:10:00"
  - entity_id: sensor.example_freezer_temperature
    above: -15
```

`state` takes one state or a list such as `[open, opening]`, and `not: true`
inverts it. `above` and `below` compare a numeric state. `for` (`HH:MM:SS`,
`MM:SS` or seconds) waits until the state has been unchanged for that long; it
needs `state`. `message` replaces the entity's name. The entity does not have to
be part of the panel. Matching entities that belong to a section also stay there.
Locks, covers, lights, switches and fans get a button that locks, closes or turns
them off; nothing can be unlocked or opened from here by accident. The rules are
always read from `~/.config/noctalia/ha.yaml`, also when the panel has saved a
layout of its own.

The optional top-level `bar` list defines dedicated status widgets independently
of the panel entity list. Each item names an `entity_id`, may include a
`conditions` block and `state_template`, and chooses `widget: text` (glyph plus
display value) or `widget: progress` (glyph, a progress strip, and the display
value). For progress calculated from a remaining value, set `total_entity_id`
to another HA entity; its state and unit are queried automatically. `total_unit`
can override that entity's unit when it has none. A numeric value without a
unit is treated as seconds. `state_format: short_duration` displays clock-like
durations as compact values such as `4m` or `1h 20m`; omit it to keep the raw
state. `state_template` also accepts Home Assistant Jinja filters for custom
formats.

`widget: badge` overlays a dot on the Home Assistant logo; `color` accepts a
hex color and `position` is `top_left`, `top_right`, `bottom_left`, or
`bottom_right`. The badge stays off while its conditions do not match. The
default dot size matches the notification badge. `icon` accepts a Tabler name
or an HA `mdi:` name. Top-level `bar_icon` optionally replaces the main icon in
single-icon mode; when a badge is configured, its HA logo remains the badge
anchor, and the custom icon is used while the badge is inactive. Bar entities
and condition entities are included in the bounded status request
automatically.
In Single icon mode, `bar_dynamic_widgets_first` puts configured dynamic
status widgets before the main icon; it defaults to `false` to keep the icon
first.

Panel controls can be customized for an entire domain, or overridden for one
entity. Entity-level `panel_controls` always wins over the matching
`customization.<domain>.panel_controls`, including an empty list to hide the
primary controls. Each control may be a literal `domain.service` string or a
mapping with a service, glyph, tooltip, and optional JSON service data:

```yaml
customization:
  lock:
    panel_controls:
      - service: lock.open
        glyph: door-enter
        tooltip: Open door
      - service: lock.lock
        glyph: lock
        tooltip: Lock
entities:
  - entity_id: lock.front_door
    panel_controls:
      - service: lock.open
        glyph: door-enter
        tooltip: Open door
```

This is not limited to locks: any configured Home Assistant service can be
used, and the same override applies in the list and details views. Built-in
domain controls remain the fallback when no customization is configured;
capability checks apply to those defaults (for example, the default Open door
button is shown only for locks that advertise the unlatch feature).

In edit mode, drag an entity by its grip to reorder it or move it between a
section and the section-less list; the up/down and move buttons remain as a
keyboard-friendly fallback. Drag section headers to reorder categories, or
use their up/down controls. Section headers also expose a rename action. The
**Section** button creates a new named section; it can start empty, after
which entities can be dragged into it.
These edits are written to the state overlay, leaving a Home Manager-managed
`ha.yaml` unchanged.

Click an entity card outside edit mode to open its details view. The details
header repeats the entity's friendly state summary from the main view as a
subtitle. Its external-link button opens the same entity in Home Assistant
using its `more-info-entity-id` deep link. It fetches
that entity from Home Assistant and shows its actual state, last-changed and
last-updated timestamps, plus its attributes. Below that, a Related entities card lists the
other entities on the same device and the automations, scripts, scenes and
groups that reference the entity; selecting one opens its details, and the
back button then returns to the previous entity's details before going back
to the list. Home
Assistant only exposes those references through its websocket
`search/related` command, so the bundled stdlib-only `search-related.py`
helper (requires `python3`) runs that search, reading the configured
server and token files itself. Without it, only same-device entities are
listed. While the view is open, details
are refreshed every two seconds and again immediately after a control call, so
the displayed state follows interactions without leaving the page. Attribute
values are bounded for display; double-click any displayed value to copy its
full value to the clipboard. The view never requests the full HA state list.
Controllable entities also show their controls there: media players
include play/pause, mute, power, and a volume slider, while lights, fans, and
covers expose their corresponding controls. Read-only entities only show
their details.

Cameras show their live picture there. Until the first one arrives, you see
Home Assistant's latest snapshot. **Open in player** plays the stream in `mpv`,
or in VLC.

Media-player cards additionally show play/pause, mute, power, and volume
controls. The power button uses Home Assistant's generic toggle service. The
status subtitle includes the current track and artist when Home Assistant
provides them. A media-player entity may also set `remote: remote.example` in
the layout; its details view then shows a D-pad with Up/Down/Left/Right, OK,
Home, and Back buttons, sent through Home Assistant's `remote.send_command`.

Aliases and icon overrides use Home Assistant's familiar
`homeassistant.customize` syntax and are applied only to this plugin's
display; the plugin does not modify Home Assistant. Noctalia renders Tabler
glyphs, so the plugin translates common `mdi:` names to their closest Tabler
equivalent (for example, `mdi:washing-machine` becomes `wash-machine` and
`mdi:desk-lamp` becomes `lamp`). Unknown MDI names have their prefix removed
and are passed through as a glyph name. The older temporary `labels:` mapping
is still accepted when reading an existing file.

The plugin ID is `pschmitt/ha`; existing `pschmitt/hassio` state is not
migrated as part of the rename.

`server_file` and `token_file` point to files containing the Home Assistant URL and a long-lived access token, read only at request time — the same sops-nix runtime secret pattern `pschmitt/ha-ai-usage` uses, and in practice the same secret files.

The plain toggle button calls Home Assistant's generic `homeassistant.toggle` service, which covers every domain the panel offers one for. Covers, locks, light brightness/color, fan speed/oscillation call their own domain-specific services (`cover.open_cover`/`close_cover`/`stop_cover`, `lock.lock`/`unlock`/`open`, `light.turn_on` with `brightness`/`rgb_color`, `fan.set_percentage`/`oscillate`) instead. The lock's Open door button is gated by Home Assistant's `supported_features` capability mask, so locks without unlatching support never expose or call that action.

`assets/home-assistant-icon.png` is Home Assistant's own icon mark, from the project's [home-assistant/brands](https://github.com/home-assistant/brands) repo (`core_integrations/_homeassistant/icon@2x.png`) -- the same repo every third-party Home Assistant integration and companion app sources its branding from.
