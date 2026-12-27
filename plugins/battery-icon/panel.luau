--!nonstrict
-- Compact power-control surface for the battery widget. Battery details,
-- system telemetry, power-profile, fan, and TDP controls live in this plugin
-- so its panel operates independently of the dedicated Fan Control widget.

local STATE_KEY = "battery_icon.state"
local COMMAND_KEY = "battery_icon.command"
local PANEL_PADDING = 10

local snapshot = noctalia.state.get(STATE_KEY) or {}
local render
local fanSliderPreview = nil
local tdpSliderPreview = nil

local PENDING_TIMEOUT_MS = 8000
local FRAME_STEP_MS = 40
local pendingProfile = nil -- { value, since }
local pendingFanMode = nil -- { value, since }
local pendingCaffeine = nil -- { value, since }
local spinnerAngle = 0
local fanAngle = 0
local animElapsedMs = 0

local panelIsOpen = false
local refreshTick = 0
local commandSerial = 0

local function animationsEnabled()
  return noctalia.getConfig("animations_enabled") ~= false
end

local function anyPending()
  return pendingProfile ~= nil or pendingFanMode ~= nil or pendingCaffeine ~= nil
end

local function fanSpinning()
  if not animationsEnabled() then
    return false
  end
  if noctalia.getConfig("show_fan_controls") == false then
    return false
  end
  local fan = snapshot.fan
  return fan ~= nil and fan.available == true and (fan.rpm or 0) > 0
end

local function needsFrameTick()
  if not panelIsOpen then
    return false
  end
  if not animationsEnabled() then
    return false
  end
  return anyPending() or fanSpinning()
end

local function sendCommand(payload)
  commandSerial += 1
  payload.n = tostring(noctalia.nowMs()) .. "-" .. tostring(commandSerial)
  noctalia.state.set(COMMAND_KEY, payload)
end

local function busyGlyphNode(fallbackName)
  if animationsEnabled() then
    return ui.glyph({ name = "loader-2", rotation = spinnerAngle })
  end
  return fallbackName
end

local PROFILES = {
  { profile = "power-saver", glyph = "leaf", label = "panel.power_saver" },
  { profile = "balanced", glyph = "scale", label = "panel.balanced" },
  { profile = "performance", glyph = "rocket", label = "panel.performance" },
}

local FAN_MODES = {
  { mode = "auto", glyph = "settings-automation", label = "panel.auto" },
  { mode = "full", glyph = "car-fan", label = "panel.full_blast" },
  { mode = "manual", glyph = "adjustments", label = "panel.manual" },
}

local function metricRow(glyph, label, value, unit, isError)
  local color = isError and "error" or "on_surface_variant"
  return ui.row({ gap = 8, align = "center" }, {
    ui.glyph({ name = glyph, size = 14, color = color }),
    ui.label({ text = label, fontSize = 11, color = "on_surface_variant", flexGrow = 1 }),
    ui.label({ text = value, fontSize = 14, fontWeight = "bold", color = isError and "error" or nil }),
    unit and ui.label({ text = unit, fontSize = 10, color = "on_surface_variant" }) or ui.box({ width = 0 }),
  })
end

local function profileSegmented(details)
  local activeProfile = pendingProfile ~= nil and pendingProfile.value or details.powerProfile
  local selectedIndex = nil
  local options = {}
  for i, spec in ipairs(PROFILES) do
    local waiting = pendingProfile ~= nil and pendingProfile.value == spec.profile
    if activeProfile == spec.profile then
      selectedIndex = i - 1
    end
    table.insert(options, {
      value = spec.profile,
      glyph = waiting and busyGlyphNode("loader-2") or spec.glyph,
      tooltip = noctalia.tr(spec.label),
    })
  end
  return ui.segmented({
    options = options,
    selectedIndex = selectedIndex,
    onChange = function(_idx, val)
      if val and val ~= "" then
        pendingProfile = { value = val, since = noctalia.nowMs() }
        render()
        sendCommand({ action = "set_power_profile", profile = val })
      end
    end,
  })
end

local function header()
  local details = snapshot.details or {}
  local icon = snapshot.icon or {}

  local status = ""
  if details.charging then
    status = noctalia.tr("panel.charging")
  elseif details.plugged then
    status = noctalia.tr("panel.plugged")
  elseif details.status == "Discharging" or (details.percent and not details.plugged) then
    status = noctalia.tr("panel.discharging")
  end

  local rate = details.rateWatts and string.format("%.1f", details.rateWatts) or nil
  if rate == "0.0" then
    rate = nil
  end

  local titleChildren = {}
  if status ~= "" then
    table.insert(titleChildren, ui.label({ text = status, fontSize = 16, fontWeight = "bold" }))
  end
  if rate then
    local prefix = details.charging and "+" or (details.status == "Discharging" and "−" or "")
    table.insert(
      titleChildren,
      ui.label({ text = prefix .. rate .. " W", fontSize = 10, color = "on_surface_variant" })
    )
  end

  return ui.row({ gap = 8, align = "center" }, {
    icon.path
        and ui.image({ path = icon.path, width = 44, height = 24, fit = "contain" })
      or ui.glyph({ name = "battery-2", size = 28, color = "on_surface" }),
    ui.column({ gap = 2, flexGrow = 1 }, titleChildren),
    profileSegmented(details),
  })
end

local function batteryRows()
  local details = snapshot.details or {}
  local rows = {
    metricRow(
      "heartbeat",
      noctalia.tr("panel.battery_health"),
      details.health and tostring(details.health) or noctalia.tr("panel.not_available"),
      details.health and "%" or nil
    ),
  }
  local eta = details.charging and details.timeToFull
    or (details.status == "Discharging" and details.timeToEmpty or nil)
  if eta and eta > 0 then
    local hours = math.floor(eta / 3600)
    local minutes = math.floor((eta % 3600) / 60)
    local etaText = hours > 0 and string.format("%dh %02dm", hours, minutes) or string.format("%dm", minutes)
    local etaLabel = details.charging and noctalia.tr("panel.time_to_full") or noctalia.tr("panel.time_remaining")
    table.insert(rows, metricRow("clock", etaLabel, etaText, nil))
  end
  if details.thresholdStart or details.thresholdEnd or (details.chargeLimit or 100) < 100 then
    local threshold
    if details.thresholdStart and details.thresholdEnd then
      threshold = tostring(details.thresholdStart) .. "–" .. tostring(details.thresholdEnd)
    else
      threshold = tostring(details.thresholdEnd or details.chargeLimit)
    end
    local label = details.thresholdGuessed
      and (noctalia.tr("panel.charging_threshold") .. "*")
      or noctalia.tr("panel.charging_threshold")
    table.insert(rows, metricRow("battery-charging", label, threshold, "%"))
  end
  return rows
end

local function chargeGlyph(device)
  local stateStr = tostring(device.state or ""):lower()
  if stateStr == "charging" then
    return "battery-charging"
  elseif stateStr == "fully-charged" or stateStr == "pending-charge" then
    return "plug"
  end

  local percent = tonumber(device.percent) or 0
  if percent >= 85 then
    return "battery-4"
  elseif percent >= 55 then
    return "battery-3"
  elseif percent >= 30 then
    return "battery-2"
  elseif percent >= 10 then
    return "battery-1"
  end
  return "battery"
end

local function deviceGlyph(device)
  if noctalia.getConfig("other_device_icon_mode") == "level" then
    return chargeGlyph(device)
  end

  local kind = tostring(device.kind or ""):lower()
  if kind == "mouse" then
    return "mouse-2"
  elseif kind == "touchpad" or kind == "tablet" then
    return "device-tablet"
  elseif kind == "keyboard" then
    return "keyboard"
  elseif kind == "headset" or kind == "headphones" then
    return "headphones"
  elseif kind == "phone" then
    return "device-mobile"
  end
  return "battery-2"
end

local function otherDevices()
  local details = snapshot.details or {}
  local devices = details.devices or {}
  if #devices == 0 then
    return nil
  end
  local rows = {}
  local lowThreshold = tonumber(noctalia.getConfig("low_threshold")) or 20
  for _, device in devices do
    local isLow = (device.percent or 0) <= lowThreshold
    table.insert(rows, metricRow(deviceGlyph(device), device.label, tostring(device.percent or 0), "%", isLow))
  end
  return ui.column({ gap = 6 }, rows)
end

local function footer()
  local details = snapshot.details or {}
  local caffeine = details.caffeineEnabled == true
  if pendingCaffeine ~= nil then
    caffeine = pendingCaffeine.value
  end
  return ui.row({ gap = 8, align = "center" }, {
    ui.button({
      glyph = pendingCaffeine ~= nil and busyGlyphNode("loader-2") or "coffee",
      text = `{noctalia.tr("panel.caffeine")} · {noctalia.tr(caffeine and "panel.caffeine_enabled" or "panel.caffeine_disabled")}`,
      fontSize = 11,
      glyphSize = 13,
      variant = caffeine and "primary" or "ghost",
      controlSize = "sm",
      tooltip = noctalia.tr(caffeine and "panel.disable_caffeine" or "panel.enable_caffeine"),
      onClick = function()
        local target = not caffeine
        pendingCaffeine = { value = target, since = noctalia.nowMs() }
        render()
        sendCommand({ action = "set_caffeine", enabled = target })
      end,
    }),
    ui.spacer({ flexGrow = 1 }),
    ui.button({
      glyph = "settings",
      glyphSize = 13,
      width = 24,
      height = 24,
      variant = "ghost",
      tooltip = noctalia.tr("panel.open_settings"),
      onClick = "onSettings",
    }),
  })
end

local function systemRows()
  local system = snapshot.system
  if system == nil or (system.temp == nil and system.loadAvg == nil) then
    return nil
  end
  local rows = {}
  if system.temp ~= nil then
    local temperatureThreshold = tonumber(noctalia.getConfig("temperature_threshold")) or 85
    table.insert(
      rows,
      metricRow("temperature", noctalia.tr("panel.temperature"), tostring(system.temp), "°C", system.temp >= temperatureThreshold)
    )
  end
  if system.loadAvg ~= nil then
    local load = system.loadAvg
    local loadThreshold = tonumber(noctalia.getConfig("load_average_threshold")) or 0
    if loadThreshold <= 0 then
      loadThreshold = system.cpuCount or 1
    end
    local one, five, fifteen = load.one or 0, load.five or 0, load.fifteen or 0
    local function loadValue(value)
      return ui.label({
        text = string.format("%.2f", value),
        fontSize = 14,
        fontWeight = "bold",
        color = value >= loadThreshold and "error" or nil,
      })
    end
    table.insert(rows, ui.row({ gap = 6, align = "center" }, {
      ui.glyph({
        name = "activity",
        size = 14,
        color = (one >= loadThreshold or five >= loadThreshold or fifteen >= loadThreshold) and "error" or "on_surface_variant",
      }),
      ui.label({ text = noctalia.tr("panel.load_average"), fontSize = 11, color = "on_surface_variant", flexGrow = 1 }),
      loadValue(one),
      ui.label({ text = "·", fontSize = 14, color = "on_surface_variant" }),
      loadValue(five),
      ui.label({ text = "·", fontSize = 14, color = "on_surface_variant" }),
      loadValue(fifteen),
    }))
  end
  if #rows == 0 then
    return nil
  end
  return ui.column({ gap = 6 }, rows)
end

local function fanModeSegmented(fan)
  local activeMode = pendingFanMode ~= nil and pendingFanMode.value or fan.mode
  local selectedIndex = nil
  local options = {}
  for i, spec in ipairs(FAN_MODES) do
    local waiting = pendingFanMode ~= nil and pendingFanMode.value == spec.mode
    if activeMode == spec.mode then
      selectedIndex = i - 1
    end
    table.insert(options, {
      value = spec.mode,
      glyph = waiting and busyGlyphNode("loader-2") or spec.glyph,
      tooltip = noctalia.tr(spec.label),
    })
  end
  return ui.segmented({
    options = options,
    selectedIndex = selectedIndex,
    onChange = function(_idx, val)
      if val and val ~= "" then
        pendingFanMode = { value = val, since = noctalia.nowMs() }
        render()
        sendCommand({ action = "set_fan_mode", mode = val })
      end
    end,
  })
end

local function fanControls()
  local fan = snapshot.fan
  if noctalia.getConfig("show_fan_controls") == false or fan == nil or not fan.available then
    return nil
  end
  local activeMode = pendingFanMode ~= nil and pendingFanMode.value or fan.mode
  local fanGlyphProps = {
    name = "car-fan",
    size = 14,
    color = activeMode == "full" and "error" or "on_surface_variant",
  }
  if animationsEnabled() and (fan.rpm or 0) > 0 then
    fanGlyphProps.rotation = fanAngle
  end
  local children = {
    ui.row({ gap = 8, align = "center" }, {
      ui.glyph(fanGlyphProps),
      ui.label({ text = noctalia.tr("panel.fan"), fontSize = 11, color = "on_surface_variant" }),
      ui.label({
        text = tostring(fan.rpm or 0) .. " " .. noctalia.tr("panel.rpm"),
        fontSize = 12,
        color = "on_surface_variant",
        flexGrow = 1,
      }),
      fanModeSegmented(fan),
    }),
  }
  if activeMode == "manual" then
    table.insert(children, ui.slider({
      min = 0,
      max = 100,
      step = 10,
      value = fanSliderPreview or fan.percent or 50,
      controlSize = "sm",
      width = 230,
      onChange = function(nextValue)
        fanSliderPreview = tonumber(nextValue) or fanSliderPreview
        render()
      end,
      onDragEnd = function(value)
        local target = fanSliderPreview or tonumber(value) or fan.percent or 50
        fanSliderPreview = nil
        sendCommand({ action = "set_fan_percent", value = target })
      end,
    }))
  end
  return ui.column({ gap = 6 }, children)
end

local function tdpControls()
  if noctalia.getConfig("show_tdp_controls") ~= true then
    return nil
  end
  local tdp = snapshot.tdp or { available = false, watts = 28, minWatts = 5, maxWatts = 28 }
  if not tdp.available then
    return ui.row({ gap = 8, align = "center" }, {
      ui.glyph({ name = "bolt", size = 14, color = "on_surface_variant" }),
      ui.label({ text = noctalia.tr("panel.tdp_unavailable"), fontSize = 11, color = "on_surface_variant" }),
    })
  end

  local minimum = tonumber(tdp.minWatts) or 5
  local maximum = tonumber(tdp.maxWatts) or 28
  local watts = math.clamp(math.floor(tonumber(tdpSliderPreview or tdp.watts) or minimum), minimum, maximum)
  return ui.column({ gap = 6 }, {
    ui.row({ gap = 8, align = "center" }, {
      ui.glyph({ name = "bolt", size = 14, color = "on_surface_variant" }),
      ui.label({ text = noctalia.tr("panel.tdp"), fontSize = 11, color = "on_surface_variant", flexGrow = 1 }),
      ui.label({ text = tostring(watts) .. " W", fontSize = 14, fontWeight = "bold" }),
    }),
    ui.slider({
      min = minimum,
      max = maximum,
      step = 1,
      value = watts,
      controlSize = "sm",
      width = 230,
      onChange = function(nextValue)
        tdpSliderPreview = tonumber(nextValue) or watts
        render()
      end,
      onDragEnd = function(value)
        local target = tdpSliderPreview or tonumber(value) or watts
        tdpSliderPreview = nil
        sendCommand({ action = "set_tdp", value = target })
      end,
    }),
  })
end

local function expirePending(now)
  local changed = false
  if pendingProfile ~= nil and now - pendingProfile.since >= PENDING_TIMEOUT_MS then
    pendingProfile = nil
    changed = true
  end
  if pendingFanMode ~= nil and now - pendingFanMode.since >= PENDING_TIMEOUT_MS then
    pendingFanMode = nil
    changed = true
  end
  if pendingCaffeine ~= nil and now - pendingCaffeine.since >= PENDING_TIMEOUT_MS then
    pendingCaffeine = nil
    changed = true
  end
  return changed
end

render = function()
  if not panelIsOpen then
    return
  end
  local scrollChildren = { ui.column({ gap = 6 }, batteryRows()) }
  local others = otherDevices()
  if others then
    table.insert(scrollChildren, ui.separator({}))
    table.insert(scrollChildren, others)
  end
  local system = systemRows()
  if system then
    table.insert(scrollChildren, ui.separator({}))
    table.insert(scrollChildren, system)
  end
  local controls = fanControls()
  if controls then
    table.insert(scrollChildren, ui.separator({}))
    table.insert(scrollChildren, controls)
  end
  local tdpSection = tdpControls()
  if tdpSection then
    table.insert(scrollChildren, ui.separator({}))
    table.insert(scrollChildren, tdpSection)
  end

  panel.setNeedsFrameTick(needsFrameTick())
  panel.render(ui.column({
    gap = 8,
    padding = PANEL_PADDING,
    align = "stretch",
    flexGrow = 1,
  }, {
    header(),
    ui.scroll({ gap = 8 }, scrollChildren),
    footer(),
  }))
end

function onOpen(_context)
  panelIsOpen = true
  refreshTick = 0
  panel.setWantsSecondTicks(true)
  snapshot = noctalia.state.get(STATE_KEY) or snapshot
  sendCommand({ action = "panel_visible", open = true })
  render()
end

function onSettings()
  noctalia.openSettings()
end

function onConfigChanged()
  if not animationsEnabled() then
    panel.setNeedsFrameTick(false)
  end
  render()
end

function onClose()
  panelIsOpen = false
  panel.setWantsSecondTicks(false)
  pendingProfile = nil
  pendingFanMode = nil
  pendingCaffeine = nil
  panel.setNeedsFrameTick(false)
  sendCommand({ action = "panel_visible", open = false })
end

function onFrameTick(deltaMs)
  if not panelIsOpen or not animationsEnabled() then
    panel.setNeedsFrameTick(false)
    return
  end
  local now = noctalia.nowMs()
  local changed = expirePending(now)

  local dt = tonumber(deltaMs) or FRAME_STEP_MS
  animElapsedMs += dt
  if animElapsedMs >= FRAME_STEP_MS then
    local step = animElapsedMs
    animElapsedMs = 0
    if anyPending() then
      spinnerAngle = (spinnerAngle + step * 0.36) % 360
      changed = true
    end
    if fanSpinning() then
      local rpm = (snapshot.fan and snapshot.fan.rpm) or 0
      -- Visual spin speed proportional to RPM (clamped for smooth readability).
      local degPerSec = math.clamp(rpm * 0.08, 45, 540)
      fanAngle = (fanAngle + degPerSec * (step / 1000)) % 360
      changed = true
    end
  end

  if not needsFrameTick() then
    panel.setNeedsFrameTick(false)
  end
  if changed then
    render()
  end
end

noctalia.state.watch(STATE_KEY, function(value)
  if type(value) ~= "table" then
    return
  end
  local oldFan = snapshot.fan or {}
  local newFan = value.fan or {}
  if newFan.mode ~= oldFan.mode or newFan.percent ~= oldFan.percent then
    fanSliderPreview = nil
  end
  local oldTdp = snapshot.tdp or {}
  local newTdp = value.tdp or {}
  if newTdp.watts ~= oldTdp.watts or newTdp.minWatts ~= oldTdp.minWatts or newTdp.maxWatts ~= oldTdp.maxWatts then
    tdpSliderPreview = nil
  end

  snapshot = value

  local details = value.details or {}
  if pendingProfile ~= nil and details.powerProfile == pendingProfile.value then
    pendingProfile = nil
  end
  if pendingCaffeine ~= nil and (details.caffeineEnabled == true) == pendingCaffeine.value then
    pendingCaffeine = nil
  end
  if pendingFanMode ~= nil and newFan.mode == pendingFanMode.value then
    pendingFanMode = nil
  end
  render()
end)

function update()
  if not panelIsOpen then
    return
  end
  if expirePending(noctalia.nowMs()) then
    render()
  end
  refreshTick += 1
  if refreshTick % 2 == 0 then
    sendCommand({ action = "refresh" })
  end
end
