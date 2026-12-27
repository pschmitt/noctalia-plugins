--!nonstrict

local colors = require("./lib/colors.luau")

local SNAPSHOT = "fan.snapshot"
local COMMAND = "fan.command"
local OPTIMISTIC_TIMEOUT_MS = 5000
local FRAME_STEP_MS = 40

local snap = noctalia.state.get(SNAPSHOT) or {
  backend = "none",
  available = false,
  temp = 0,
  mode = "auto",
  level = "auto",
  percent = 0,
  rpm = 0,
  fanCount = 0,
  fans = {},
  loadAvg = { one = 0, five = 0, fifteen = 0 },
  cpuCount = 0,
}
local reqId = 0
local render

local sliderPreview = nil
local fanSliderPreviews = {}
local optimisticTarget = nil -- { value, since }
local fanOptimisticTargets = {} -- [index] = { value, since }

local panelIsOpen = false
local fanAngle = 0
local animElapsedMs = 0

local function animationsEnabled()
  return noctalia.getConfig("animations_enabled") ~= false
end

local function fanSpinning()
  return panelIsOpen and animationsEnabled() and snap.available == true and (snap.rpm or 0) > 0
end

local function loadColor(value, cpuCount)
  if cpuCount > 0 and value > cpuCount then
    local custom = noctalia.getConfig("load_high_color")
    if type(custom) == "string" and custom ~= "" then
      return custom
    end
    return "error"
  end
  return "on_surface_variant"
end

local function dispatch(payload)
  reqId += 1
  payload.requestId = tostring(noctalia.nowMs()) .. "-" .. tostring(reqId)
  noctalia.state.set(COMMAND, payload)
end

local function expireOptimistic(now)
  local changed = false
  if optimisticTarget ~= nil and now - optimisticTarget.since >= OPTIMISTIC_TIMEOUT_MS then
    optimisticTarget = nil
    changed = true
  end
  for idx, entry in pairs(fanOptimisticTargets) do
    if entry ~= nil and now - entry.since >= OPTIMISTIC_TIMEOUT_MS then
      fanOptimisticTargets[idx] = nil
      changed = true
    end
  end
  return changed
end

local function shownPercent()
  if sliderPreview ~= nil then
    return sliderPreview
  end
  if optimisticTarget ~= nil then
    if optimisticTarget.value ~= snap.percent and noctalia.nowMs() - optimisticTarget.since < OPTIMISTIC_TIMEOUT_MS then
      return optimisticTarget.value
    end
    optimisticTarget = nil
  end
  return snap.percent or 0
end

local function fanPercent(fan)
  return math.floor((fan.pwm or 0) * 100 / 255 + 0.5)
end

local function shownFanPercent(index, fan)
  if fanSliderPreviews[index] ~= nil then
    return fanSliderPreviews[index]
  end
  local current = fanPercent(fan)
  local entry = fanOptimisticTargets[index]
  if entry ~= nil then
    if entry.value ~= current and noctalia.nowMs() - entry.since < OPTIMISTIC_TIMEOUT_MS then
      return entry.value
    end
    fanOptimisticTargets[index] = nil
  end
  return current
end

local function clearSliderState()
  sliderPreview = nil
  fanSliderPreviews = {}
  optimisticTarget = nil
  fanOptimisticTargets = {}
end

local function monitorOnly()
  return noctalia.getConfig("alt_mode") == true
end

local function selectMode(mode)
  clearSliderState()
  dispatch({ action = "set_mode", mode = mode })
end

local function selectPowerProfile(profile)
  dispatch({ action = "set_power_profile", profile = profile })
end

local POWER_PROFILE_SPECS = {
  { profile = "power-saver", glyph = "leaf", label = "panel.power_saver" },
  { profile = "balanced", glyph = "scale", label = "panel.balanced" },
  { profile = "performance", glyph = "rocket", label = "panel.performance" },
}

local FAN_MODE_SPECS = {
  { mode = "auto", glyph = "settings-automation", label = "panel.auto" },
  { mode = "full", glyph = "car-fan", label = "panel.full" },
  { mode = "manual", glyph = "adjustments", label = "panel.manual" },
}

local function powerProfileSegmented()
  local selectedIndex = nil
  local options = {}
  for i, spec in ipairs(POWER_PROFILE_SPECS) do
    if snap.powerProfile == spec.profile then
      selectedIndex = i - 1
    end
    table.insert(options, {
      value = spec.profile,
      glyph = spec.glyph,
      tooltip = noctalia.tr(spec.label),
    })
  end
  return ui.segmented({
    options = options,
    selectedIndex = selectedIndex,
    onChange = function(_idx, val)
      if val and val ~= "" then
        selectPowerProfile(val)
      end
    end,
  })
end

local function fanModeSegmented()
  local selectedIndex = nil
  local options = {}
  for i, spec in ipairs(FAN_MODE_SPECS) do
    if snap.mode == spec.mode then
      selectedIndex = i - 1
    end
    table.insert(options, {
      value = spec.mode,
      glyph = spec.glyph,
      tooltip = noctalia.tr(spec.label),
    })
  end
  return ui.segmented({
    options = options,
    selectedIndex = selectedIndex,
    enabled = snap.available == true,
    onChange = function(_idx, val)
      if val and val ~= "" then
        selectMode(val)
      end
    end,
  })
end

local function fanRow(index, fan, multiFan, shown)
  local fanLabel = ui.label({ text = string.format("Fan %d", index), fontSize = 10, width = 42 })

  if snap.mode ~= "manual" then
    return ui.row({ gap = 6, align = "center", minWidth = 300 }, {
      fanLabel,
      ui.label({
        text = noctalia.tr("panel.full"),
        fontSize = 10,
        color = "on_surface_variant",
        flexGrow = 1,
        maxLines = 1,
      }),
    })
  end

  local value = multiFan and shownFanPercent(index, fan) or shown
  local slider = ui.slider({
    min = 0,
    max = 100,
    step = tonumber(noctalia.getConfig("percent_step")) or 10,
    value = value,
    width = 180,
    controlSize = "sm",
    onChange = function(nextValue)
      if multiFan then
        fanSliderPreviews[index] = tonumber(nextValue) or value
      else
        sliderPreview = tonumber(nextValue) or value
      end
      render()
    end,
    onDragEnd = function(nextValue)
      local now = noctalia.nowMs()
      if multiFan then
        local target = fanSliderPreviews[index] or tonumber(nextValue) or value
        fanSliderPreviews[index] = nil
        fanOptimisticTargets[index] = { value = target, since = now }
        dispatch({ action = "set_percent", index = index, value = target })
      else
        local target = sliderPreview or tonumber(nextValue) or value
        sliderPreview = nil
        optimisticTarget = { value = target, since = now }
        dispatch({ action = "set_percent", value = target })
      end
    end,
  })

  local controls = { slider }
  if snap.backend == "thinkpad" then
    table.insert(controls, ui.label({
      text = "lvl " .. tostring(snap.level or "?") .. "/7",
      fontSize = 10,
      color = "on_surface_variant",
    }))
  end
  table.insert(controls, ui.spacer({ flexGrow = 1 }))

  return ui.row({ gap = 6, align = "center", minWidth = 300 }, {
    fanLabel,
    ui.row({ gap = 4, align = "center", flexGrow = 1 }, controls),
  })
end

local function temperatureRow()
  local color = colors.temperatureColor(snap)
  return ui.row({ gap = 8, align = "center" }, {
    ui.glyph({ name = "temperature", size = 14, color = color }),
    ui.label({ text = noctalia.tr("tooltip.temperature"), fontSize = 10, color = "on_surface_variant", flexGrow = 1 }),
    ui.label({ text = tostring(snap.temp or 0), fontSize = 16, fontWeight = "bold", color = color }),
    ui.label({ text = "°C", fontSize = 10, color = "on_surface_variant" }),
  })
end

local function loadValue(value, color)
  return ui.label({ text = string.format("%.2f", value), fontSize = 12, fontWeight = "bold", color = color })
end

local function loadRow()
  local loadAvg = snap.loadAvg or {}
  local cpuCount = snap.cpuCount or 0
  return ui.row({ gap = 8, align = "center" }, {
    ui.glyph({ name = "activity", size = 14, color = "on_surface_variant" }),
    ui.label({ text = noctalia.tr("panel.load_average"), fontSize = 10, color = "on_surface_variant", flexGrow = 1 }),
    loadValue(loadAvg.one or 0, loadColor(loadAvg.one or 0, cpuCount)),
    ui.label({ text = "·", fontSize = 10, color = "on_surface_variant" }),
    loadValue(loadAvg.five or 0, loadColor(loadAvg.five or 0, cpuCount)),
    ui.label({ text = "·", fontSize = 10, color = "on_surface_variant" }),
    loadValue(loadAvg.fifteen or 0, loadColor(loadAvg.fifteen or 0, cpuCount)),
  })
end

local function header()
  local subtitle = tostring(snap.rpm or 0) .. " RPM"
  local fanGlyphProps = {
    name = "car-fan",
    size = 26,
    color = snap.mode == "full" and colors.fullColor() or "on_surface",
  }
  if fanSpinning() then
    fanGlyphProps.rotation = fanAngle
  end

  return ui.row({ gap = 8, align = "center" }, {
    ui.glyph(fanGlyphProps),
    ui.column({ gap = 2, flexGrow = 1 }, {
      ui.label({ text = noctalia.tr("panel.title"), fontSize = 15, fontWeight = "bold" }),
      ui.label({
        text = subtitle,
        fontSize = 11,
        color = "on_surface_variant",
        maxLines = 1,
      }),
    }),
    monitorOnly() and powerProfileSegmented() or fanModeSegmented(),
    ui.button({
      glyph = "settings",
      glyphSize = 14,
      variant = "ghost",
      controlSize = "sm",
      tooltip = noctalia.tr("panel.open_settings"),
      onClick = function()
        noctalia.openSettings()
      end,
    }),
  })
end

render = function()
  if not panelIsOpen then
    return
  end
  local shown = shownPercent()
  local multiFan = (snap.fanCount or 0) > 1
  local children = { header() }

  if not snap.available then
    table.insert(children, ui.label({
      text = noctalia.tr("panel.unavailable"),
      fontSize = 12,
      color = "on_surface_variant",
      maxLines = 3,
    }))
  else
    if not monitorOnly() and snap.mode ~= "auto" then
      local fans = {}
      for i, fan in ipairs(snap.fans) do
        table.insert(fans, fanRow(i, fan, multiFan, shown))
      end
      table.insert(children, ui.column({ gap = 8 }, fans))
    end
    table.insert(children, ui.separator({}))
    table.insert(children, temperatureRow())
    table.insert(children, loadRow())
  end

  panel.setNeedsFrameTick(fanSpinning())
  panel.render(ui.column({ gap = 10, padding = 10, align = "stretch" }, children))
end

function onClose()
  panelIsOpen = false
  panel.setWantsSecondTicks(false)
  panel.setNeedsFrameTick(false)
  dispatch({ action = "panel_visible", open = false })
end

function onOpen(_context)
  panelIsOpen = true
  panel.setWantsSecondTicks(true)
  dispatch({ action = "panel_visible", open = true })
  snap = noctalia.state.get(SNAPSHOT) or snap
  clearSliderState()
  render()
end

function onConfigChanged()
  if not animationsEnabled() then
    panel.setNeedsFrameTick(false)
  end
  render()
end

function onFrameTick(deltaMs)
  if not fanSpinning() then
    panel.setNeedsFrameTick(false)
    return
  end
  local changed = expireOptimistic(noctalia.nowMs())
  local dt = tonumber(deltaMs) or FRAME_STEP_MS
  animElapsedMs += dt
  if animElapsedMs >= FRAME_STEP_MS then
    local step = animElapsedMs
    animElapsedMs = 0
    local rpm = snap.rpm or 0
    local degPerSec = math.clamp(rpm * 0.08, 45, 540)
    fanAngle = (fanAngle + degPerSec * (step / 1000)) % 360
    changed = true
  end
  if changed then
    render()
  end
end

function update()
  if not panelIsOpen then
    return
  end
  if expireOptimistic(noctalia.nowMs()) then
    render()
  end
end

noctalia.state.watch(SNAPSHOT, function(value)
  if type(value) == "table" then
    if value.mode ~= snap.mode or value.percent ~= snap.percent then
      clearSliderState()
    else
      for i, fan in ipairs(value.fans or {}) do
        local previous = snap.fans[i]
        if previous and fan.pwm ~= previous.pwm then
          fanOptimisticTargets[i] = nil
        end
      end
    end
    snap = value
    render()
  end
end)
