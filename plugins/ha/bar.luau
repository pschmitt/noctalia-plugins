--!nonstrict

local shared = require("./shared.luau")

local entities = {}
local sections = {}
local barItems = {}
local barConfig = {}
local barIcon = nil
local errorMessage = ""
local barTargetEntity = nil
local barActions = {}

local function applyLayout(layout)
  if type(layout) ~= "table" then return end
  sections = type(layout.sections) == "table" and layout.sections or {}
  barConfig = type(layout.bar_config) == "table" and layout.bar_config or {}
  barIcon = type(layout.bar_icon) == "string" and layout.bar_icon or nil
  barTargetEntity = type(layout.bar_target) == "string" and layout.bar_target or nil
  barActions = type(layout.bar_actions) == "table" and layout.bar_actions or {}
end

local function applyStatus(status)
  if type(status) ~= "table" then return end
  entities = type(status.entities) == "table" and status.entities or {}
  barItems = type(status.bar_items) == "table" and status.bar_items or {}
  errorMessage = type(status.error) == "string" and status.error or ""
end

applyLayout(noctalia.state.get("ha.layout"))
applyStatus(noctalia.state.get("ha.status"))

local animationAngle = 0
local ANIMATION_STEP_DEG = 20
local ANIMATION_FRAME_INTERVAL_MS = 55
local IDLE_UPDATE_INTERVAL_MS = 3600000
local BASE64 = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
local badgeLogoCache = {}
local cachedLogoBytes = nil

local function base64(value)
  local output = {}
  for index = 1, #value, 3 do
    local a, b, c = string.byte(value, index, index + 2)
    b = b or 0
    c = c or 0
    local packed = a * 65536 + b * 256 + c
    output[#output + 1] = BASE64:sub(math.floor(packed / 262144) % 64 + 1, math.floor(packed / 262144) % 64 + 1)
    output[#output + 1] = BASE64:sub(math.floor(packed / 4096) % 64 + 1, math.floor(packed / 4096) % 64 + 1)
    output[#output + 1] = index + 1 <= #value and BASE64:sub(math.floor(packed / 64) % 64 + 1, math.floor(packed / 64) % 64 + 1) or "="
    output[#output + 1] = index + 2 <= #value and BASE64:sub(packed % 64 + 1, packed % 64 + 1) or "="
  end
  return table.concat(output)
end

local function iconSize()
  return tonumber(shared.config("bar_icon_size", 16)) or 16
end

local function animationsEnabled()
  return shared.config("animations_enabled", true) ~= false
end

local function animationActive()
  if not animationsEnabled() or shared.config("bar_display_mode", "entities") == "single" then return false end
  for _, entity in ipairs(entities) do
    local hasOverride = type(entity.icon) == "string" and entity.icon ~= ""
    if shared.domainOf(entity.entity_id) == "fan" and not hasOverride and shared.isOn(entity.state) then return true end
  end
  return false
end

local function segment(entity)
  local domain = shared.domainOf(entity.entity_id)
  local hasOverride = type(entity.icon) == "string" and entity.icon ~= ""
  if domain == "fan" and not hasOverride and shared.isOn(entity.state) and animationActive() then
    return ui.glyph({
      name = "propeller",
      size = iconSize(),
      color = shared.iconColor(entity),
      rotation = animationAngle,
    })
  end
  return ui.glyph({ name = shared.glyphFor(domain, entity.icon, entity.state), size = iconSize(), color = shared.iconColor(entity) })
end

local function durationSeconds(value, unit)
  local numeric = tonumber(value)
  if numeric ~= nil then
    local unitName = shared.trim(unit):lower()
    local factors = {
      s = 1, sec = 1, second = 1, seconds = 1,
      m = 60, min = 60, mins = 60, minute = 60, minutes = 60,
      h = 3600, hr = 3600, hour = 3600, hours = 3600,
    }
    return numeric * (factors[unitName] or 1)
  end
  local text = shared.trim(value)
  local hours, minutes, seconds = text:match("^(%d+):(%d+):(%d+)$")
  if hours then return tonumber(hours) * 3600 + tonumber(minutes) * 60 + tonumber(seconds) end
  local totalMinutes, remainingSeconds = text:match("^(%d+):(%d+)$")
  if totalMinutes then return tonumber(totalMinutes) * 60 + tonumber(remainingSeconds) end
  return nil
end

local function shortDuration(seconds)
  seconds = math.max(0, math.floor(seconds))
  if seconds >= 3600 then
    local hours = math.floor(seconds / 3600)
    local minutes = math.floor(seconds % 3600 / 60)
    return minutes > 0 and (hours .. "h " .. minutes .. "m") or (hours .. "h")
  end
  if seconds >= 60 then return math.floor(seconds / 60) .. "m" end
  return seconds .. "s"
end

local function tooltip()
  local rows = {}
  local sectioned = {}
  for _, section in ipairs(sections) do
    for _, entityId in ipairs(section.entities or {}) do sectioned[entityId] = true end
  end

  local byId = {}
  for _, entity in ipairs(entities) do byId[entity.entity_id] = entity end
  local function addEntity(entity)
    rows[#rows + 1] = { key = entity.name or entity.entity_id, value = shared.statusText(entity) }
  end
  for _, entity in ipairs(entities) do
    if not sectioned[entity.entity_id] then addEntity(entity) end
  end
  for _, section in ipairs(sections) do
    local sectionRows = {}
    for _, entityId in ipairs(section.entities or {}) do
      local entity = byId[entityId]
      if entity then sectionRows[#sectionRows + 1] = entity end
    end
    if #sectionRows > 0 then
      rows[#rows + 1] = { key = "── " .. section.name .. " ──", value = "" }
      for _, entity in ipairs(sectionRows) do addEntity(entity) end
    end
  end
  if #rows == 0 then
    rows[#rows + 1] = { key = "Home Assistant", value = "No entities configured yet -- click to add some" }
  end
  if errorMessage ~= "" then rows[#rows + 1] = { key = "Status", value = errorMessage } end
  return rows
end

local function customBarItem(item)
  local color = shared.colorFor(item.state)
  local icon = ui.glyph({
    name = shared.glyphFor(shared.domainOf(item.entity_id), item.icon, item.state),
    size = iconSize(),
    color = color,
  })
  local displayState = item.display_state or item.state or ""
  if item.state_format == "short_duration" then
    local seconds = durationSeconds(displayState)
    if seconds ~= nil then displayState = shortDuration(seconds) end
  end
  local text = ui.label({ text = displayState, fontSize = 11, fontWeight = "semibold", color = color, maxLines = 1 })
  if item.widget == "progress" then
    local percentage = tonumber(item.display_state or item.state)
    if item.total_state ~= nil then
      local remaining = durationSeconds(item.display_state or item.state)
      local total = durationSeconds(item.total_state, item.total_unit)
      percentage = remaining ~= nil and total ~= nil and total > 0
        and ((total - remaining) / total * 100) or nil
    end
    local nodes = { icon }
    if percentage ~= nil then
      nodes[#nodes + 1] = ui.progress({
        progress = math.max(0, math.min(100, percentage)) / 100,
        fill = color,
        track = "on_surface/0.16",
        width = 28,
        height = 5,
        radius = 6,
      })
    end
    nodes[#nodes + 1] = text
    return ui.row({ align = "center", gap = 5 }, nodes)
  end
  return ui.row({ align = "center", gap = 5 }, { icon, text })
end

local function badgeConfig()
  for _, item in ipairs(barConfig) do
    if item.widget == "badge" then return item end
  end
  return nil
end

local function badgeIsActive(config)
  for _, item in ipairs(barItems) do
    if item.entity_id == config.entity_id then return item.visible == true end
  end
  return false
end

local function badgeLogo(config)
  local position = config.position or "top_right"
  local color = type(config.color) == "string" and config.color:match("^#%x%x%x%x%x%x$") and config.color or "#ff0000"
  local active = badgeIsActive(config)
  local cacheKey = position .. ":" .. color:lower() .. ":" .. (active and "1" or "0")
  local cached = badgeLogoCache[cacheKey]
  if cached ~= nil then return cached end

  local dataDir = noctalia.pluginDataDir()
  if not dataDir then return nil end
  local fileNameColor = color:sub(2):lower()
  local path = dataDir .. "/ha-badge-v2-" .. position .. "-" .. fileNameColor .. (active and "-on.svg" or "-off.svg")
  if noctalia.fileExists(path) then
    badgeLogoCache[cacheKey] = path
    return path
  end

  if cachedLogoBytes == nil then
    cachedLogoBytes = noctalia.readFile(noctalia.pluginDir() .. "/assets/home-assistant-icon.png") or ""
  end
  if cachedLogoBytes == "" then return nil end
  local locations = {
    top_left = { 16, 16 },
    top_right = { 48, 16 },
    bottom_left = { 16, 48 },
    bottom_right = { 48, 48 },
  }
  local point = locations[position] or locations.top_right
  local badge = ""
  if active then
    badge = string.format('<circle cx="%d" cy="%d" r="14" fill="%s" stroke="#ffffff" stroke-width="3"/>', point[1], point[2], color)
  end
  local svg = string.format(
    '<svg xmlns="http://www.w3.org/2000/svg" width="64" height="64" viewBox="0 0 64 64"><image href="data:image/png;base64,%s" width="64" height="64"/>%s</svg>',
    base64(cachedLogoBytes),
    badge
  )
  local ok = noctalia.writeFile(path, svg)
  if not ok then return nil end
  badgeLogoCache[cacheKey] = path
  return path
end

local function badgeNode(config)
  local path = badgeLogo(config)
  if path then return ui.image({ path = path, width = iconSize(), height = iconSize(), fit = "contain" }) end
  return ui.image({ path = "assets/home-assistant-icon.png", width = iconSize(), height = iconSize(), fit = "contain" })
end

local lastAnimating = nil

local function render(updateTooltip)
  local children = {}
  local badge = badgeConfig()
  local singleMode = shared.config("bar_display_mode", "entities") == "single"
  local badgeActive = badge and badgeIsActive(badge)
  if singleMode then
    local mainIcon
    if badgeActive or (badge and not barIcon) then
      mainIcon = badgeNode(badge)
    else
      local iconName = shared.trim(barIcon or shared.config("bar_icon", "smart-home"))
      if iconName == "" or iconName == "smart-home" then
        mainIcon = ui.image({ path = "assets/home-assistant-icon.png", width = iconSize(), height = iconSize(), fit = "contain" })
      else
        mainIcon = ui.glyph({ name = shared.glyphFor("sensor", iconName), size = iconSize(), color = "on_surface_variant" })
      end
    end
    local dynamicWidgets = {}
    for _, item in ipairs(barItems) do
      if item.visible and item.widget ~= "badge" then dynamicWidgets[#dynamicWidgets + 1] = customBarItem(item) end
    end
    if shared.config("bar_dynamic_widgets_first", false) == true then
      for _, widget in ipairs(dynamicWidgets) do children[#children + 1] = widget end
      children[#children + 1] = mainIcon
    else
      children[#children + 1] = mainIcon
      for _, widget in ipairs(dynamicWidgets) do children[#children + 1] = widget end
    end
  else
    if badge then children[#children + 1] = badgeNode(badge) end
    local customIds = {}
    for _, item in ipairs(barItems) do
      if item.visible and item.widget ~= "badge" then customIds[item.entity_id] = true end
    end
    for _, entity in ipairs(entities) do
      if not customIds[entity.entity_id] then children[#children + 1] = segment(entity) end
    end
    for _, item in ipairs(barItems) do
      if item.visible and item.widget ~= "badge" then children[#children + 1] = customBarItem(item) end
    end
    if #children == 0 then
      children[#children + 1] = ui.glyph({ name = "smart-home", size = iconSize(), color = "on_surface_variant" })
    end
  end
  if errorMessage ~= "" then
    children[#children + 1] = ui.glyph({ name = "alert-circle", size = 12, color = "error" })
  end
  local gap = tonumber(shared.config("bar_spacing", 6)) or 6
  barWidget.render(ui.row({ align = "center", gap = gap }, children))
  if updateTooltip then
    barWidget.setTooltip(tooltip())
  end
  local animating = animationActive()
  if animating ~= lastAnimating then
    lastAnimating = animating
    noctalia.setUpdateInterval(animating and ANIMATION_FRAME_INTERVAL_MS or IDLE_UPDATE_INTERVAL_MS)
  end
end

noctalia.state.watch("ha.layout", function(value)
  applyLayout(value)
  render(true)
end)

noctalia.state.watch("ha.status", function(value)
  applyStatus(value)
  render(true)
end)

function update()
  if not animationActive() then return end
  animationAngle = (animationAngle + ANIMATION_STEP_DEG) % 360
  render(false)
end

function onConfigChanged()
  animationAngle = 0
  render(true)
end

local commandSerial = 0

-- The nonce keeps two identical commands (toggling the same entity twice)
-- distinct state values, so the service's watcher always sees the second.
local function sendCommand(command)
  commandSerial += 1
  command.n = tostring(noctalia.nowMs()) .. "-" .. tostring(commandSerial)
  noctalia.state.set("ha.command", command)
end

local ACTIONS = {
  panel = function() noctalia.togglePanel("pschmitt/ha:panel") end,
  refresh = function() sendCommand({ action = "refresh" }) end,
  open_dashboard = function() sendCommand({ action = "open_dashboard" }) end,
}

local DEFAULT_CONTROL_ACTIONS = {
  light = { right_click = "toggle", scroll_up = "brightness_up", scroll_down = "brightness_down" },
  media_player = { right_click = "play_pause", scroll_up = "volume_up", scroll_down = "volume_down" },
  fan = { right_click = "toggle", scroll_up = "percentage_up", scroll_down = "percentage_down" },
}

local function controlEntity()
  if type(barTargetEntity) ~= "string" or barTargetEntity == "" then return nil end
  for _, entity in ipairs(entities) do
    if entity.entity_id == barTargetEntity then return entity end
  end
  return nil
end

local function runControlAction(gesture)
  local entity = controlEntity()
  if not entity then return end
  local action = barActions[gesture]
  if type(action) ~= "string" or action == "" then
    local defaults = DEFAULT_CONTROL_ACTIONS[shared.domainOf(entity.entity_id)]
    action = defaults and defaults[gesture]
  end
  if action and action ~= "none" then
    sendCommand({ action = "bar_service", entity_id = entity.entity_id, service = action })
  end
end

local function runAction(settingKey, gesture)
  local configured = noctalia.getConfig(settingKey)
  if configured == "control_entity" then
    runControlAction(gesture)
    return
  end
  local action = ACTIONS[configured]
  if action then action() end
end

function onClick()
  runAction("action_left_click", "left_click")
end

function onRightClick()
  runAction("action_right_click", "right_click")
end

function onMiddleClick()
  runAction("action_middle_click", "middle_click")
end

-- Same scroll convention as Noctalia's built-in widgets: positive steps are
-- scroll-down.
function onScroll(_axis, steps, _startsGesture)
  local gesture = steps > 0 and "scroll_down" or "scroll_up"
  runAction("action_" .. gesture, gesture)
end

render(true)
