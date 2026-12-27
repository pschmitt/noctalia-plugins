--!nonstrict

local shared = require("./shared.luau")

local items = {}
local errorMessage = ""
local problems = {}
local commandSerial = 0

local function applyState(state)
  if type(state) ~= "table" then return end
  items = type(state.items) == "table" and state.items or {}
  errorMessage = type(state.error) == "string" and state.error or ""
  problems = type(state.problems) == "table" and state.problems or {}
end

applyState(noctalia.state.get("ha_ai_usage.state"))

local function providerIcon(card, size, color)
  if card.image then return ui.image({ path = card.image, width = size, height = size, fit = "contain" }) end
  return ui.glyph({ name = card.glyph, size = size, color = color })
end

local function selectedCards(allCards)
  local limit = math.max(1, math.min(20, tonumber(shared.config("bar_metric_limit", 3)) or 3))
  local cards = shared.filterCards(allCards, shared.config("bar_card_filter", ""))
  return shared.selectWindow(cards, shared.config("bar_metric_window", "short"), limit)
end

local function metricText(metric)
  return (metric.label or "Usage") .. " " .. shared.displayPercent(
    metric.used,
    noctalia.getConfig("bar_show_remaining") == true
  )
end

-- The progress bar, value and reset label for one metric -- everything
-- segment() puts beside the icon/name, minus the row wrapper, so the "both"
-- window can stack two of these in a column instead of laying them out flat.
-- `stacked` shrinks the text: a single row's height is whatever the bar
-- widget's own row height budget is, but two stacked rows split that budget
-- in half, and the 11px/10px sizes below are sized for one row, not half of
-- one -- at full size they overflowed the bar's fixed height entirely,
-- dropping its capsule background (reported live, see git log).
local function metricNodes(metric, stacked)
  local nodes = {}
  if not metric then return nodes end
  if noctalia.getConfig("bar_show_progress") ~= false and metric.used ~= nil then
    nodes[#nodes + 1] = ui.progress({
      progress = metric.used / 100,
      fill = shared.colorFor(metric.used),
      track = "on_surface/0.16",
      width = tonumber(shared.config("bar_progress_width", 26)) or 26,
      height = tonumber(shared.config("bar_progress_height", 5)) or 5,
      radius = 6,
    })
  end
  if noctalia.getConfig("bar_show_value") == true then
    nodes[#nodes + 1] = ui.label({
      text = metricText(metric),
      fontSize = stacked and 9 or 11,
      fontWeight = "semibold",
      color = shared.colorFor(metric.used),
      maxLines = 1,
    })
  end
  if noctalia.getConfig("bar_show_reset") == true and metric.reset ~= "" then
    nodes[#nodes + 1] = ui.label({ text = "↻ " .. shared.resetText(metric.reset, true), fontSize = stacked and 8 or 10, color = "on_surface_variant", maxLines = 1 })
  end
  return nodes
end

-- metricForWindow always returns something (it falls back to card.primary),
-- so a category-only provider like Copilot -- with neither a "short" nor a
-- "weekly" metric of its own -- would otherwise show the same fallback quota
-- twice stacked on itself. De-duplicate down to the single row that leaves.
local function windowMetrics(card)
  local short = shared.metricForWindow(card, "short")
  local weekly = shared.metricForWindow(card, "weekly")
  local metrics = {}
  if short then metrics[#metrics + 1] = short end
  if weekly and weekly ~= short then metrics[#metrics + 1] = weekly end
  return metrics
end

local function segment(card)
  local mode = shared.config("bar_display_mode", "detailed")
  local window = shared.config("bar_metric_window", "short")
  local metrics
  if window == "both" then
    metrics = windowMetrics(card)
  else
    local chosen = shared.metricForWindow(card, window) or card.primary
    metrics = chosen and { chosen } or {}
  end
  local iconSize = tonumber(shared.config("bar_icon_size", 16)) or 16
  local leadUsed = metrics[1] and metrics[1].used or (card.primary and card.primary.used or nil)
  local children = {
    providerIcon(card, iconSize, shared.colorFor(leadUsed)),
  }
  if mode == "icon" then return ui.row({ align = "center" }, children) end
  if noctalia.getConfig("bar_show_name") == true then
    children[#children + 1] = ui.label({ text = card.label, fontSize = 11, fontWeight = "semibold", maxLines = 1 })
  end
  local gap = tonumber(shared.config("bar_spacing", 6)) or 6
  if #metrics > 1 then
    local rows = {}
    for _, metric in ipairs(metrics) do
      rows[#rows + 1] = ui.row({ align = "center", gap = gap }, metricNodes(metric, true))
    end
    local textShown = noctalia.getConfig("bar_show_value") == true or noctalia.getConfig("bar_show_reset") == true
    children[#children + 1] = ui.column({ gap = textShown and 1 or 4, justify = "center" }, rows)
  elseif metrics[1] then
    for _, node in ipairs(metricNodes(metrics[1], false)) do children[#children + 1] = node end
  end
  return ui.row({ align = "center", gap = gap }, children)
end

-- Every discovered account, whatever the bar itself is showing: the tooltip is
-- the "everything at a glance" view, so it deliberately ignores
-- bar_card_filter, bar_metric_limit and bar_metric_window. One quota per
-- line, each kept short ("Weekly 21%") — the tooltip ellipsizes wide values,
-- so reset times stay in the panel.
local function tooltip(cards)
  local rows = {}
  for _, problem in ipairs(problems) do
    rows[#rows + 1] = { key = "⚠ " .. tostring(problem.title), value = tostring(problem.detail) }
  end
  for _, card in ipairs(cards) do
    local values = {}
    for _, metric in ipairs(card.metrics) do
      if shared.isHeadline(metric) then values[#values + 1] = metricText(metric) end
    end
    if #values == 0 and card.primary then values[#values + 1] = metricText(card.primary) end
    rows[#rows + 1] = { key = card.label, value = table.concat(values, "\n") }
  end
  if #rows == 0 then rows[#rows + 1] = { key = "AI usage", value = "Waiting for Home Assistant data" } end
  if errorMessage ~= "" then rows[#rows + 1] = { key = "Status", value = errorMessage } end
  return rows
end

local function needsResetTick()
  return noctalia.getConfig("bar_show_reset") == true
    and shared.config("bar_display_mode", "detailed") ~= "icon"
end

local function syncUpdateInterval()
  noctalia.setUpdateInterval(needsResetTick() and 30000 or 3600000)
end

local function render()
  local allCards = shared.cards(items)
  local cards = selectedCards(allCards)
  local children = {}
  for _, card in ipairs(cards) do
    children[#children + 1] = segment(card)
  end
  if #children == 0 then
    children[#children + 1] = ui.glyph({ name = "chart-donut-3", size = tonumber(shared.config("bar_icon_size", 16)) or 16, color = "on_surface_variant" })
  end
  if #problems > 0 then
    local warning = { ui.glyph({ name = "alert-triangle", size = tonumber(shared.config("bar_icon_size", 16)) or 16, color = "error" }) }
    if #problems > 1 then
      warning[#warning + 1] = ui.label({ text = tostring(#problems), fontSize = 10, fontWeight = "bold", color = "error", maxLines = 1 })
    end
    children[#children + 1] = ui.row({ align = "center", gap = 2 }, warning)
  elseif errorMessage ~= "" then
    children[#children + 1] = ui.glyph({ name = "alert-circle", size = 12, color = "error" })
  end
  local gap = tonumber(shared.config("bar_spacing", 6)) or 6
  barWidget.render(ui.row({ align = "center", gap = gap * 2 }, children))
  barWidget.setTooltip(tooltip(allCards))
end

noctalia.state.watch("ha_ai_usage.state", function(value)
  applyState(value)
  render()
end)

function update()
  if not needsResetTick() then return end
  render()
end

function onConfigChanged()
  syncUpdateInterval()
  render()
end

syncUpdateInterval()
render()

function onClick()
  noctalia.togglePanel("pschmitt/ha-ai-usage:panel")
end

function onRightClick()
  commandSerial += 1
  noctalia.state.set("ha_ai_usage.command", {
    action = "refresh",
    n = tostring(noctalia.nowMs()) .. "-" .. tostring(commandSerial),
  })
end
