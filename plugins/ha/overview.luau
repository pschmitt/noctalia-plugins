--!nonstrict

-- What the panel puts first: entities that need attention (the `attention`
-- rules of ha.yaml, evaluated by the service on every refresh) and the section
-- that was used last.

local shared = require("./shared.luau")

local M = {}

-- ── Attention rules (service) ────────────────────────────────────────────────

-- A rule without any test would always match, so it is dropped.
function M.validRule(rule)
  return type(rule) == "table" and type(rule.entity_id) == "string" and rule.entity_id ~= ""
    and (rule.state ~= nil or tonumber(rule.above) ~= nil or tonumber(rule.below) ~= nil)
end

local function ruleMatches(rule, row, rows, conditionMatches)
  local above, below = tonumber(rule.above), tonumber(rule.below)
  if above ~= nil or below ~= nil then
    local value = tonumber(row.state)
    if value == nil then return false end
    if above ~= nil and value <= above then return false end
    if below ~= nil and value >= below then return false end
  end
  if rule.state == nil then return true end
  return conditionMatches({ entity = rule.entity_id, state = rule.state, ["not"] = rule["not"], ["for"] = rule["for"] }, rows)
end

-- The matching rules in file order, the first one per entity.
function M.evaluate(rules, rows, conditionMatches, labels, icons)
  local items, seen = {}, {}
  for _, rule in ipairs(rules) do
    local row = rows[rule.entity_id]
    if row ~= nil and not seen[rule.entity_id] and ruleMatches(rule, row, rows, conditionMatches) then
      seen[rule.entity_id] = true
      local label, icon = labels[rule.entity_id], icons[rule.entity_id]
      if label and label ~= "" then row.name = label end
      if icon and icon ~= "" then row.icon = icon end
      -- A number changes all the time, so its age says nothing.
      local since = rule.state ~= nil and row.last_changed or nil
      items[#items + 1] = { row = row, message = rule.message, camera = rule.camera, since = since }
    end
  end
  return items
end

-- ── Attention cards (panel) ──────────────────────────────────────────────────

local attention = {}

function M.setAttention(items)
  attention = type(items) == "table" and items or {}
end

function M.attention()
  return attention
end

function M.attentionKey(entityId)
  return "ha-attention-" .. entityId
end

-- Only what makes things safer: nothing here unlocks, opens or turns on.
local function fixFor(row)
  local domain = shared.domainOf(row.entity_id)
  local state = tostring(row.state or ""):lower()
  if domain == "lock" and (state == "unlocked" or state == "open") then
    return "Lock", "lock", { action = "lock", entity_id = row.entity_id, command = "lock" }
  elseif domain == "cover" and state == "open" then
    return "Close", "chevron-down", { action = "cover", entity_id = row.entity_id, command = "close" }
  elseif (domain == "light" or domain == "switch" or domain == "fan" or domain == "input_boolean") and state == "on" then
    return "Turn off", "power", { action = "toggle", entity_id = row.entity_id }
  end
  return nil
end

local function durationText(since)
  since = tonumber(since)
  if since == nil then return "" end
  local seconds = os.time() - since
  if seconds < 60 then return "just now" end
  if seconds < 3600 then return "for " .. tostring(math.floor(seconds / 60)) .. " min" end
  if seconds < 86400 then return "for " .. tostring(math.floor(seconds / 3600)) .. " h" end
  return "for " .. tostring(math.floor(seconds / 86400)) .. " d"
end

-- ctx: selected, busyGlyph, openDetails, openMenu, run(command)
function M.attentionCard(item, ctx)
  local row = item.row
  local message = type(item.message) == "string" and item.message ~= "" and item.message or nil
  local duration = durationText(item.since)
  local detail = duration
  if message == nil or duration == "" then
    detail = shared.statusText(row)
    if duration ~= "" then detail = detail .. " · " .. duration end
  end
  local children = {
    ui.row({ width = 28, align = "center", justify = "center" }, {
      ui.glyph({ name = shared.glyphFor(shared.domainOf(row.entity_id), row.icon, row.state), size = 18, color = "error" }),
    }),
    ui.column({ flexGrow = 1, gap = 1 }, {
      ui.label({ text = message or row.name or row.entity_id, fontSize = 13, fontWeight = "semibold", maxLines = 1 }),
      ui.label({ text = detail, fontSize = 12, color = "on_surface/0.78", maxLines = 1 }),
    }),
  }
  local label, glyph, command = fixFor(row)
  if label ~= nil then
    children[#children + 1] = ui.button({
      text = label,
      glyph = ctx.busyGlyph or glyph,
      variant = "outline",
      controlSize = "sm",
      fontSize = 12,
      enabled = ctx.busyGlyph == nil,
      onClick = function() ctx.run(command) end,
    })
  end
  return ui.row({
    key = M.attentionKey(row.entity_id),
    align = "center",
    gap = 8,
    padding = 8,
    radius = 12,
    fill = "error/0.13",
    border = ctx.selected and "primary" or "error/0.35",
    borderWidth = 1,
    onClick = ctx.openDetails,
  }, children)
end

-- ── Last used section ────────────────────────────────────────────────────────

local recentSection = nil

-- Taken over when the panel opens, so nothing moves while it is in use.
function M.setRecentSection(name)
  recentSection = type(name) == "string" and name ~= "" and name or nil
end

function M.startsCollapsed(section)
  return section.collapsed == true and section.name ~= recentSection
end

-- Section indexes: the last used one first, the others in file order.
function M.sectionOrder(sections)
  local order, first = {}, nil
  for index, section in ipairs(sections) do
    if first == nil and recentSection ~= nil and section.name == recentSection then
      first = index
    else
      order[#order + 1] = index
    end
  end
  if first ~= nil then table.insert(order, 1, first) end
  return order
end

-- Commands that count as using an entity.
M.USE_ACTIONS = {
  toggle = true,
  cover = true,
  set_cover_position = true,
  set_brightness = true,
  set_color = true,
  set_color_temperature = true,
  set_temperature = true,
  set_percentage = true,
  oscillate = true,
  direction = true,
  lock = true,
  media = true,
  bar_service = true,
  panel_service = true,
}

return M
