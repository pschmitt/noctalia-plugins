--!nonstrict

-- Suggests what the user usually does around this time, or right after what
-- was just done. habits.py finds the habits in Home Assistant's logbook; this
-- decides when one is worth showing, and draws it. Nothing runs by itself.

local shared = require("./shared.luau")

local M = {}

local LEARN_MS = 6 * 3600 * 1000
local RETRY_MS = 30 * 60 * 1000
local DATA_FILE = "habits.json"
local HIDDEN_FILE = "habits-hidden.json"
local TOGETHER_SECONDS = 600
local MAX_SHOWN = 2
-- "Not today" this many times means never.
local MAX_REFUSALS = 3

local DOMAINS = { light = true, switch = true, fan = true, input_boolean = true, cover = true }
-- The state an entity must be in for an action to change something, and the
-- one that shows that it just happened.
local BEFORE = { on = "off", off = "on", open = "closed", close = "open" }
local AFTER = { on = "on", off = "off", open = "open", close = "closed" }
local VERB = { on = "Turn on", off = "Turn off", open = "Open", close = "Close" }
local DONE = { on = "turned on", off = "turned off", open = "opened", close = "closed" }
local GLYPH = { on = "power", off = "power", open = "chevron-up", close = "chevron-down" }
local NEVER_OPEN = { garage = true, gate = true, door = true }

local habits = {}
local hidden = {} -- key -> { count, day }
local nextLearnAt = 0
local learning = false

-- ── Learning (service) ───────────────────────────────────────────────────────

function M.enabled()
  return noctalia.getConfig("panel_habits") ~= false
end

function M.parse(output)
  local found = {}
  for line in tostring(output or ""):gmatch("[^\n]+") do
    local f = string.split(line, "\t")
    if f[1] == "time" and #f == 9 then
      found[#found + 1] = {
        key = table.concat({ f[2], f[3], f[4] }, "|"),
        entity_id = f[2],
        action = f[3],
        days = f[4],
        minute = tonumber(f[5]),
        first = tonumber(f[6]),
        last = tonumber(f[7]),
      }
    elseif f[1] == "pair" and #f == 7 then
      found[#found + 1] = {
        key = table.concat({ f[2], f[3], f[4], f[5] }, "|"),
        entity_id = f[2],
        action = f[3],
        after = { entity_id = f[4], action = f[5] },
      }
    end
  end
  return found
end

function M.load()
  local dir = noctalia.pluginDataDir()
  if not dir then return end
  noctalia.readFileAsync(dir .. "/" .. HIDDEN_FILE, function(data)
    local saved = type(data) == "string" and noctalia.json.decode(data) or nil
    if type(saved) == "table" then hidden = saved end
  end)
end

-- Called on every refresh; the helper itself runs a few times a day.
function M.learn(entityIds)
  local now = noctalia.nowMs()
  if learning or now < nextLearnAt then return end
  if not M.enabled() then
    habits = {}
    return
  end
  local pluginDir, dataDir = noctalia.pluginDir(), noctalia.pluginDataDir()
  if not pluginDir or not dataDir then return end
  local argv = {
    pluginDir .. "/habits.py",
    shared.trim(noctalia.getConfig("server_file")),
    shared.trim(noctalia.getConfig("token_file")),
    dataDir .. "/" .. DATA_FILE,
  }
  local options = #argv
  if noctalia.getConfig("allow_insecure_tls") == true then
    argv[#argv + 1] = "--insecure"
    options += 1
  end
  for _, id in ipairs(entityIds) do
    if DOMAINS[shared.domainOf(id)] then argv[#argv + 1] = id end
  end
  nextLearnAt = now + RETRY_MS
  if #argv == options then return end
  learning = noctalia.runAsync(argv, function(result)
    learning = false
    if result.exitCode ~= 0 then
      noctalia.log("ha: learning habits failed: " .. shared.trim(result.stderr or ""))
      return
    end
    nextLearnAt = noctalia.nowMs() + LEARN_MS
    habits = M.parse(result.stdout)
  end, 60000) == true
end

-- ── When to suggest (service) ────────────────────────────────────────────────

-- A day lasts until 04:00, as in habits.py.
local function dayOf(now)
  return os.date("*t", now - 4 * 3600)
end

local function dayKey(now)
  local day = dayOf(now)
  return string.format("%04d-%02d-%02d", day.year, day.month, day.day)
end

local function isHidden(key, now)
  local entry = hidden[key]
  if type(entry) ~= "table" then return false end
  return (tonumber(entry.count) or 0) >= MAX_REFUSALS or entry.day == dayKey(now)
end

local function changedWithin(row, now, seconds)
  local changed = tonumber(row.last_changed)
  return changed ~= nil and now - changed < seconds
end

local function timeFits(habit, row, now)
  local weekday = dayOf(now).wday
  local weekend = weekday == 1 or weekday == 7
  if habit.days == "weekday" and weekend or habit.days == "weekend" and not weekend then return false end
  local clock = os.date("*t", now)
  local late = (clock.hour * 60 + clock.min - habit.minute + 720) % 1440 - 720
  local from = -math.min((habit.minute - habit.first) % 1440, 30) - 5
  local to = (habit.last - habit.minute) % 1440 + 30
  if late < from or late > to then return false end
  -- Changed since then: the user, or an automation, already took care of it.
  return not changedWithin(row, now, math.max(1800, (late - from) * 60))
end

local function pairFits(habit, row, rows, now)
  local other = rows[habit.after.entity_id]
  return other ~= nil
    and other.state == AFTER[habit.after.action]
    and changedWithin(other, now, TOGETHER_SECONDS)
    and not changedWithin(row, now, TOGETHER_SECONDS)
end

-- rows by entity id; hiddenIds are entities the layout hides right now.
function M.suggest(rows, hiddenIds, now)
  local items, seen = {}, {}
  if not M.enabled() then return items end
  for _, habit in ipairs(habits) do
    local row = rows[habit.entity_id]
    if #items < MAX_SHOWN and row ~= nil and not seen[habit.entity_id] and not hiddenIds[habit.entity_id]
      and row.state == BEFORE[habit.action]
      and not (habit.action == "open" and NEVER_OPEN[tostring(row.device_class or "")])
      and not isHidden(habit.key, now)
    then
      local reason
      if habit.after == nil then
        if timeFits(habit, row, now) then
          reason = string.format("Usually %s around %02d:%02d", DONE[habit.action], habit.minute // 60, habit.minute % 60)
        end
      elseif pairFits(habit, row, rows, now) then
        local other = rows[habit.after.entity_id]
        reason = string.format("Usually %s after you %s %s", DONE[habit.action], VERB[habit.after.action]:lower(), other.name or habit.after.entity_id)
      end
      if reason ~= nil then
        seen[habit.entity_id] = true
        items[#items + 1] = { key = habit.key, action = habit.action, reason = reason, row = row }
      end
    end
  end
  return items
end

local function saveHidden()
  local dir = noctalia.pluginDataDir()
  if dir then noctalia.writeFile(dir .. "/" .. HIDDEN_FILE, noctalia.json.encode(hidden)) end
end

-- "Not today", or never again.
function M.hide(key, forever)
  local entry = type(hidden[key]) == "table" and hidden[key] or { count = 0 }
  entry.count = forever and MAX_REFUSALS or (tonumber(entry.count) or 0) + 1
  entry.day = dayKey(os.time())
  hidden[key] = entry
  saveHidden()
end

function M.accept(key)
  if hidden[key] == nil then return end
  hidden[key] = nil
  saveHidden()
end

function M.without(items, key)
  local rest = {}
  for _, item in ipairs(items or {}) do
    if item.key ~= key then rest[#rest + 1] = item end
  end
  return rest
end

-- ── Card (panel) ─────────────────────────────────────────────────────────────

local suggestions = {}

function M.set(items)
  suggestions = type(items) == "table" and items or {}
end

function M.current()
  return suggestions
end

-- ctx: busyGlyph, openDetails, send(command), run(command)
function M.card(item, ctx)
  local row = item.row
  local domain = shared.domainOf(row.entity_id)
  local command = domain == "cover" and { action = "cover", entity_id = row.entity_id, command = item.action }
    or { action = "toggle", entity_id = row.entity_id }
  command.habit = item.key
  return ui.row({
    key = "ha-habit-" .. item.key,
    align = "center",
    gap = 8,
    padding = 8,
    radius = 12,
    fill = "primary/0.10",
    border = "primary/0.28",
    borderWidth = 1,
    onClick = ctx.openDetails,
  }, {
    ui.row({ width = 28, align = "center", justify = "center" }, {
      ui.glyph({ name = shared.glyphFor(domain, row.icon, row.state), size = 18, color = "primary" }),
    }),
    ui.column({ flexGrow = 1, gap = 1 }, {
      ui.label({ text = row.name or row.entity_id, fontSize = 13, fontWeight = "semibold", maxLines = 1 }),
      ui.label({ text = item.reason, fontSize = 12, color = "on_surface/0.78", maxLines = 2 }),
    }),
    ui.button({
      text = VERB[item.action],
      glyph = ctx.busyGlyph or GLYPH[item.action],
      variant = "outline",
      controlSize = "sm",
      fontSize = 12,
      enabled = ctx.busyGlyph == nil,
      onClick = function() ctx.run(command) end,
    }),
    ui.button({
      glyph = "x",
      variant = "ghost",
      controlSize = "sm",
      tooltip = "Not today (right-click: never suggest this)",
      onClick = function() ctx.send({ action = "habit_hide", key = item.key }) end,
      onRightClick = function() ctx.send({ action = "habit_hide", key = item.key, forever = true }) end,
    }),
  })
end

return M
