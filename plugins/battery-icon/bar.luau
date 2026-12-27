--!nonstrict
-- Battery icon bar & lockscreen widget — displays the pre-rendered PNG from
-- the service (percentage baked directly into the icon body).

local STATE_KEY = "battery_icon.state"
local COMMAND_KEY = "battery_icon.command"

local snapshot = noctalia.state.get(STATE_KEY) or {}
local commandSeq = 0

local function sendCommand(payload)
  commandSeq += 1
  payload.n = tostring(noctalia.nowMs()) .. "-" .. tostring(commandSeq)
  noctalia.state.set(COMMAND_KEY, payload)
end

local function tooltipRows()
  local icon = snapshot.icon or {}
  local details = snapshot.details or {}
  local status = icon.charging and noctalia.tr("tooltip.charging")
    or (details.plugged and noctalia.tr("tooltip.plugged") or "")
  local rows = {
    {
      key = noctalia.tr("tooltip.battery"),
      value = tostring(icon.percent or 0) .. "%",
    },
  }
  if status ~= "" then
    table.insert(rows, { key = noctalia.tr("tooltip.state"), value = status })
  end
  if details.health ~= nil then
    table.insert(rows, { key = noctalia.tr("tooltip.health"), value = tostring(details.health) .. "%" })
  end
  if details.thresholdStart ~= nil or details.thresholdEnd ~= nil then
    local threshold = details.thresholdStart and details.thresholdEnd
        and tostring(details.thresholdStart) .. "–" .. tostring(details.thresholdEnd)
      or tostring(details.thresholdEnd or details.thresholdStart)
    table.insert(rows, { key = noctalia.tr("tooltip.charge_limit"), value = threshold .. "%" })
  end

  local devices = details.devices or {}
  if #devices > 0 then
    table.insert(rows, { key = noctalia.tr("tooltip.other_devices"), value = tostring(#devices) })
    for _, device in devices do
      table.insert(rows, {
        key = tostring(device.label or noctalia.tr("panel.not_available")),
        value = tostring(device.percent or 0) .. "%",
      })
    end
  end
  return rows
end

local function render()
  local icon = snapshot.icon
  local details = snapshot.details or {}

  if icon == nil or icon.path == nil or icon.path == "" then
    if barWidget then
      barWidget.setVisible(false)
    elseif desktopWidget then
      desktopWidget.setVisible(false)
    end
    return
  end

  local width = tonumber(noctalia.getConfig("icon_width")) or 36
  local height = tonumber(noctalia.getConfig("icon_height")) or 18

  local children = {}
  if details.caffeineEnabled then
    table.insert(children, ui.glyph({ name = "coffee", size = 14, color = "primary" }))
  end
  table.insert(
    children,
    -- fit="contain": the rendered PNG is 128x64 (2:1, wider than the
    -- battery body itself to leave room for either the terminal or charging
    -- bolt) — without contain, a mismatched display box stretches it.
    ui.image({ path = icon.path, width = width, height = height, fit = "contain" })
  )

  if barWidget then
    barWidget.setVisible(true)
    barWidget.render(ui.row({ gap = 4, align = "center" }, children))
    barWidget.setTooltip(tooltipRows())
  elseif desktopWidget then
    desktopWidget.setVisible(true)
    desktopWidget.render(ui.row({ gap = 4, align = "center" }, children))
  end
end

noctalia.state.watch(STATE_KEY, function(val)
  if type(val) == "table" then
    snapshot = val
    render()
  end
end)

function onConfigChanged()
  render()
end

-- Configurable bar actions follow the same scroll convention as Noctalia's
-- built-in widgets: positive steps are scroll-down.
local function toggleCaffeine()
  local current = snapshot.details and snapshot.details.caffeineEnabled == true
  sendCommand({
    action = "set_caffeine",
    enabled = not current,
    showOsd = true,
  })
end

local ACTIONS = {
  panel = function()
    noctalia.togglePanel("pschmitt/battery-icon:power")
  end,
  cycle_power_profile = function()
    sendCommand({ action = "cycle_power_profile", showOsd = true })
  end,
  toggle_caffeine = toggleCaffeine,
}

local function runAction(settingKey)
  local action = ACTIONS[noctalia.getConfig(settingKey)]
  if action then
    action()
  end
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

render()
