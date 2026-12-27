--!nonstrict

-- Home Assistant in the launcher: type the prefix and the name of a device,
-- or a command such as "desk lamp 40". Shares its search with the panel.

local shared = require("./shared.luau")
local search = require("./search.luau")

local PANEL_ID = "pschmitt/ha:panel"
-- Status changes only matter while somebody is looking at the results.
local ACTIVE_MS = 60000
local REFRESH_MS = 5000
local MAX_IDLE_RESULTS = 30

local currentText = nil
local lastQueryAt = 0
local lastRefreshAt = 0
local lastSignature = nil
local liveQuery = ""
local liveRows = nil
local actions = {}
local commandSerial = 0

local function sendCommand(command)
  commandSerial += 1
  command.n = tostring(noctalia.nowMs()) .. "-launcher-" .. tostring(commandSerial)
  noctalia.state.set("ha.command", command)
end

local function readData()
  local status = noctalia.state.get("ha.status")
  local layout = noctalia.state.get("ha.layout")
  return {
    rows = type(status) == "table" and status.entities or {},
    attention = type(status) == "table" and status.attention or {},
    error = type(status) == "table" and status.error or "",
    sections = type(layout) == "table" and layout.sections or {},
    live = liveRows,
  }
end

local function entityResult(item)
  local primary = search.primary(item.row, item.configured)
  local description = search.describe(item)
  return {
    id = item.key,
    title = item.title,
    subtitle = description .. " · Enter: " .. (primary and primary.label:lower() or "show details"),
    glyph = search.glyph(item.row),
  }, primary and { command = primary.command } or { details = item.row.entity_id }
end

-- Without a query: what needs attention, then the last used room, then the rest.
local function idleItems(data)
  local placeOf, seen, items = {}, {}, {}
  for _, section in ipairs(data.sections) do
    for _, id in ipairs(section.entities or {}) do placeOf[id] = placeOf[id] or section.name end
  end
  local function add(row)
    if seen[row.entity_id] or #items >= MAX_IDLE_RESULTS then return end
    seen[row.entity_id] = true
    items[#items + 1] = {
      kind = "entity", key = "entity:" .. row.entity_id, row = row, configured = true,
      title = row.name or row.entity_id, place = placeOf[row.entity_id],
    }
  end
  for _, item in ipairs(data.attention) do add(item.row) end
  local recent = noctalia.state.get("ha.recent_section")
  for _, row in ipairs(data.rows) do
    if recent ~= nil and placeOf[row.entity_id] == recent then add(row) end
  end
  for _, row in ipairs(data.rows) do add(row) end
  return items
end

local function publish(force)
  if currentText == nil then return end
  local data = readData()
  local query = shared.trim(currentText)
  local items = query == "" and idleItems(data) or search.find(query, data)
  local results, signature = {}, { currentText }
  for index, item in ipairs(items) do
    local result, action
    if item.kind == "entity" then
      result, action = entityResult(item)
    elseif item.kind == "room" then
      result = { id = item.key, title = item.title, subtitle = search.describe(item), glyph = "home", query = item.title:lower() .. " " }
      -- The room itself is already the whole query: nothing more to show.
      if query == item.title:lower() then result = nil end
    else
      result = { id = item.key, title = item.title, subtitle = search.describe(item), glyph = item.glyph or search.glyph(item.row) }
      action = { command = item.command }
    end
    if result then
      result.score = #items - index
      results[#results + 1] = result
      actions[result.id] = action
      signature[#signature + 1] = result.id .. "\t" .. result.subtitle
    end
  end
  if #results == 0 then
    local waiting = query ~= "" and liveRows == nil
    results[1] = {
      id = "none",
      title = data.error ~= "" and "Home Assistant is not reachable"
        or waiting and "Searching Home Assistant…"
        or query == "" and "No entities configured yet"
        or "Nothing found",
      subtitle = data.error,
      glyph = data.error ~= "" and "plug-connected-x" or waiting and "hourglass" or "search",
    }
    signature[#signature + 1] = results[1].title
  end
  -- Publishing the same list again would only move the selection.
  local joined = table.concat(signature, "\n")
  if not force and joined == lastSignature then return end
  lastSignature = joined
  launcher.setResults(currentText, results)
end

function onQuery(text)
  local now = noctalia.nowMs()
  currentText = text
  lastQueryAt = now
  if now - lastRefreshAt > REFRESH_MS then
    lastRefreshAt = now
    sendCommand({ action = "refresh" })
  end
  local wanted = search.liveQuery(text)
  if wanted ~= liveQuery then
    liveQuery = wanted
    liveRows = nil
    if #wanted >= 2 then sendCommand({ action = "search", query = wanted }) else liveRows = {} end
  end
  publish(true)
end

function onActivate(id)
  local action = actions[id]
  if action == nil then return end
  if action.command then
    sendCommand(action.command)
  elseif action.details then
    noctalia.state.set("ha.open_entity", { entity_id = action.details, at = noctalia.nowMs() })
    noctalia.togglePanel(PANEL_ID)
  end
end

local function republish()
  if currentText ~= nil and noctalia.nowMs() - lastQueryAt < ACTIVE_MS then publish(false) end
end

noctalia.state.watch("ha.status", republish)

noctalia.state.watch("ha.entity_search_result", function(value)
  if type(value) ~= "table" or value.query ~= liveQuery then return end
  liveRows = type(value.rows) == "table" and value.rows or {}
  republish()
end)

noctalia.state.watch("ha.entity_search_error", function(value)
  if type(value) == "string" and value ~= "" and liveRows == nil then
    liveRows = {}
    republish()
  end
end)
