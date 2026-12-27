--!nonstrict

local colors = require("./lib/colors.luau")

local SNAPSHOT = "fan.snapshot"
local COMMAND = "fan.command"
local PANEL_ID = "pschmitt/fan-control:panel"

local snap = noctalia.state.get(SNAPSHOT) or {
  backend = "none",
  available = false,
  temp = 0,
  mode = "auto",
  percent = 0,
  rpm = 0,
  fanCount = 0,
  fans = {},
}
local isVertical = false
local reqId = 0

local function monitorOnly()
  return noctalia.getConfig("alt_mode") == true
end

local function barIcon()
  if noctalia.getConfig("bar_icon") == "thermometer" then
    return "thermometer"
  end
  return "car-fan"
end

local function displayText()
  local mode = noctalia.getConfig("bar_display")
  local showUnits = noctalia.getConfig("bar_show_units") ~= false
  if mode == "temp" then
    return (snap.temp or 0) .. (showUnits and "°C" or "")
  elseif mode == "none" then
    return nil
  end
  return (snap.rpm or 0) .. (showUnits and " RPM" or "")
end

local function modeText()
  if monitorOnly() then
    return noctalia.tr("panel.power_profile")
  end
  if snap.mode == "full" then
    return noctalia.tr("mode.full")
  elseif snap.mode == "manual" then
    return (snap.percent or 0) .. "%"
  end
  return noctalia.tr("mode.auto")
end

local function tooltipRows()
  local rows = {
    { key = noctalia.tr("tooltip.speed"), value = (snap.rpm or 0) .. " RPM" },
    { key = noctalia.tr("tooltip.mode"), value = modeText() },
    { key = noctalia.tr("tooltip.temperature"), value = (snap.temp or 0) .. " °C" },
  }
  if (snap.fanCount or 0) > 1 then
    table.insert(rows, { key = noctalia.tr("tooltip.fans"), value = tostring(snap.fanCount) })
  end
  return rows
end

local function render()
  local children = {
    ui.glyph({ name = barIcon(), size = 14, color = colors.barColor(snap, "colorize_icon") }),
  }

  local text = (not isVertical) and displayText() or nil
  if text then
    table.insert(children, ui.label({
      text = text,
      fontWeight = "bold",
      color = colors.barColor(snap, "colorize_text"),
    }))
  end

  local container = isVertical and ui.column or ui.row
  barWidget.render(container({ gap = 6, align = "center" }, children))
  barWidget.setTooltip(tooltipRows())
end

noctalia.state.watch(SNAPSHOT, function(value)
  if type(value) == "table" then
    snap = value
    render()
  end
end)

function update()
  isVertical = barWidget.isVertical()
  render()
end

function onConfigChanged()
  render()
end

-- ── Configurable bar actions ─────────────────────────────────────────────────

local function dispatch(payload)
  reqId += 1
  payload.requestId = tostring(noctalia.nowMs()) .. "-" .. tostring(reqId)
  noctalia.state.set(COMMAND, payload)
end

local function cycleMode()
  if snap.mode == "auto" then
    dispatch({ action = "set_mode", mode = "full", showOsd = true })
  elseif snap.mode == "full" then
    dispatch({ action = "set_percent", value = snap.percent or 100, showOsd = true })
  else
    dispatch({ action = "set_mode", mode = "auto", showOsd = true })
  end
end

local function adjustPercent(direction)
  local step = tonumber(noctalia.getConfig("percent_step")) or 10
  local target = math.clamp((snap.percent or 0) + direction * step, 0, 100)
  dispatch({ action = "set_percent", value = target, showOsd = true })
end

local ACTIONS = {
  panel = function()
    noctalia.togglePanel(PANEL_ID)
  end,
  cycle_mode = cycleMode,
  increase = function() adjustPercent(1) end,
  decrease = function() adjustPercent(-1) end,
}

local function runAction(settingKey)
  local action = ACTIONS[noctalia.getConfig(settingKey)]
  if not action then
    return
  end
  -- Always allow opening the panel so users can see the unavailable message.
  if action == ACTIONS.panel then
    action()
    return
  end
  if not snap.available or monitorOnly() then
    return
  end
  action()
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

function onScroll(_axis, steps, _startsGesture)
  runAction(steps > 0 and "action_scroll_down" or "action_scroll_up")
end

noctalia.setUpdateInterval(30000)
render()
