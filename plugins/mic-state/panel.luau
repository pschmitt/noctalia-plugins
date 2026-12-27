--!nonstrict
-- A compact audio control surface for the real voice path: physical capture
-- source -> RNNoise -> meeting_source. The meeting mix is intentionally not
-- presented as an input device because it also carries soundboard audio.

local STATE_KEY = "mic_state"
local COMMAND_KEY = "mic_state.command"
local ACTION_KEY = "mic_state.action"

local METER_EPSILON = 0.005
local WAVEFORM_SAMPLES = 28
local SWITCH_TIMEOUT_MS = 5000
local SPIN_STEP_MS = 50
local SPIN_DEG_STEP = 30

local state = noctalia.state.get(STATE_KEY) or { known = false, muted = false, volume = 100, sources = {}, activeSource = "", error = "" }
local previewVolume = nil
local lastObservedVolume = tonumber(state.volume)
local meterLevels = {}
local meterHistory = {}
local historyNonZero = false
local meterSource = nil
local meterLease = nil
local meterSerial = 0
local panelOpen = false
local commandSerial = 0
local pendingSource = nil -- { name = string, since = ms, requestId = string }
local busyRotation = 0
local busyElapsedMs = 0

local render

local function resetHistory()
  meterHistory = {}
  for i = 1, WAVEFORM_SAMPLES do
    meterHistory[i] = 0
  end
  historyNonZero = false
end

resetHistory()

local function animationsEnabled()
  return noctalia.getConfig("animations_enabled") ~= false
end

local function maxVolume()
  return noctalia.getConfig("allow_volume_boost") == true and 150 or 100
end

local function command(action, extra)
  commandSerial += 1
  local requestId = tostring(noctalia.nowMs()) .. "-" .. tostring(commandSerial)
  local payload = extra or {}
  payload.action = action
  payload.requestId = requestId
  noctalia.state.set(COMMAND_KEY, payload)
  return requestId
end

local function sourceName(name)
  for _, source in ipairs(state.sources or {}) do
    if source.name == name then
      return source.description
    end
  end
  return "No active hardware input"
end

local function shellQuote(value)
  return "'" .. tostring(value):gsub("'", "'\\''") .. "'"
end

local function busyGlyph()
  if animationsEnabled() then
    return ui.glyph({ name = "loader-2", rotation = busyRotation })
  end
  return "hourglass"
end

local function syncTickers()
  local busy = panelOpen and pendingSource ~= nil
  local animated = animationsEnabled()
  panel.setNeedsFrameTick(busy and animated)
  panel.setWantsSecondTicks(busy and not animated)
end

local function stopMeter()
  if meterLease then
    noctalia.removeFile(meterLease)
  end
  meterLease = nil
  meterSource = nil
  meterLevels = {}
  resetHistory()
end

local function startMeter()
  local source = state.activeSource or ""
  if not panelOpen then
    return
  end
  if source == "" then
    stopMeter()
    return
  end
  if meterSource == source and meterLease ~= nil then
    return
  end
  stopMeter()
  local dataDir = noctalia.pluginDataDir()
  if not dataDir then
    return
  end
  meterSerial += 1
  local lease = dataDir .. "/voice-meter-" .. tostring(noctalia.nowMs()) .. "-" .. tostring(meterSerial)
  if not noctalia.writeFile(lease, "") then
    return
  end
  meterLease = lease
  meterSource = source
  local pluginDir = noctalia.pluginDir()
  if not pluginDir then
    stopMeter()
    return
  end
  local cmd = shellQuote(pluginDir .. "/noctalia-mic-meter") .. " " .. shellQuote(source) .. " " .. shellQuote(lease)
  if not noctalia.runStream(cmd, function(line)
    if not panelOpen or meterLease ~= lease then
      return
    end
    local value = tonumber(line)
    if not value then
      return
    end
    -- Fast attack, slow release: the meter jumps up with speech and eases
    -- back down smoothly. Skip re-renders when silent and unchanged.
    local previous = meterLevels[source] or 0
    local peak = math.clamp(value, 0, 1)
    local nextLevel = peak >= previous and peak or previous * 0.7 + peak * 0.3
    if nextLevel < METER_EPSILON then
      nextLevel = 0
    end
    if nextLevel == 0 and previous == 0 and not historyNonZero then
      return
    end
    local levelChanged = math.abs(nextLevel - previous) >= METER_EPSILON
    meterLevels[source] = nextLevel
    table.remove(meterHistory, 1)
    meterHistory[WAVEFORM_SAMPLES] = nextLevel
    local anyNonZero = false
    for i = 1, WAVEFORM_SAMPLES do
      if meterHistory[i] > 0 then
        anyNonZero = true
        break
      end
    end
    local tailShifted = historyNonZero or anyNonZero
    historyNonZero = anyNonZero
    if levelChanged or tailShifted then
      render()
    end
  end) then
    stopMeter()
  end
end

local function selectSource(name)
  if pendingSource ~= nil then
    return
  end
  local requestId = command("set_capture_source", { name = name })
  pendingSource = { name = name, since = noctalia.nowMs(), requestId = requestId }
  busyElapsedMs = 0
  render()
end

local function openDeviceMenu(source)
  panel.openContextMenu({
    items = {
      { kind = "header", label = source.description },
      { id = "use", label = "Use as RNNoise input", enabled = source.name ~= state.activeSource and pendingSource == nil },
      { kind = "separator" },
      { id = "reset", label = "Reset to automatic selection", enabled = pendingSource == nil },
    },
    onActivate = "onDeviceMenuAction",
    context = source.name,
  })
end

function onDeviceMenuAction(actionId, targetSource)
  if actionId == "use" and type(targetSource) == "string" and targetSource ~= "" then
    selectSource(targetSource)
  elseif actionId == "reset" then
    command("reset_capture_source")
  end
end

local function header()
  local status = state.known and (state.muted and "Muted" or "Microphone on") or "Microphone unavailable"
  local color = not state.known and "on_surface_variant" or (state.muted and "error" or "primary")
  return ui.row({ align = "center", justify = "space_between" }, {
    ui.row({ align = "center", gap = 10 }, {
      ui.column({
        width = 38,
        height = 38,
        radius = 12,
        fill = state.muted and "error/0.14" or "primary/0.14",
        align = "center",
        justify = "center",
        tooltip = state.muted and "Unmute microphone" or "Mute microphone",
        onClick = function()
          if state.known then
            command("toggle_mute")
          end
        end,
      }, {
        ui.glyph({
          name = state.muted and "microphone-off" or "microphone",
          size = 20,
          color = color,
        }),
      }),
      ui.column({ gap = 2 }, {
        ui.label({ text = "Microphone", fontSize = 16, fontWeight = "bold" }),
        ui.row({ align = "center", gap = 5 }, {
          ui.box({ width = 7, height = 7, radius = 4, fill = color }),
          ui.label({ text = status, fontSize = 11, color = color }),
        }),
      }),
    }),
    ui.row({ align = "center", gap = 2 }, {
      ui.button({
        glyph = "settings",
        variant = "ghost",
        controlSize = "sm",
        tooltip = "Microphone settings",
        onClick = function() noctalia.openSettings() end,
      }),
    }),
  })
end

local function errorBanner()
  local message = type(state.error) == "string" and state.error or ""
  if message == "" then
    return nil
  end
  return ui.row({
    align = "center",
    gap = 8,
    padding = 10,
    radius = 10,
    fill = "error/0.14",
  }, {
    ui.glyph({ name = "alert-circle", size = 15, color = "error" }),
    ui.label({ text = message, fontSize = 11, color = "error", flexGrow = 1, maxLines = 2 }),
  })
end

local function voiceCard()
  local maximum = maxVolume()
  local volume = math.clamp(math.floor(tonumber(previewVolume or state.volume) or 0), 0, maximum)
  local boosted = volume > 100
  local label = state.muted and "Muted" or "Live input"
  local accent = state.muted and "error" or "primary"
  local volumeReadout = {}
  if boosted then
    volumeReadout[#volumeReadout + 1] = ui.label({
      text = "BOOST",
      fontSize = 9,
      fontWeight = "bold",
      color = "tertiary",
    })
  end
  volumeReadout[#volumeReadout + 1] = ui.label({
    text = tostring(volume) .. "%",
    fontSize = 11,
    color = boosted and "tertiary" or "on_surface_variant",
    width = 34,
  })
  return ui.column({ fill = "surface_container", radius = 14, padding = 12, gap = 10 }, {
    ui.row({ align = "center", justify = "space_between" }, {
      ui.row({ align = "center", gap = 7 }, {
        ui.glyph({ name = "activity", size = 16, color = accent }),
        ui.label({ text = "Voice input", fontSize = 13, fontWeight = "semibold" }),
      }),
      ui.label({ text = label, fontSize = 11, color = state.muted and "error" or "on_surface_variant" }),
    }),
    ui.row({ align = "center", gap = 8 }, {
      ui.glyph({ name = "volume-2", size = 15, color = boosted and "tertiary" or "on_surface_variant" }),
      ui.slider({
        min = 0,
        max = maximum,
        step = 1,
        value = volume,
        controlSize = "sm",
        flexGrow = 1,
        onChange = function(value)
          previewVolume = tonumber(value) or volume
          render()
        end,
        onDragEnd = function(value)
          local target = previewVolume or tonumber(value) or volume
          previewVolume = nil
          command("set_volume", { value = target })
        end,
      }),
      ui.row({ align = "center", gap = 6 }, volumeReadout),
    }),
    ui.row({ align = "center", gap = 8 }, {
      ui.label({ text = "Voice level", fontSize = 10, color = "on_surface_variant", width = 62 }),
      ui.progress({
        progress = meterLevels[state.activeSource] or 0,
        height = 5,
        fill = accent,
        track = "on_surface/0.14",
        radius = 5,
        flexGrow = 1,
      }),
    }),
    ui.graph({
      values = meterHistory,
      color = accent,
      lineWidth = 1.5,
      fillOpacity = 0.2,
      height = 28,
    }),
    ui.label({ text = sourceName(state.activeSource), fontSize = 11, color = "on_surface_variant", maxLines = 1 }),
  })
end

local function deviceCard()
  local rows = {}
  local anyPending = pendingSource ~= nil
  for _, source in ipairs(state.sources or {}) do
    local isPending = pendingSource ~= nil and pendingSource.name == source.name
    local selected = source.name == state.activeSource
    local highlighted = isPending or (selected and not anyPending)
    rows[#rows + 1] = ui.row({
      key = "source-" .. source.name,
      align = "center",
      gap = 9,
      padding = 9,
      fill = highlighted and "primary/0.10" or "surface_container",
      radius = 10,
    }, {
      ui.glyph({ name = "microphone", size = 16, color = highlighted and "primary" or "on_surface_variant" }),
      ui.column({ gap = 2, flexGrow = 1 }, {
        ui.label({ text = source.description, fontSize = 12, fontWeight = highlighted and "semibold" or "normal", maxLines = 1 }),
        ui.row({ align = "center", gap = 6 }, {
          ui.label({
            text = isPending and "Switching…" or (selected and "Feeding RNNoise" or "Hardware input"),
            fontSize = 10,
            color = "on_surface_variant",
          }),
        }),
      }),
      selected and not isPending and ui.button({
        glyph = "check",
        variant = "ghost",
        controlSize = "sm",
        tooltip = "Active input (right-click for options)",
        onClick = function() end,
        onRightClick = function() openDeviceMenu(source) end,
      }) or ui.button({
        text = isPending and "Switching…" or "Use",
        glyph = isPending and busyGlyph() or nil,
        variant = isPending and "primary" or "outline",
        controlSize = "sm",
        enabled = not anyPending,
        tooltip = "Use as RNNoise input (right-click for options)",
        onClick = function() selectSource(source.name) end,
        onRightClick = function() openDeviceMenu(source) end,
      }),
    })
  end

  if #rows == 0 then
    rows[1] = ui.row({ align = "center", gap = 8, padding = 12, fill = "surface_container", radius = 10 }, {
      ui.glyph({ name = "microphone", size = 16, color = "on_surface_variant" }),
      ui.label({ text = "No physical capture devices found", fontSize = 12, color = "on_surface_variant" }),
    })
  end

  return ui.column({ gap = 7 }, {
    ui.row({ align = "center", justify = "space_between" }, {
      ui.label({ text = "Input device", fontSize = 13, fontWeight = "bold" }),
      ui.label({ text = tostring(#(state.sources or {})) .. " available", fontSize = 10, color = "on_surface_variant" }),
    }),
    ui.column({ gap = 6 }, rows),
  })
end

render = function()
  if not panelOpen then
    return
  end
  syncTickers()
  local children = { header() }
  local err = errorBanner()
  if err then
    children[#children + 1] = err
  end
  children[#children + 1] = voiceCard()
  children[#children + 1] = deviceCard()
  panel.render(ui.scroll({ padding = 14, gap = 12 }, children))
end

noctalia.state.watch(STATE_KEY, function(value)
  if type(value) ~= "table" then
    return
  end
  local observedVolume = tonumber(value.volume)
  if observedVolume ~= lastObservedVolume then
    previewVolume = nil
    lastObservedVolume = observedVolume
  end
  state = value
  if pendingSource and state.activeSource == pendingSource.name then
    pendingSource = nil
  end
  if panelOpen then
    startMeter()
    render()
  end
end)

noctalia.state.watch(ACTION_KEY, function(value)
  if type(value) ~= "table" or not pendingSource then
    return
  end
  if value.requestId == pendingSource.requestId and not value.ok then
    pendingSource = nil
    render()
  end
end)

function onOpen()
  panelOpen = true
  state = noctalia.state.get(STATE_KEY) or state
  command("refresh")
  startMeter()
  render()
end

function onClose()
  panelOpen = false
  pendingSource = nil
  panel.setNeedsFrameTick(false)
  panel.setWantsSecondTicks(false)
  stopMeter()
end

function onExit()
  panelOpen = false
  stopMeter()
end

function onConfigChanged()
  render()
end

function update()
  if not panelOpen or not pendingSource then
    panel.setWantsSecondTicks(false)
    return
  end
  if noctalia.nowMs() - pendingSource.since >= SWITCH_TIMEOUT_MS then
    pendingSource = nil
    render()
  end
end

function onFrameTick(deltaMs)
  if not panelOpen or not pendingSource or not animationsEnabled() then
    syncTickers()
    return
  end
  if noctalia.nowMs() - pendingSource.since >= SWITCH_TIMEOUT_MS then
    pendingSource = nil
    render()
    return
  end
  busyElapsedMs += tonumber(deltaMs) or SPIN_STEP_MS
  if busyElapsedMs >= SPIN_STEP_MS then
    busyElapsedMs = busyElapsedMs % SPIN_STEP_MS
    busyRotation = (busyRotation + SPIN_DEG_STEP) % 360
    render()
  end
end
