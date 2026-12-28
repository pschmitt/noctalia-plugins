--!nonstrict

-- The small popup of one bar icon: only the control of that entity, or the
-- progress of an appliance. The bar says which entity through "ha.flyout".

local shared = require("./shared.luau")
local widgets = require("./widgets.luau")
local levels = require("./levels.luau")

-- 320 minus the host's margin on both sides.
local WIDTH = 292
local PENDING_TIMEOUT_MS = 5000
local HOLD_MS = 4000
local REFRESH_MS = 10000
local REQUEST_MS = 3000
local MAX_ROOM_ICONS = 7

local open = false
local entityId = nil
local status = {}
local layout = {}
local renderPending = false
local pending = nil -- { entityId, checked, action, state, since }
local chosenColor = nil -- { entityId, id, since }
local held = {} -- slider values by key: { value, given, dragging, since }
local lastRefreshAt = 0
local commandSerial = 0
local render

local function requestRender()
  if not open or renderPending then return end
  renderPending = true
  panel.setNeedsFrameTick(true)
end

local function sendCommand(command)
  commandSerial += 1
  command.n = tostring(noctalia.nowMs()) .. "-flyout-" .. tostring(commandSerial)
  noctalia.state.set("ha.command", command)
end

levels.setup(sendCommand, requestRender)
widgets.camera.setup("popup", requestRender)

local function barItem()
  for _, item in ipairs(status.bar_items or {}) do
    if item.entity_id == entityId then return item end
  end
  return nil
end

local function findRow(id)
  for _, row in ipairs(status.entities or {}) do
    if row.entity_id == id then return row end
  end
  local item = id == entityId and barItem() or nil
  return item and item.row or nil
end

local function sectionOf(id)
  for _, section in ipairs(layout.sections or {}) do
    if table.find(section.entities or {}, id) then return section end
  end
  return nil
end

local function show(id)
  if id == entityId then return end
  levels.sendDelayed(true)
  levels.clearAll()
  entityId = id
  pending = nil
  chosenColor = nil
  held = {}
  if open then noctalia.state.set("ha.flyout_open", id) end
  requestRender()
end

local function openDetails()
  noctalia.state.set("ha.open_entity", { entity_id = entityId, at = noctalia.nowMs() })
  noctalia.togglePanel("pschmitt/ha:panel")
end

local function beginPending(row, opts)
  pending = { entityId = row.entity_id, checked = opts.checked, action = opts.action, state = row.state, position = row.position, muted = row.volume_muted, since = noctalia.nowMs() }
  requestRender()
end

-- ── Parts ────────────────────────────────────────────────────────────────────

local function caption(text)
  return ui.label({ text = text, fontSize = 12, color = "on_surface/0.78", maxLines = 1 })
end

-- "rinse_hold" and "AutoKeepWarm" are how integrations name their states.
local function readable(state)
  local text = tostring(state or ""):gsub("_", " "):gsub("(%l)(%u)", "%1 %2"):lower()
  return (text:gsub("^%l", string.upper))
end

local function header(row, glyph, color, subtitle)
  return ui.row({ key = "head", align = "center", gap = 10 }, {
    ui.glyph({ name = glyph, size = 20, color = color }),
    ui.column({ flexGrow = 1, gap = 0 }, {
      ui.label({ text = row.name or row.entity_id, fontSize = 14, fontWeight = "semibold", maxLines = 1 }),
      caption(subtitle),
    }),
    ui.button({ glyph = "dots-vertical", variant = "ghost", controlSize = "sm", tooltip = "Details", onClick = openDetails }),
  })
end

local function plainHeader(row)
  return header(row, widgets.search.glyph(row), shared.iconColor(row), shared.statusText(row))
end

local function actionButton(row, spec)
  local busy = pending ~= nil and pending.action == spec.id
  return ui.button({
    key = "action-" .. spec.id,
    glyph = busy and spec.glyph and "hourglass" or spec.glyph,
    text = spec.text,
    tooltip = spec.tooltip,
    variant = spec.primary and "primary" or "default",
    flexGrow = 1,
    height = 36,
    enabled = not busy and not shared.isUnavailable(row.state),
    onClick = function()
      beginPending(row, { action = spec.id, checked = spec.checked })
      sendCommand(spec.command)
    end,
  })
end

local function actionRow(row, specs)
  local buttons = {}
  for _, spec in ipairs(specs) do buttons[#buttons + 1] = actionButton(row, spec) end
  return ui.row({ key = "actions", gap = 6 }, buttons)
end

local function percentSlider(key, glyph, actual, commit)
  local hold = held[key]
  if hold == nil then
    hold = { since = 0 }
    held[key] = hold
  end
  local fresh = hold.value ~= nil and (hold.dragging or noctalia.nowMs() - hold.since < HOLD_MS)
  local value = fresh and hold.value or math.floor((actual or 0) + 0.5)
  hold.given = value
  return ui.row({ key = "slider-" .. key, align = "center", gap = 10 }, {
    ui.glyph({ name = glyph, size = 16, color = "on_surface_variant" }),
    ui.slider({
      min = 0,
      max = 100,
      step = 1,
      value = value,
      onChange = function(nextValue)
        local number = tonumber(nextValue)
        -- The host reports values set by a render as well.
        if number == nil or number == hold.given then return end
        hold.value = number
        hold.dragging = true
        requestRender()
      end,
      onDragEnd = function()
        if not hold.dragging then return end
        hold.dragging = false
        hold.since = noctalia.nowMs()
        commit(hold.value)
        requestRender()
      end,
    }),
    ui.label({ text = tostring(math.floor(value + 0.5)) .. "%", width = 40, fontSize = 13, fontWeight = "semibold" }),
  })
end

-- ── Lights ───────────────────────────────────────────────────────────────────

local WHITES = {
  { id = "warm", name = "Warm", kelvin = 2700, hex = "#ffb870" },
  { id = "neutral", name = "Neutral", kelvin = 4000, hex = "#ffe3bd" },
  { id = "daylight", name = "Daylight", kelvin = 6000, hex = "#f1f4ff" },
}
local COLORS = {
  { id = "rose", name = "Rose", hex = "#ff6f91" },
  { id = "violet", name = "Violet", hex = "#a46bff" },
  { id = "blue", name = "Blue", hex = "#4f7dff" },
  { id = "green", name = "Green", hex = "#4fd68a" },
}

local function rgbOf(hex)
  local red, green, blue = tostring(hex):match("^#(%x%x)(%x%x)(%x%x)")
  if red == nil then return nil end
  return { tonumber(red, 16), tonumber(green, 16), tonumber(blue, 16) }
end

local function lightModes(row)
  local color, white = false, false
  for mode in tostring(row.supported_color_modes or ""):gmatch("[^,%s]+") do
    if mode == "color_temp" then
      white = true
    elseif mode == "hs" or mode == "xy" or mode == "rgb" or mode == "rgbw" or mode == "rgbww" then
      color = true
    end
  end
  return color, white
end

local function isCurrentColor(row, swatch)
  if chosenColor ~= nil and noctalia.nowMs() - chosenColor.since < HOLD_MS then return chosenColor.id == swatch.id end
  if not shared.isOn(row.state) then return false end
  local kelvin = tonumber(row.color_temp_kelvin)
  if swatch.kelvin ~= nil and kelvin ~= nil then return math.abs(kelvin - swatch.kelvin) < 250 end
  if kelvin ~= nil or row.rgb == nil then return false end
  local rgb = rgbOf(swatch.hex)
  return math.abs(rgb[1] - row.rgb) + math.abs(rgb[2] - (row.rgb_g or 0)) + math.abs(rgb[3] - (row.rgb_b or 0)) < 45
end

local function colorRow(row)
  local hasColor, hasWhite = lightModes(row)
  if shared.isUnavailable(row.state) or not (hasColor or hasWhite) then return nil end
  local swatches = {}
  local function add(swatch, command)
    local current = isCurrentColor(row, swatch)
    -- The ring needs a gap to be visible next to its own color.
    swatches[#swatches + 1] = ui.row({
      key = "swatch-" .. swatch.id,
      width = 32,
      height = 32,
      radius = 16,
      align = "center",
      justify = "center",
      border = current and "on_surface" or "outline_variant/0",
      borderWidth = 2,
      tooltip = swatch.name,
      onClick = function()
        chosenColor = { id = swatch.id, since = noctalia.nowMs() }
        sendCommand(command)
        requestRender()
      end,
    }, { ui.box({ width = 24, height = 24, radius = 12, fill = swatch.hex }) })
  end
  local minimum = tonumber(row.min_color_temp_kelvin) or 2000
  local maximum = tonumber(row.max_color_temp_kelvin) or 6500
  for _, swatch in ipairs(WHITES) do
    if hasWhite then
      add(swatch, { action = "set_color_temperature", entity_id = row.entity_id, value = math.max(minimum, math.min(maximum, swatch.kelvin)) })
    else
      add(swatch, { action = "set_color", entity_id = row.entity_id, color = rgbOf(swatch.hex) })
    end
  end
  if hasColor then
    for _, swatch in ipairs(COLORS) do
      add(swatch, { action = "set_color", entity_id = row.entity_id, color = rgbOf(swatch.hex) })
    end
    local id = row.entity_id
    local current = row.rgb and string.format("#%02x%02x%02x", row.rgb, row.rgb_g or 0, row.rgb_b or 0) or "#ffffff"
    swatches[#swatches + 1] = ui.button({
      key = "swatch-more",
      glyph = "palette",
      variant = "ghost",
      width = 32,
      height = 32,
      tooltip = "Other color",
      onClick = function()
        noctalia.openColorPicker(current, function(color)
          local rgb = rgbOf(color)
          if rgb then sendCommand({ action = "set_color", entity_id = id, color = rgb }) end
        end)
      end,
    })
  end
  return ui.row({ key = "colors", align = "center", justify = hasColor and "space_between" or "center", gap = hasColor and 0 or 12 }, swatches)
end

-- ── Views by domain ──────────────────────────────────────────────────────────

-- The large lamp, dial or window of the main panel.
local function tileView(row)
  local current = pending
  return levels.widget(row, WIDTH, {
    key = "tile-" .. row.entity_id,
    pending = current,
    busyGlyph = current ~= nil and "hourglass" or nil,
    beginPending = function(opts) beginPending(row, opts) end,
    send = sendCommand,
    openDetails = openDetails,
    openMenu = openDetails,
  })
end

local function positionRow(row)
  if not widgets.coverHasPosition(row) or shared.isUnavailable(row.state) then return nil end
  local favorites = type(row.favorite_positions) == "table" and #row.favorite_positions > 0 and row.favorite_positions or { 25, 50, 75 }
  local specs = { { id = "cover:close", glyph = "chevron-down", tooltip = "Close", command = { action = "cover", entity_id = row.entity_id, command = "close" } } }
  for index, position in ipairs(favorites) do
    if index > 3 then break end
    specs[#specs + 1] = {
      id = "position:" .. tostring(position),
      text = tostring(position) .. "%",
      command = { action = "set_cover_position", entity_id = row.entity_id, value = position },
    }
  end
  specs[#specs + 1] = { id = "cover:open", glyph = "chevron-up", tooltip = "Open", command = { action = "cover", entity_id = row.entity_id, command = "open" } }
  return actionRow(row, specs)
end

local function mediaView(row)
  local id = row.entity_id
  local nodes = { header(row, widgets.search.glyph(row), shared.iconColor(row), readable(row.state)) }
  if (row.media_title or "") ~= "" then
    nodes[#nodes + 1] = ui.column({ key = "media", gap = 1 }, {
      ui.label({ text = row.media_title, fontSize = 14, fontWeight = "semibold", maxLines = 2 }),
      (row.media_artist or "") ~= "" and caption(row.media_artist) or nil,
    })
  end
  local playing = row.state == "playing"
  if row.state == "off" or row.state == "standby" then
    nodes[#nodes + 1] = actionRow(row, { { id = "power", glyph = "power", text = "Turn on", primary = true, command = { action = "media", entity_id = id, command = "power" } } })
    return nodes
  end
  nodes[#nodes + 1] = actionRow(row, {
    { id = "play", glyph = playing and "player-pause" or "player-play", tooltip = playing and "Pause" or "Play", primary = true, command = { action = "media", entity_id = id, command = "play_pause" } },
    { id = "mute", glyph = row.volume_muted and "volume-off" or "volume-2", tooltip = row.volume_muted and "Unmute" or "Mute", command = { action = "media", entity_id = id, command = "volume_mute", value = not row.volume_muted } },
    { id = "power", glyph = "power", tooltip = "Turn off", command = { action = "media", entity_id = id, command = "power" } },
  })
  if row.volume_level ~= nil then
    nodes[#nodes + 1] = percentSlider("volume", "volume", row.volume_level * 100, function(value)
      sendCommand({ action = "media", entity_id = id, command = "volume_set", value = value / 100 })
    end)
  end
  return nodes
end

local function switchRow(row)
  local on = shared.isOn(row.state)
  if pending ~= nil and pending.checked ~= nil then on = pending.checked end
  return actionRow(row, { {
    id = "toggle",
    glyph = "power",
    text = on and "Turn off" or "Turn on",
    primary = not on,
    checked = not on,
    command = { action = "toggle", entity_id = row.entity_id },
  } })
end

local function lockRow(row)
  local locked = row.state == "locked"
  return actionRow(row, { {
    id = "lock",
    glyph = locked and "lock-open" or "lock",
    text = locked and "Unlock" or "Lock",
    primary = not locked,
    command = { action = "lock", entity_id = row.entity_id, command = locked and "unlock" or "lock" },
  } })
end

local function plainCoverRow(row)
  local id = row.entity_id
  return actionRow(row, {
    { id = "cover:open", glyph = "chevron-up", tooltip = "Open", command = { action = "cover", entity_id = id, command = "open" } },
    { id = "cover:stop", glyph = "player-stop", tooltip = "Stop", command = { action = "cover", entity_id = id, command = "stop" } },
    { id = "cover:close", glyph = "chevron-down", tooltip = "Close", command = { action = "cover", entity_id = id, command = "close" } },
  })
end

-- ── Appliances ───────────────────────────────────────────────────────────────

local function progressView(item, row)
  local progress = shared.barProgress(item)
  local color = shared.colorFor(item.state)
  local nodes = { header(row, shared.glyphFor(shared.domainOf(item.entity_id), item.icon, item.state), color, readable(item.state)) }
  -- A state such as "ready" has neither a time nor a percentage.
  local known = progress.seconds ~= nil or progress.fraction ~= nil
  nodes[#nodes + 1] = ui.row({ key = "ring", justify = "center" }, {
    widgets.progressRing(140, 10, progress.fraction or (known and 0 or 1), color, known and progress.text or readable(progress.text), progress.seconds ~= nil and "left" or ""),
  })
  if progress.seconds ~= nil and progress.seconds > 0 then
    local finish = (tonumber(status.refreshed_at) or os.time()) + progress.seconds
    nodes[#nodes + 1] = ui.row({ key = "finish", justify = "center", align = "center", gap = 6 }, {
      ui.glyph({ name = "clock", size = 14, color = "on_surface_variant" }),
      ui.label({ text = "Done at " .. os.date("%H:%M", math.floor(finish)), fontSize = 13, fontWeight = "medium" }),
    })
  end
  local details = {}
  for _, detail in ipairs(item.details or {}) do
    if not shared.isUnavailable(detail.state) then
      details[#details + 1] = ui.row({ key = "detail-" .. detail.entity_id, align = "center", gap = 8 }, {
        ui.glyph({ name = widgets.search.glyph(detail), size = 15, color = "on_surface_variant" }),
        ui.row({ flexGrow = 1 }, { caption(detail.name or detail.entity_id) }),
        ui.label({ text = shared.statusText(detail), fontSize = 13, fontWeight = "medium", maxLines = 1 }),
      })
    end
  end
  if #details > 0 then
    nodes[#nodes + 1] = ui.column({ key = "details", gap = 7, padding = 10, radius = 12, fill = "surface_container/0.58" }, details)
  end
  return nodes
end

local function sensorView(row)
  local nodes = { header(row, widgets.search.glyph(row), shared.iconColor(row), sectionOf(row.entity_id) and sectionOf(row.entity_id).name or "Sensor") }
  nodes[#nodes + 1] = ui.label({ key = "value", text = shared.statusText(row), fontSize = 24, fontWeight = "bold", maxLines = 2 })
  if row.last_changed then
    nodes[#nodes + 1] = caption("Changed " .. shared.shortDuration(os.time() - row.last_changed) .. " ago")
  end
  return nodes
end

-- ── The room ─────────────────────────────────────────────────────────────────

local ROOM_DOMAINS = { light = true, cover = true, climate = true, fan = true, media_player = true, switch = true, lock = true, input_boolean = true, camera = true }

-- The other devices of the same room, one click away.
local function roomRow()
  local section = sectionOf(entityId)
  if section == nil then return nil end
  local icons = {}
  for _, id in ipairs(section.entities or {}) do
    local row = ROOM_DOMAINS[shared.domainOf(id)] and findRow(id) or nil
    if row ~= nil and (id == entityId or #icons < MAX_ROOM_ICONS) then
      icons[#icons + 1] = ui.row({
        key = "room-" .. id,
        width = 34,
        height = 30,
        radius = 9,
        align = "center",
        justify = "center",
        fill = id == entityId and "primary/0.22" or "surface_container/0.58",
        tooltip = row.name or id,
        onClick = function() show(id) end,
      }, { ui.glyph({ name = widgets.search.glyph(row), size = 16, color = shared.iconColor(row) }) })
    end
  end
  if #icons < 2 then return nil end
  return ui.row({ key = "room", justify = "center", gap = 5 }, icons)
end

-- ── Panel ────────────────────────────────────────────────────────────────────

local function controls(row)
  local domain = shared.domainOf(row.entity_id)
  if domain == "light" then return { tileView(row), colorRow(row) } end
  if domain == "climate" then return { tileView(row) } end
  if domain == "cover" and widgets.isWindowCover(row) then return { tileView(row), positionRow(row) } end
  if domain == "cover" then return { plainHeader(row), plainCoverRow(row) } end
  if domain == "media_player" then return mediaView(row) end
  if domain == "fan" then
    local slider = row.percentage ~= nil and shared.isOn(row.state) and percentSlider("speed", "wind", row.percentage, function(value)
      sendCommand({ action = "set_percentage", entity_id = row.entity_id, value = value })
    end) or nil
    return { plainHeader(row), switchRow(row), slider }
  end
  if domain == "lock" then return { plainHeader(row), lockRow(row) } end
  if domain == "camera" then
    local picture = widgets.camera.view(row.entity_id, WIDTH, 260)
    return { header(row, "camera", "on_surface", widgets.camera.statusText(row.entity_id)), picture }
  end
  if shared.isToggleable(domain) then return { plainHeader(row), switchRow(row) } end
  return sensorView(row)
end

render = function()
  if not open then return end
  renderPending = false
  local item = entityId and barItem() or nil
  local row = entityId and findRow(entityId) or nil
  local nodes = {}
  if row == nil then
    local text = (status.error or "") ~= "" and status.error or "Nothing to show here right now."
    nodes[1] = ui.label({ key = "empty", text = text, fontSize = 13, color = "on_surface/0.78", maxLines = 3 })
  else
    local parts = item ~= nil and item.widget == "progress" and progressView(item, row) or controls(row)
    -- A missing part leaves a hole that ipairs would stop at.
    for index = 1, 6 do
      if parts[index] then nodes[#nodes + 1] = parts[index] end
    end
    if (status.error or "") ~= "" then
      nodes[#nodes + 1] = ui.label({ key = "error", text = status.error, fontSize = 11, color = "error", maxLines = 2 })
    end
    nodes[#nodes + 1] = roomRow()
  end
  panel.render(ui.column({ gap = 12 }, nodes))
  panel.setNeedsFrameTick(levels.hasDelayed())
  panel.setWantsSecondTicks(true)
end

local function applyStatus(value)
  if type(value) ~= "table" then return end
  status = value
  levels.reconcile(status.entities)
  if pending ~= nil then
    local row = findRow(pending.entityId)
    if row ~= nil and (row.state ~= pending.state or row.position ~= pending.position or row.volume_muted ~= pending.muted) then
      pending = nil
    end
  end
  requestRender()
end

noctalia.state.watch("ha.status", applyStatus)
noctalia.state.watch("ha.layout", function(value)
  if type(value) == "table" then layout = value end
  requestRender()
end)
noctalia.state.watch("ha.flyout", function(value)
  if open and type(value) == "table" and type(value.entity_id) == "string" then show(value.entity_id) end
end)

function onOpen(context)
  applyStatus(noctalia.state.get("ha.status"))
  local currentLayout = noctalia.state.get("ha.layout")
  if type(currentLayout) == "table" then layout = currentLayout end
  local request = noctalia.state.get("ha.flyout")
  if type(context) == "string" and context ~= "" then
    show(context)
  elseif type(request) == "table" and noctalia.nowMs() - (tonumber(request.at) or 0) < REQUEST_MS then
    show(request.entity_id)
  elseif entityId == nil then
    show(layout.bar_target or (status.entities and status.entities[1] and status.entities[1].entity_id))
  end
  open = true
  noctalia.state.set("ha.flyout_open", entityId or "")
  lastRefreshAt = noctalia.nowMs()
  sendCommand({ action = "refresh" })
  render()
end

function onClose()
  open = false
  -- A step made just before closing still counts.
  levels.sendDelayed(true)
  levels.clearAll()
  pending = nil
  chosenColor = nil
  held = {}
  renderPending = false
  noctalia.state.set("ha.flyout_open", "")
  panel.setNeedsFrameTick(false)
  panel.setWantsSecondTicks(false)
end

function onConfigChanged()
  requestRender()
end

-- Once a second while open.
function update()
  if not open then return end
  local now = noctalia.nowMs()
  levels.refreshMovingCovers(status.entities or {})
  levels.reconcile(nil)
  if pending ~= nil and now - pending.since >= PENDING_TIMEOUT_MS then pending = nil end
  if now - lastRefreshAt >= REFRESH_MS then
    lastRefreshAt = now
    sendCommand({ action = "refresh" })
  end
  render()
end

function onFrameTick(_deltaMs)
  if not open then
    panel.setNeedsFrameTick(false)
    return
  end
  levels.sendDelayed(false)
  if renderPending then render() else panel.setNeedsFrameTick(levels.hasDelayed()) end
end
