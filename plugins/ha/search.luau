--!nonstrict

-- Search shared by the panel and the launcher: finds rooms and entities, and
-- understands short commands such as "desk lamp 40", "office off" or
-- "close blinds". Nothing here talks to Home Assistant: commands are returned
-- as tables for the service.

local shared = require("./shared.luau")

local M = {}

local MAX_COMMANDS = 6
local MAX_CONFIGURED = 30
local MAX_OTHER = 25

-- ── Icons ────────────────────────────────────────────────────────────────────

local CLASS_GLYPHS = {
  temperature = "temperature", humidity = "droplet", moisture = "droplet", water = "droplet",
  battery = "battery-3", power = "bolt", energy = "bolt", current = "bolt", voltage = "bolt",
  illuminance = "sun", door = "door", opening = "door", window = "window", garage = "car-garage",
  garage_door = "car-garage", gate = "fence", motion = "walk", occupancy = "user", presence = "user",
  smoke = "flame", heat = "flame", gas = "flame", connectivity = "wifi", signal_strength = "wifi",
  problem = "alert-triangle", safety = "shield", tamper = "shield", lock = "lock", sound = "volume",
  vibration = "activity", plug = "plug", outlet = "plug", running = "player-play", duration = "clock",
  timestamp = "clock", date = "calendar", monetary = "coin", pressure = "gauge",
  atmospheric_pressure = "gauge", speed = "gauge", wind_speed = "wind", carbon_dioxide = "leaf",
  pm25 = "leaf", weight = "scale", data_size = "database", data_rate = "network", update = "download",
}

local UNIT_GLYPHS = {
  ["°C"] = "temperature", ["°F"] = "temperature", W = "bolt", kW = "bolt", Wh = "bolt", kWh = "bolt",
  V = "bolt", A = "bolt", lx = "sun", min = "clock", s = "clock", h = "clock", d = "clock",
  hPa = "gauge", bar = "gauge", ["€"] = "coin", dBm = "wifi", GB = "database", MB = "database",
  ["%"] = "percentage",
}

local DOMAIN_GLYPHS = {
  button = "hand-click", input_button = "hand-click", number = "adjustments", input_number = "adjustments",
  select = "list", input_select = "list", text = "forms", input_text = "forms", timer = "hourglass",
  counter = "number", update = "download", calendar = "calendar", input_datetime = "calendar",
  date = "calendar", todo = "checklist", remote = "device-remote", humidifier = "droplet",
  water_heater = "flame", valve = "droplet", siren = "bell", event = "bell", alarm_control_panel = "shield",
  sun = "sun", zone = "map-pin", group = "stack-2", image = "photo", notify = "message",
  conversation = "message", lawn_mower = "plant", update_entity = "download",
}

function M.glyph(row)
  local domain = shared.domainOf(row.entity_id)
  local fallback = shared.glyphFor(domain, nil, row.state)
  local icon = shared.glyphFor(domain, row.icon, row.state)
  if type(row.icon) == "string" and row.icon ~= "" and icon ~= fallback and icon ~= "smart-home" then return icon end
  return CLASS_GLYPHS[row.device_class or ""]
    or UNIT_GLYPHS[row.unit_of_measurement or ""]
    or DOMAIN_GLYPHS[domain]
    or fallback
end

-- Every kind of device keeps its color, so a long list can be scanned by it.
-- Hex colors get their opacity from two more digits.
local WARM, HEAT, PINK, TEAL = "#ffc98f", "#ffb3a2", "#ffc6e6", "#a4e6df"
local DOMAIN_COLORS = {
  light = WARM, climate = HEAT, water_heater = HEAT, media_player = PINK, remote = PINK,
  scene = TEAL, script = TEAL, automation = TEAL, button = TEAL, input_button = TEAL,
  cover = "primary", fan = "primary", switch = "primary", input_boolean = "primary", vacuum = "primary",
}

local function colorOf(entityId)
  return DOMAIN_COLORS[shared.domainOf(entityId)] or "on_surface"
end

local function faded(color)
  return color:sub(1, 1) == "#" and color .. "2e" or color .. "/0.14"
end

-- ── Commands ─────────────────────────────────────────────────────────────────

local VERBS = { on = true, off = true, open = true, close = true, stop = true, lock = true, unlock = true, press = true }

-- "desk lamp 40%", "desk lamp off", "turn off desk lamp", "close blinds"
function M.parse(query)
  local q = shared.trim(query):lower():gsub("%s+", " ")
  local base, number = q:match("^(.-) (%d+%.?%d*) ?%%?$")
  if base == nil then base, number = q:match("^(.-) (%d+%.?%d*) ?°c?$") end
  if base ~= nil and base ~= "" then return { base = base, value = tonumber(number) } end
  q = q:gsub("^turn ", ""):gsub("^switch ", "")
  local first, rest = q:match("^(%a+) (.+)$")
  if first and VERBS[first] then return { base = rest, verb = first } end
  local head, last = q:match("^(.+) (%a+)$")
  if last and VERBS[last] then return { base = head, verb = last } end
  return nil
end

-- What to ask Home Assistant for: the device's name without the command.
function M.liveQuery(query)
  local parsed = M.parse(query)
  return parsed and parsed.base or shared.trim(query)
end

local SWITCHED = { light = true, switch = true, input_boolean = true, fan = true, media_player = true }

local function percent(value)
  return tostring(math.floor(value + 0.5)) .. "%"
end

local function level(row)
  local domain = shared.domainOf(row.entity_id)
  if domain == "light" and shared.isOn(row.state) and row.brightness ~= nil then return percent(row.brightness / 255 * 100) end
  if domain == "cover" and row.position ~= nil then return percent(row.position) end
  if domain == "fan" and shared.isOn(row.state) and row.percentage ~= nil then return percent(row.percentage) end
  if domain == "media_player" and row.volume_level ~= nil then return percent(row.volume_level * 100) end
  if domain == "climate" and row.temperature ~= nil then return tostring(row.temperature) .. "°" end
  return tostring(row.state or "unknown")
end

local function service(row, name)
  return { action = "panel_service", entity_id = row.entity_id, service = shared.domainOf(row.entity_id) .. "." .. name }
end

local function valueCommand(row, value)
  local id, domain = row.entity_id, shared.domainOf(row.entity_id)
  if domain == "climate" then
    if value < (row.min_temp or 5) or value > (row.max_temp or 35) then return nil end
    return { action = "set_temperature", entity_id = id, value = value }, tostring(value) .. "°"
  end
  if value > 100 then return nil end
  if domain == "light" then
    return { action = "set_brightness", entity_id = id, value = value / 100 * 255 }, percent(value)
  elseif domain == "cover" and row.position ~= nil then
    return { action = "set_cover_position", entity_id = id, value = value }, percent(value)
  elseif domain == "fan" and row.percentage ~= nil then
    return { action = "set_percentage", entity_id = id, value = value }, percent(value)
  elseif domain == "media_player" and row.volume_level ~= nil then
    return { action = "media", entity_id = id, command = "volume_set", value = value / 100 }, percent(value)
  end
  return nil
end

local VERB_TITLES = { on = "Turn on", off = "Turn off", open = "Open", close = "Close", stop = "Stop", lock = "Lock", unlock = "Unlock", press = "Press" }
local VERB_RESULTS = { on = "on", off = "off", open = "open", close = "closed", lock = "locked", unlock = "unlocked" }

local function verbCommand(row, verb)
  local id, domain = row.entity_id, shared.domainOf(row.entity_id)
  if (verb == "on" or verb == "off") and SWITCHED[domain] then return service(row, "turn_" .. verb) end
  if (verb == "open" or verb == "close" or verb == "stop") and domain == "cover" then
    return { action = "cover", entity_id = id, command = verb }
  end
  if (verb == "lock" or verb == "unlock") and domain == "lock" then
    return { action = "lock", entity_id = id, command = verb }
  end
  if verb == "press" and (domain == "button" or domain == "input_button") then return service(row, "press") end
  return nil
end

-- A result that does exactly what its title says.
local function commandFor(parsed, row, place)
  if shared.isUnavailable(row.state) and shared.domainOf(row.entity_id) ~= "button" then return nil end
  local name = row.name or row.entity_id
  local command, target, title
  if parsed.value ~= nil then
    command, target = valueCommand(row, parsed.value)
    title = "Set " .. name .. " to " .. tostring(target)
  else
    command, target = verbCommand(row, parsed.verb), VERB_RESULTS[parsed.verb]
    title = VERB_TITLES[parsed.verb] .. " " .. name
  end
  if command == nil then return nil end
  local before = level(row)
  local change = target == nil and "" or (before == target and "already " .. target or before .. " → " .. target)
  return {
    kind = "command",
    key = "command:" .. row.entity_id .. ":" .. tostring(parsed.value or parsed.verb),
    row = row,
    title = title,
    place = place,
    change = change,
    command = command,
  }
end

-- "office 40" and "office off" also act on all lights of that room.
local function roomCommand(parsed, section, byId)
  local base = parsed.base:gsub(" lights?$", "")
  if section.name:lower() ~= base then return nil end
  if parsed.value == nil and parsed.verb ~= "on" and parsed.verb ~= "off" then return nil end
  local commands = {}
  for _, id in ipairs(section.entities or {}) do
    local row = byId[id]
    if row and shared.domainOf(id) == "light" and not shared.isUnavailable(row.state) then
      commands[#commands + 1] = parsed.value ~= nil and valueCommand(row, parsed.value) or parsed.verb and verbCommand(row, parsed.verb) or nil
    end
  end
  if #commands < 2 then return nil end
  local title = parsed.value ~= nil and ("Set all " .. section.name .. " lights to " .. percent(parsed.value))
    or (VERB_TITLES[parsed.verb] .. " all " .. section.name .. " lights")
  return {
    kind = "command",
    key = "command:room:" .. section.name .. ":" .. tostring(parsed.value or parsed.verb),
    glyph = "bulb",
    color = WARM,
    title = title,
    place = section.name,
    change = tostring(#commands) .. " lights",
    command = { action = "batch", commands = commands },
  }
end

local GUARDED_COVERS = { garage = true, gate = true, door = true }

-- What Enter in the launcher and the small button in the panel do. Nothing
-- here unlocks a door or opens a gate: that takes the written command.
function M.primary(row, configured)
  local id, domain = row.entity_id, shared.domainOf(row.entity_id)
  if shared.isUnavailable(row.state) and domain ~= "scene" and domain ~= "script" then return nil end
  local on = shared.isOn(row.state)
  if domain == "light" or domain == "switch" or domain == "input_boolean" or domain == "fan" then
    return { label = on and "Turn off" or "Turn on", glyph = "power", checked = not on, command = service(row, on and "turn_off" or "turn_on") }
  elseif domain == "scene" or domain == "script" then
    return { label = domain == "scene" and "Activate" or "Run", glyph = "player-play", command = service(row, "turn_on") }
  elseif domain == "media_player" and row.state ~= "off" then
    local playing = row.state == "playing"
    return { label = playing and "Pause" or "Play", glyph = playing and "player-pause" or "player-play", command = { action = "media", entity_id = id, command = "play_pause" } }
  elseif domain == "lock" and row.state == "unlocked" then
    return { label = "Lock", glyph = "lock", command = { action = "lock", entity_id = id, command = "lock" } }
  elseif domain == "cover" and configured and not GUARDED_COVERS[row.device_class or ""] then
    local isOpen = row.state == "open"
    return { label = isOpen and "Close" or "Open", glyph = isOpen and "chevron-down" or "chevron-up", command = { action = "cover", entity_id = id, command = isOpen and "close" or "open" } }
  end
  return nil
end

-- ── Results ──────────────────────────────────────────────────────────────────

local KINDS = {
  { id = "all", name = "All", glyph = "search" },
  { id = "room", name = "Rooms", glyph = "home" },
  { id = "device", name = "Devices", glyph = "bulb" },
  { id = "scene", name = "Scenes", glyph = "movie" },
  { id = "rule", name = "Rules", glyph = "robot" },
  { id = "sensor", name = "Sensors", glyph = "chart-line" },
}
local KIND_OF_DOMAIN = {
  scene = "scene", script = "scene", automation = "rule",
  sensor = "sensor", binary_sensor = "sensor", weather = "sensor", sun = "sensor",
}

local function kindOf(item)
  if item.kind == "room" then return "room" end
  if item.row == nil then return "device" end
  return KIND_OF_DOMAIN[shared.domainOf(item.row.entity_id)] or "device"
end

local function byScore(a, b)
  if a.score ~= b.score then return a.score > b.score end
  return a.key < b.key
end

local function append(target, items, limit)
  for index = 1, math.min(#items, limit) do target[#target + 1] = items[index] end
end

-- data: rows (configured, visible), sections, live (other rows or nil).
-- Returns the results in the order they are shown.
function M.find(query, data)
  local pq = shared.prepareSearch(query)
  if pq == nil then return {} end
  local parsed = M.parse(query)
  local basePq = parsed and shared.prepareSearch(parsed.base) or nil

  local byId, placeOf = {}, {}
  for _, row in ipairs(data.rows) do byId[row.entity_id] = row end
  for _, section in ipairs(data.sections) do
    for _, id in ipairs(section.entities or {}) do placeOf[id] = placeOf[id] or section.name end
  end

  local rooms, roomCommands, commands, found = {}, {}, {}, {}
  local liveCommands, others = {}, {}
  local named = false
  for index, section in ipairs(data.sections) do
    local devices, active = 0, 0
    for _, id in ipairs(section.entities or {}) do
      if byId[id] then
        devices += 1
        if shared.isOn(byId[id].state) then active += 1 end
      end
    end
    if devices > 0 and pq.domain == nil and section.name:lower():find(pq.raw, 1, true) then
      rooms[#rooms + 1] = { kind = "room", key = "room:" .. index, index = index, title = section.name, devices = devices, active = active }
    end
    if parsed then roomCommands[#roomCommands + 1] = roomCommand(parsed, section, byId) end
  end

  local function collect(row, configured)
    local target = configured and found or others
    local id, place = row.entity_id, placeOf[row.entity_id]
    local state = row.display_state or row.state
    local score = shared.matchScore(id, row.name, place, state, pq)
    if score then
      if configured and (row.name or ""):lower():find(pq.raw, 1, true) then named = true end
      target[#target + 1] = {
        kind = "entity", key = "entity:" .. id, row = row, configured = configured, title = row.name or id, place = place,
        score = score - shared.actionabilityRank(id) * (configured and 0 or 20000),
      }
    end
    if basePq then
      local baseScore = shared.matchScore(id, row.name, place, nil, basePq)
      local command = baseScore and commandFor(parsed, row, place) or nil
      if command then
        -- "office 40" is mostly about the lights.
        local wholeRoom = place ~= nil and place:lower() == parsed.base and shared.domainOf(id) == "light"
        command.score = baseScore + (wholeRoom and 1000000 or 0)
        local list = configured and commands or liveCommands
        list[#list + 1] = command
      end
    end
  end
  for _, row in ipairs(data.rows) do collect(row, true) end
  for _, row in ipairs(data.live or {}) do
    if not byId[row.entity_id] then collect(row, false) end
  end
  table.sort(commands, byScore)
  table.sort(liveCommands, byScore)
  table.sort(found, byScore)
  table.sort(others, byScore)

  local results = {}
  -- "Lamp 2" can be a name: then the lamp comes before "set lamp to 2%".
  if not named then
    append(results, roomCommands, MAX_COMMANDS)
    append(results, commands, MAX_COMMANDS)
  end
  append(results, rooms, 4)
  append(results, found, MAX_CONFIGURED)
  if named then
    append(results, roomCommands, MAX_COMMANDS)
    append(results, commands, MAX_COMMANDS)
  end
  -- What Home Assistant answers later goes to the end, so nothing moves away
  -- from under the selection.
  append(results, liveCommands, MAX_COMMANDS)
  append(results, others, MAX_OTHER)
  return results
end

function M.describe(item)
  if item.kind == "room" then
    local text = tostring(item.devices) .. (item.devices == 1 and " device" or " devices")
    return item.active > 0 and text .. ", " .. tostring(item.active) .. " on" or text
  end
  local parts = {}
  if item.place then parts[#parts + 1] = item.place end
  if item.kind == "command" then
    if item.change ~= "" then parts[#parts + 1] = item.change end
  else
    if not item.place then parts[#parts + 1] = (shared.domainOf(item.row.entity_id):gsub("_", " ")) end
    -- A scene has no state, and a script only while it runs.
    local domain = shared.domainOf(item.row.entity_id)
    if domain == "script" then
      if shared.isOn(item.row.state) then parts[#parts + 1] = "running" end
    elseif domain ~= "scene" and domain ~= "button" and domain ~= "input_button" then
      parts[#parts + 1] = shared.statusText(item.row)
    end
  end
  return table.concat(parts, " · ")
end

-- ── Panel view ───────────────────────────────────────────────────────────────

local selectedKind = "all"
local sentKey, sentQuery = nil, nil

function M.reset()
  selectedKind = "all"
  sentKey = nil
end

local function iconTile(glyph, color)
  return ui.row({ width = 32, height = 32, align = "center", justify = "center", radius = 10, fill = faded(color) }, {
    ui.glyph({ name = glyph, size = 17, color = color }),
  })
end

local function kindBar(results, render)
  local counts, present = { all = #results }, 0
  for _, item in ipairs(results) do
    local kind = kindOf(item)
    if counts[kind] == nil then present += 1 end
    counts[kind] = (counts[kind] or 0) + 1
  end
  if counts[selectedKind] == nil then selectedKind = "all" end
  if present < 2 then return nil end
  local chips = {}
  for _, kind in ipairs(KINDS) do
    if counts[kind.id] then
      local active = kind.id == selectedKind
      local color = active and "on_primary" or "on_surface_variant"
      chips[#chips + 1] = ui.row({
        key = "ha-search-kind-" .. kind.id,
        align = "center",
        gap = 5,
        paddingH = 9,
        paddingV = 5,
        radius = 9,
        fill = active and "primary" or "surface_container/0.58",
        tooltip = kind.name,
        onClick = function()
          selectedKind = kind.id
          render()
        end,
      }, {
        ui.glyph({ name = kind.glyph, size = 14, color = color }),
        ui.label({ text = active and kind.name or tostring(counts[kind.id]), fontSize = 11, fontWeight = "semibold", color = color }),
      })
    end
  end
  return ui.row({ key = "ha-search-kinds", align = "center", gap = 5 }, chips)
end

-- ctx: selectedIndex, register(entry), render(), busyGlyph(entityId),
-- openDetails(id), openMenu(row, isOther), act(item, primary), send(command),
-- goToRoom(index)
function M.view(query, data, ctx)
  local nodes = {}
  local results = M.find(query, data)
  if sentQuery ~= query then sentKey = nil end
  nodes[#nodes + 1] = kindBar(results, ctx.render)
  for _, item in ipairs(results) do
    if selectedKind == "all" or kindOf(item) == selectedKind then
      local row = item.row
      local scrollKey = "ha-search-" .. item.key
      local run
      if item.kind == "room" then
        run = function() ctx.goToRoom(item.index) end
      elseif item.kind == "command" then
        run = function()
          sentKey, sentQuery = item.key, query
          ctx.send(item.command)
          ctx.render()
        end
      end
      local index = ctx.register({
        type = row and item.kind == "entity" and "entity" or "result",
        entityId = row and row.entity_id or nil,
        scrollKey = scrollKey,
        run = run,
      })
      local selected = ctx.selectedIndex == index
      local color = item.color or (row and colorOf(row.entity_id)) or "primary"
      local children = {
        iconTile(item.glyph or (row and M.glyph(row)) or "home", color),
        ui.column({ flexGrow = 1, gap = 1 }, {
          ui.label({ text = item.title, fontSize = 13, fontWeight = "semibold", maxLines = 1 }),
          ui.label({ text = M.describe(item), fontSize = 12, color = "on_surface/0.72", maxLines = 1 }),
        }),
      }
      if item.kind == "entity" then
        local primary = M.primary(row, item.configured)
        local openMenu = function() ctx.openMenu(row, not item.configured) end
        if primary then
          local busy = ctx.busyGlyph(row.entity_id)
          children[#children + 1] = ui.button({
            glyph = busy or primary.glyph,
            variant = primary.checked == false and "default" or "ghost",
            controlSize = "sm",
            tooltip = primary.label,
            enabled = busy == nil,
            onClick = function() ctx.act(item, primary) end,
            onRightClick = openMenu,
          })
        end
        children[#children + 1] = ui.button({
          glyph = "dots-vertical",
          variant = "ghost",
          controlSize = "sm",
          tooltip = "Menu",
          onClick = openMenu,
          onRightClick = openMenu,
        })
      else
        children[#children + 1] = ui.glyph({
          name = item.key == sentKey and "check" or (item.kind == "room" and "chevron-right" or "corner-down-left"),
          size = 15,
          color = item.key == sentKey and "primary" or "on_surface_variant",
        })
      end
      nodes[#nodes + 1] = ui.row({
        key = scrollKey,
        align = "center",
        gap = 10,
        padding = 7,
        radius = 12,
        fill = selected and "surface_container/0.85" or "surface_container/0.58",
        border = selected and "primary" or "outline_variant/0",
        borderWidth = selected and 1 or 0,
        onClick = run or function() ctx.openDetails(row.entity_id) end,
      }, children)
    end
  end
  return nodes, #results
end

return M
