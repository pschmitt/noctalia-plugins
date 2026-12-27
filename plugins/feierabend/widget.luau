--!nonstrict
-- Feierabend countdown lockscreen display — desktop_widget entry showing the
-- active shutdown countdown or terminal event. Hidden cleanly when inactive.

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
  if desktopWidget == nil then
    return
  end

  local specialText = eventText()
  if not state.active and specialText == nil then
    desktopWidget.setVisible(false)
    -- Keep a valid non-empty surface committed even while hidden.
    desktopWidget.render(ui.label({ text = " ", color = "on_surface/0", fontSize = 1 }))
    return
  end

  desktopWidget.setVisible(true)
  desktopWidget.render(ui.label({
    text = specialText or countdownText(),
    color = noctalia.getConfig("text_color") or "error",
    fontSize = tonumber(noctalia.getConfig("font_size")) or 24,
    fontWeight = "bold",
  }))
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
