--!nonstrict

local SNAPSHOT = "obs.snapshot"
local COMMAND = "obs.command"
local PANEL_ID = "pschmitt/obs-studio:panel"
local BLINK_TICK_MS = 1000
local IDLE_TICK_MS = 60000

local snap = noctalia.state.get(SNAPSHOT) or {
  connected = false,
  currentScene = "",
  scenes = {},
  recording = false,
  streaming = false,
  virtualcam = false,
  micMuted = nil,
  error = "",
}

local isVertical = barWidget.isVertical()
local reqId = 0
local blink = true

local function animationsOn()
  return noctalia.getConfig("animations_enabled") ~= false
end

local function shouldBlink()
  return snap.connected == true
    and snap.recording == true
    and noctalia.getConfig("bar_show_rec_indicator") ~= false
    and animationsOn()
end

local function syncTickRate()
  if shouldBlink() then
    noctalia.setUpdateInterval(BLINK_TICK_MS)
  else
    blink = true
    noctalia.setUpdateInterval(IDLE_TICK_MS)
  end
end

local function dispatch(payload)
  reqId += 1
  payload.requestId = tostring(noctalia.nowMs()) .. "-" .. tostring(reqId)
  noctalia.state.set(COMMAND, payload)
end

local function truncate(text)
  local maxLength = tonumber(noctalia.getConfig("bar_max_scene_length")) or 18
  local charCount = utf8.len(text)
  if charCount == nil then
    if #text <= maxLength then return text end
    return text:sub(1, math.max(1, maxLength - 1)) .. "…"
  end
  if charCount <= maxLength then return text end
  local cut = utf8.offset(text, math.max(1, maxLength))
  if not cut then return text end
  return text:sub(1, cut - 1) .. "…"
end

local function statusColor()
  if not snap.connected then return "on_surface_variant" end
  if snap.recording then return "error" end
  return "on_surface"
end

local function tooltipRows()
  local rows = {}
  if not snap.connected then
    table.insert(rows, { key = noctalia.tr("tooltip.status"), value = noctalia.tr("tooltip.disconnected") })
    return rows
  end
  table.insert(rows, { key = noctalia.tr("tooltip.scene"), value = snap.currentScene or "" })
  table.insert(rows, {
    key = noctalia.tr("tooltip.recording"),
    value = snap.recording and noctalia.tr("tooltip.on") or noctalia.tr("tooltip.off"),
  })
  table.insert(rows, {
    key = noctalia.tr("tooltip.streaming"),
    value = snap.streaming and noctalia.tr("tooltip.on") or noctalia.tr("tooltip.off"),
  })
  if snap.micMuted ~= nil then
    table.insert(rows, {
      key = noctalia.tr("tooltip.mic"),
      value = snap.micMuted and noctalia.tr("tooltip.muted") or noctalia.tr("tooltip.unmuted"),
    })
  end
  return rows
end

local render

local function render_()
  local mode = noctalia.getConfig("bar_display_mode")
  local children = {}
  local iconSize = tonumber(noctalia.getConfig("bar_icon_size")) or 16
  local spacing = tonumber(noctalia.getConfig("bar_spacing")) or 6

  local hideIcon = snap.connected and noctalia.getConfig("bar_hide_icon_when_running") == true
  local showIcon = mode ~= "scene_only" and not hideIcon
  local showText = mode ~= "icon_only" and snap.connected

  if showIcon then
    local iconName = noctalia.getConfig("bar_icon")
    -- "video" is both a legit Tabler glyph and this setting's own default,
    -- doubling as the sentinel for "use the real OBS Studio logo".
    if iconName == "" or iconName == "video" then
      local showBadge = not snap.connected and noctalia.getConfig("bar_show_disconnected_badge") ~= false
      local iconPath = showBadge and "assets/obs-studio-icon-disconnected.png" or "assets/obs-studio-icon.png"
      table.insert(children, ui.row({ height = 18, align = "center" }, {
        ui.image({ path = iconPath, width = iconSize, height = iconSize, fit = "contain" }),
      }))
    else
      table.insert(children, ui.glyph({ name = iconName, size = iconSize, color = statusColor() }))
    end
  end

  if snap.recording and noctalia.getConfig("bar_show_rec_indicator") ~= false then
    table.insert(children, ui.box({
      width = 8,
      height = 8,
      radius = 4,
      fill = "error",
      opacity = (not shouldBlink() or blink) and 1 or 0,
    }))
  end

  if snap.streaming and noctalia.getConfig("bar_show_stream_indicator") ~= false then
    table.insert(children, ui.glyph({ name = "broadcast", size = 12, color = "primary" }))
  end

  if showText then
    table.insert(children, ui.label({
      text = snap.connected and truncate(snap.currentScene or "") or noctalia.tr("tooltip.disconnected"),
      fontWeight = "bold",
      color = statusColor(),
    }))
  end

  if #children == 0 and not hideIcon then
    table.insert(children, ui.glyph({ name = noctalia.getConfig("bar_icon"), size = 14, color = statusColor() }))
  end

  -- Avoid rendering an empty capsule when icon_only + hide_icon_when_running
  -- leaves no visible elements while OBS is connected and idle.
  if #children == 0 then
    barWidget.setVisible(false)
    return
  end

  barWidget.setVisible(true)
  local container = isVertical and ui.column or ui.row
  barWidget.render(container({ gap = spacing, align = "center" }, children))
  barWidget.setTooltip(tooltipRows())
end
render = render_

noctalia.state.watch(SNAPSHOT, function(value)
  if type(value) == "table" then
    snap = value
    syncTickRate()
    render()
  end
end)

function update()
  local nextVertical = barWidget.isVertical()
  local changed = nextVertical ~= isVertical
  isVertical = nextVertical
  if shouldBlink() then
    blink = not blink
    changed = true
  elseif not blink then
    blink = true
    changed = true
  end
  syncTickRate()
  if changed then
    render()
  end
end

function onConfigChanged()
  syncTickRate()
  render()
end

local ACTIONS = {
  panel = function() noctalia.togglePanel(PANEL_ID) end,
  next_scene = function() dispatch({ action = "next_scene" }) end,
  prev_scene = function() dispatch({ action = "prev_scene" }) end,
  toggle_record = function() dispatch({ action = "toggle_record" }) end,
  toggle_stream = function() dispatch({ action = "toggle_stream" }) end,
  toggle_virtualcam = function() dispatch({ action = "toggle_virtualcam" }) end,
  toggle_mute = function() dispatch({ action = "toggle_mute" }) end,
  refresh = function() dispatch({ action = "refresh" }) end,
  obs_cmd = function() dispatch({ action = "obs_cmd" }) end,
}

local function runAction(settingKey)
  local action = ACTIONS[noctalia.getConfig(settingKey)]
  if action then action() end
end

function onClick()
  runAction("action_left_click")
end

function onRightClick()
  runAction("action_right_click")
end

function onMiddleClick()
  runAction("action_middle_click")
end

function onScroll(axis, steps, startsGesture)
  if axis ~= "vertical" or not startsGesture then
    return
  end
  runAction(steps > 0 and "action_scroll_down" or "action_scroll_up")
end

syncTickRate()
render()
