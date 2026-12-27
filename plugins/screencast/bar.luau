--!nonstrict
-- Screencast indicator bar widget — the [[widget]] entry.
--
-- Red dot + "REC" label whenever service.luau reports an active screen
-- share; hidden entirely otherwise. Clicking the widget opens the detail
-- panel defined in plugin.toml.

local state = noctalia.state.get("screencast_status") or { active = false, apps = {} }

local PULSE_FRAME_MS = 100
local IDLE_TICK_MS = 60000
local PULSE_MIN_ALPHA = 0.25

local function shouldPulse()
  return state.active == true
    and noctalia.getConfig("pulse_enabled") ~= false
    and noctalia.getConfig("animations_enabled") ~= false
end

local function pulseAlpha()
  local periodMs = math.max(300, tonumber(noctalia.getConfig("pulse_period_ms")) or 1200)
  local phase = (noctalia.nowMs() % periodMs) / periodMs
  local wave = 0.5 - 0.5 * math.cos(phase * 2 * math.pi)
  return PULSE_MIN_ALPHA + (1 - PULSE_MIN_ALPHA) * wave
end

local function tooltip()
  local apps = state.apps or {}
  local names = {}
  for _, app in ipairs(apps) do
    table.insert(names, app.name)
  end
  return #names > 0 and ("Screensharing: " .. table.concat(names, ", ")) or "Screensharing"
end

local function render()
  barWidget.setVisible(state.active == true)
  if not state.active then
    return
  end

  local dotColor = noctalia.getConfig("dot_color") or "error"
  local labelColor = noctalia.getConfig("label_color") or "error"
  local dotSize = tonumber(noctalia.getConfig("dot_size")) or 8
  local showLabel = noctalia.getConfig("show_label") ~= false
  local labelText = noctalia.getConfig("label_text")
  if labelText == nil or labelText == "" then
    labelText = "REC"
  end

  local children = {
    ui.box({
      width = dotSize,
      height = dotSize,
      radius = dotSize / 2,
      fill = dotColor,
      opacity = shouldPulse() and pulseAlpha() or 1,
    }),
  }
  if showLabel then
    children[#children + 1] = ui.label({ text = labelText, fontWeight = "bold", color = labelColor })
  end

  local container = barWidget.isVertical() and ui.column or ui.row
  barWidget.render(container({ gap = 5, align = "center" }, children))
  barWidget.setTooltip(tooltip())
end

local function syncTickRate()
  noctalia.setUpdateInterval(shouldPulse() and PULSE_FRAME_MS or IDLE_TICK_MS)
end

noctalia.state.watch("screencast_status", function(val)
  if type(val) == "table" then
    state = val
    syncTickRate()
    render()
  end
end)

function onConfigChanged()
  syncTickRate()
  render()
end

function update()
  if not shouldPulse() then
    syncTickRate()
    return
  end
  render()
end

render()
syncTickRate()
