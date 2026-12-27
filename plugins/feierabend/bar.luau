--!nonstrict
-- Feierabend countdown bar widget — compact pill shown only while the
-- countdown is armed or displaying a transient cancelled/achieved event.

local STATE_KEY = "feierabend_countdown"
local state = noctalia.state.get(STATE_KEY) or { active = false, seconds = 0, event = "" }

local function eventText()
  if state.event == "cancelled" then
    return noctalia.tr("event.cancelled")
  elseif state.event == "achieved" then
    return noctalia.tr("event.achieved")
  end
  return nil
end

local function countdownText()
  local template = noctalia.getConfig("text_template")
  if type(template) ~= "string" or template == "" then
    template = "🍻 {seconds}s before Feierabend"
  end
  return (template:gsub("{seconds}", tostring(math.floor(state.seconds or 0))))
end

local function render()
  if barWidget == nil then
    return
  end

  local specialText = eventText()
  if not state.active and specialText == nil then
    barWidget.setVisible(false)
    barWidget.clearTooltip()
    return
  end

  local color = noctalia.getConfig("text_color") or "error"
  local label = specialText or (tostring(math.floor(state.seconds or 0)) .. "s")
  local container = barWidget.isVertical() and ui.column or ui.row

  barWidget.setVisible(true)
  barWidget.render(container({ gap = 6, align = "center" }, {
    ui.glyph({ name = "beer", size = 14, color = color }),
    ui.label({ text = label, fontWeight = "bold", color = color }),
  }))
  barWidget.setTooltip({
    {
      key = noctalia.tr(specialText and "tooltip.status" or "tooltip.countdown"),
      value = specialText or countdownText(),
    },
  })
end

noctalia.state.watch(STATE_KEY, function(val)
  if type(val) == "table" then
    state = val
    render()
  end
end)

function onConfigChanged()
  render()
end

render()
