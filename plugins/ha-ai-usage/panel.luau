--!nonstrict

local shared = require("./shared.luau")

local items = {}
local errorMessage = ""
local problems = {}
local lastRefreshedAt = 0
local panelOpen = false

local function applyState(state)
  if type(state) ~= "table" then return false end
  items = type(state.items) == "table" and state.items or {}
  errorMessage = type(state.error) == "string" and state.error or ""
  problems = type(state.problems) == "table" and state.problems or {}
  local refreshedAt = tonumber(state.refreshed_at) or 0
  local completed = state.refreshing ~= true and (refreshedAt ~= lastRefreshedAt or errorMessage ~= "")
  if refreshedAt > 0 then lastRefreshedAt = refreshedAt end
  return completed
end

applyState(noctalia.state.get("ha_ai_usage.state"))

local function animationsEnabled()
  return noctalia.getConfig("animations_enabled") ~= false
end

local function providerIcon(card, size, color)
  if card.image then return ui.image({ path = card.image, width = size, height = size, fit = "contain" }) end
  return ui.glyph({ name = card.glyph, size = size, color = color })
end

-- The reset-countdown ring on the left, usage percentage on the right (a
-- linear bar): the bar answers "how much is used", the ring answers "how
-- long until it's back", and neither substitutes for the other.
local function ringVisual(metric, size, compact)
  local fraction, hasWindow = shared.ringFraction(metric)
  local color = shared.ringColor(fraction, hasWindow)
  return ui.row({
    width = size,
    height = size,
    align = "center",
    justify = "center",
    tooltip = shared.ringTooltip(metric),
  }, {
    ui.ring({
      width = size,
      height = size,
      progress = fraction,
      fill = color,
      track = "on_surface/0.16",
      thickness = compact and 5.5 or 7,
    }),
  })
end

-- Windowless metrics (Copilot's category quotas) have no countdown to draw,
-- but they belong in the same column as the rings: an empty box the width of
-- one keeps their label, bar and countdown on the same left edge.
local function ringSlot(metric, size, compact)
  if shared.windowSeconds(metric.window) == nil then
    -- Explicitly zero-alpha: a fill-less ui.box still paints a hairline.
    return ui.box({ width = size, height = size, fill = "on_surface/0" })
  end
  return ringVisual(metric, size, compact)
end

-- The text side of a ring card: headline, bar, reset countdown, pace.
-- Compact mode keeps all four, including the absolute-reset tack-on -- it
-- only shrinks fonts/gaps to fit more providers per screen.
local function ringLines(metric, compact)
  local color = shared.colorFor(metric.used)
  local heading = {
    ui.label({ text = metric.label, fontSize = compact and 12 or 13, fontWeight = "bold", maxLines = 1 }),
  }
  if metric.pace ~= nil then
    local paceColor = shared.paceColor(metric.pace)
    heading[#heading + 1] = ui.row({ align = "center", gap = 3, tooltip = shared.paceTooltip(metric.pace) }, {
      ui.glyph({ name = shared.paceGlyph(metric.pace), size = compact and 9 or 10, color = paceColor }),
      ui.label({ text = shared.paceText(metric.pace), fontSize = compact and 9 or 10, color = paceColor, maxLines = 1 }),
    })
  end
  local lines = {
    ui.row({ align = "center", gap = 6 }, {
      ui.row({ align = "center", gap = 6, flexGrow = 1 }, heading),
      ui.label({ text = shared.displayPercent(metric.used, false), fontSize = compact and 12 or 13, fontWeight = "bold", color = color, maxLines = 1 }),
    }),
  }
  if metric.used ~= nil then
    lines[#lines + 1] = ui.progress({ progress = metric.used / 100, fill = color, track = "on_surface/0.16", height = compact and 4 or 6, radius = 6 })
  end
  local resetLine = "—"
  if metric.reset ~= "" then
    resetLine = "Reset " .. shared.resetText(metric.reset)
    if shared.config("reset_time_format", "relative") == "relative" then
      resetLine ..= " · " .. shared.resetAbsoluteText(metric.reset)
    end
  end
  local fullReset = shared.resetFullText(metric.reset)
  local resetNode = ui.label({ text = resetLine, fontSize = compact and 10 or 11, color = "on_surface_variant", maxLines = 1 })
  if fullReset ~= nil then
    lines[#lines + 1] = ui.row({ tooltip = "Resets " .. fullReset }, { resetNode })
  else
    lines[#lines + 1] = resetNode
  end
  return lines
end

local RING_DISPLAY_SIZE = 34
local RING_DISPLAY_SIZE_COMPACT = 28
-- Leave a wider gutter between side-by-side quota columns.
local PANEL_METRIC_GAP = 30

local function panelColumns()
  return math.max(1, math.min(2, tonumber(noctalia.getConfig("panel_columns")) or 1))
end

local function metricWidget(metric, compact)
  local tooltipParts = {}
  local fullReset = shared.resetFullText(metric.reset)
  if fullReset ~= nil then tooltipParts[#tooltipParts + 1] = "Resets " .. fullReset end
  local paceTip = shared.paceTooltip(metric.pace)
  if paceTip ~= nil then tooltipParts[#tooltipParts + 1] = paceTip end
  return ui.row({
    align = "center",
    gap = compact and 8 or 10,
    flexGrow = 1,
  }, {
    ringSlot(metric, compact and RING_DISPLAY_SIZE_COMPACT or RING_DISPLAY_SIZE, compact),
    ui.column({
      gap = 3,
      flexGrow = 1,
      tooltip = #tooltipParts > 0 and table.concat(tooltipParts, "\n") or nil,
    }, ringLines(metric, compact)),
  })
end

local function ringCard(metrics, compact, columns)
  local rows = {}
  local currentRow = {}

  local function appendRow(rowMetrics)
    local widgets = {}
    for _, metric in ipairs(rowMetrics) do
      widgets[#widgets + 1] = metricWidget(metric, compact)
    end
    if columns == 2 and #rowMetrics == 1 then
      widgets[#widgets + 1] = ui.box({ flexGrow = 1 })
    end
    rows[#rows + 1] = ui.row({
      gap = PANEL_METRIC_GAP,
      align = "start",
      flexGrow = 1,
    }, widgets)
  end

  for _, metric in ipairs(metrics) do
    currentRow[#currentRow + 1] = metric
    if #currentRow >= columns then
      appendRow(currentRow)
      currentRow = {}
    end
  end
  if #currentRow > 0 then
    appendRow(currentRow)
  end
  local metricLayout = ui.column({
    gap = compact and 6 or 8,
    align = "stretch",
    flexGrow = 1,
  }, rows)
  return ui.column({
    gap = 0,
    align = "stretch",
    radius = compact and 10 or 12,
    padding = compact and 7 or 10,
    flexGrow = 1,
  }, { metricLayout })
end

local function card(card, compact, allMetrics, columns)
  local headline, rest = {}, {}
  for _, metric in ipairs(card.metrics) do
    if shared.isHeadline(metric) then
      headline[#headline + 1] = metric
    else
      rest[#rest + 1] = metric
    end
  end
  if #headline == 0 and card.primary ~= nil and card.primary.reset ~= "" then
    headline[#headline + 1] = card.primary
    for i, metric in ipairs(rest) do
      if metric == card.primary then
        table.remove(rest, i)
        break
      end
    end
  end
  local primaryUsed = card.primary and card.primary.used or nil
  local titleRow = {
    providerIcon(card, compact and 14 or 18, shared.colorFor(primaryUsed)),
    ui.label({ text = card.label, fontSize = compact and 13 or 15, fontWeight = "bold", flexGrow = 1 }),
  }
  local bankedText = shared.bankedResetsText(card.bankedAvailable, card.bankedExpiry)
  if bankedText ~= nil then
    local bankedFull = shared.resetFullText(card.bankedExpiry)
    titleRow[#titleRow + 1] = ui.row({
      align = "center",
      gap = 4,
      tooltip = bankedFull and ("Next banked reset expires " .. bankedFull) or nil,
    }, {
      ui.glyph({ name = "ticket", size = compact and 10 or 11, color = "on_surface_variant" }),
      ui.label({ text = bankedText, fontSize = compact and 9 or 10, color = "on_surface_variant", maxLines = 1 }),
    })
  end
  local sections = {
    ui.row({ align = "center", gap = compact and 6 or 8 }, titleRow),
  }
  if #headline > 0 or (allMetrics and #rest > 0) then
    local ordered = {}
    for _, metric in ipairs(headline) do ordered[#ordered + 1] = metric end
    if allMetrics then
      for _, metric in ipairs(rest) do ordered[#ordered + 1] = metric end
    end
    sections[#sections + 1] = ringCard(ordered, compact, columns)
  end
  return ui.column({
    fill = "surface_container/0.58",
    radius = compact and 11 or 14,
    padding = compact and 8 or 12,
    gap = compact and 6 or 9,
  }, sections)
end

-- Refreshing: rotate the refresh glyph smoothly on the frame tick while a
-- refresh is in flight (when animations_enabled is true), or fall back to a
-- static icon with a 1s timeout guard when animations are disabled.
local REFRESH_TIMEOUT_MS = 8000
local SPIN_STEP_MS = 50
local SPIN_DEG_PER_STEP = 30
local refreshingSince = nil
local spinAngle = 0
local spinElapsedMs = 0
local commandSerial = 0

local function refreshGlyph()
  if refreshingSince ~= nil and animationsEnabled() then
    return ui.glyph({ name = "refresh", rotation = spinAngle })
  end
  return "refresh"
end

local function syncRefreshTicks()
  local active = panelOpen and refreshingSince ~= nil
  local animate = active and animationsEnabled()
  panel.setNeedsFrameTick(animate)
  panel.setWantsSecondTicks(active and not animate)
end

-- The nonce keeps two identical commands distinct state values, so a second
-- click on refresh reaches the service's watcher.
local function sendCommand(action, path)
  commandSerial += 1
  noctalia.state.set("ha_ai_usage.command", { action = action, path = path, n = tostring(noctalia.nowMs()) .. "-" .. tostring(commandSerial) })
end

local function problemRow(problem, compact)
  return ui.row({ fill = "error/0.1", radius = 10, paddingH = 10, paddingV = compact and 6 or 8, align = "center", gap = 8 }, {
    ui.glyph({ name = "alert-triangle", size = compact and 14 or 16, color = "error" }),
    ui.column({ gap = 1, flexGrow = 1 }, {
      ui.label({ text = tostring(problem.title), fontSize = compact and 12 or 13, fontWeight = "bold", color = "error", maxLines = 1 }),
      ui.label({ text = tostring(problem.detail), fontSize = compact and 10 or 11, color = "on_surface_variant", maxLines = 2 }),
    }),
    ui.button({
      glyph = "puzzle",
      text = "Integration",
      variant = "ghost",
      controlSize = "sm",
      tooltip = "Open the integration in Home Assistant",
      onClick = function() sendCommand("open_ha", "/config/integrations/integration/" .. tostring(problem.domain)) end,
    }),
  })
end

local function render()
  if not panelOpen then return end
  syncRefreshTicks()
  local compact = noctalia.getConfig("panel_compact") == true
  local allMetrics = noctalia.getConfig("panel_all_metrics") ~= false
  local columns = panelColumns()
  local header = ui.row({ align = "center", justify = "space_between" }, {
    ui.row({ align = "center", gap = 10 }, {
      ui.row({ align = "center", justify = "center", width = 36, height = 36, fill = "primary/0.15", radius = 11 }, {
        ui.glyph({ name = "chart-donut-3", size = 19, color = "primary" }),
      }),
      ui.column({ gap = 1 }, {
        ui.label({ text = "AI usage", fontSize = 17, fontWeight = "bold" }),
        ui.row({ align = "center", gap = 4 }, {
          ui.label({ text = "Home Assistant", fontSize = 11, color = "on_surface_variant" }),
          ui.button({
            glyph = "external-link",
            variant = "ghost",
            width = 18,
            height = 18,
            glyphSize = 11,
            tooltip = "Open in Home Assistant",
            onClick = "onOpenHa",
          }),
        }),
      }),
    }),
    ui.row({ align = "center", gap = 2 }, {
      ui.button({ glyph = refreshGlyph(), variant = "ghost", tooltip = "Refresh now", enabled = refreshingSince == nil, onClick = "onRefresh" }),
      ui.button({ glyph = "settings", variant = "ghost", tooltip = "Plugin settings", onClick = "onSettings" }),
      ui.button({ glyph = "x", variant = "ghost", tooltip = "Close", onClick = "onCloseClicked" }),
    }),
  })
  local cards = shared.filterCards(shared.cards(items), shared.config("panel_card_filter", ""))
  local content = {}
  for _, item in ipairs(cards) do content[#content + 1] = card(item, compact, allMetrics, columns) end
  if #content == 0 then content[#content + 1] = ui.label({ text = "No active AI usage metrics were discovered.", color = "on_surface_variant" }) end
  local children = { header }
  if errorMessage ~= "" then
    children[#children + 1] = ui.row({ fill = "error/0.08", radius = 8, paddingH = 9, paddingV = 6, align = "center", gap = 6 }, {
      ui.glyph({ name = "alert-circle", size = 12, color = "error" }),
      ui.label({ text = errorMessage, fontSize = 11, color = "error", maxLines = 1, flexGrow = 1 }),
      ui.button({
        glyph = refreshGlyph(),
        variant = "ghost",
        controlSize = "sm",
        tooltip = "Retry connection",
        enabled = refreshingSince == nil,
        onClick = "onRefresh",
      }),
    })
  end
  for _, problem in ipairs(problems) do
    children[#children + 1] = problemRow(problem, compact)
  end
  children[#children + 1] = ui.scroll({ gap = compact and 6 or 10 }, content)
  panel.render(ui.column({ padding = compact and 10 or 14, gap = compact and 6 or 10 }, children))
end

noctalia.state.watch("ha_ai_usage.state", function(value)
  local completed = applyState(value)
  if completed then
    refreshingSince = nil
    spinAngle = 0
    spinElapsedMs = 0
  end
  render()
end)

function onConfigChanged() render() end

function onOpen()
  panelOpen = true
  refreshingSince = noctalia.nowMs()
  spinAngle = 0
  spinElapsedMs = 0
  sendCommand("refresh")
  render()
end

function onClose()
  panelOpen = false
  refreshingSince = nil
  spinAngle = 0
  spinElapsedMs = 0
  panel.setNeedsFrameTick(false)
  panel.setWantsSecondTicks(false)
end

function update()
  if refreshingSince ~= nil and noctalia.nowMs() - refreshingSince >= REFRESH_TIMEOUT_MS then
    refreshingSince = nil
    spinAngle = 0
    spinElapsedMs = 0
    render()
  end
end

function onFrameTick(deltaMs)
  if refreshingSince == nil or not animationsEnabled() then
    syncRefreshTicks()
    return
  end
  local changed = false
  if noctalia.nowMs() - refreshingSince >= REFRESH_TIMEOUT_MS then
    refreshingSince = nil
    spinAngle = 0
    spinElapsedMs = 0
    changed = true
  else
    spinElapsedMs += tonumber(deltaMs) or SPIN_STEP_MS
    if spinElapsedMs >= SPIN_STEP_MS then
      local steps = math.floor(spinElapsedMs / SPIN_STEP_MS)
      spinElapsedMs = spinElapsedMs % SPIN_STEP_MS
      spinAngle = (spinAngle + steps * SPIN_DEG_PER_STEP) % 360
      changed = true
    end
  end
  if changed then render() end
end

function onRefresh()
  refreshingSince = noctalia.nowMs()
  spinAngle = 0
  spinElapsedMs = 0
  render()
  sendCommand("refresh")
end

function onOpenHa() sendCommand("open_dashboard") end
function onSettings() noctalia.openSettings() end
function onCloseClicked() panel.close() end
