--!nonstrict
-- Every Home Assistant request this service makes is scoped to a bounded set
-- of entities -- either the user's own configured handful, or one page of a
-- domain-filtered browse -- and never the instance's full entity list. See
-- plugin.toml's browser_page_size comment for why: a whole-instance
-- `/api/states` dump is both rejected by HA's own template output-length cap
-- and, when it isn't, too large for Noctalia to decode in one script tick on
-- an instance with several thousand entities.

local shared = require("./shared.luau")
local layoutFile = require("./layout.luau")
local overview = require("./overview.luau")
local habits = require("./habits.luau")

local generation = 0
local statusRequestActive = false
local statusRequestSince = 0
local STATUS_TIMEOUT_MS = 45000
local MAX_HISTORY_BODY_BYTES = 512 * 1024

-- Secrets are read asynchronously via readFileAsync through a short per-path
-- cache so a busy disk never stalls the plugin VM past Noctalia's CPU budget.
local SECRET_TTL_MS = 60000
local secretCache = {}

local function readSecretAsync(setting, callback)
  local path = shared.trim(noctalia.getConfig(setting))
  if path == "" then
    callback(nil, "not configured")
    return
  end
  local cached = secretCache[path]
  local now = noctalia.nowMs()
  if cached ~= nil and now - cached.at < SECRET_TTL_MS then
    callback(cached.value, nil)
    return
  end
  local queued = noctalia.readFileAsync(path, function(content, err)
    local value = content and shared.trim(content) or ""
    if value == "" then
      secretCache[path] = nil
      callback(nil, err or "empty or unreadable")
      return
    end
    secretCache[path] = { value = value, at = noctalia.nowMs() }
    callback(value, nil)
  end)
  if not queued then
    callback(nil, "secret read queue full")
  end
end

local function withCredentials(callback)
  local server, serverErr = nil, nil
  local token, tokenErr = nil, nil
  local pending = 2
  local function done()
    pending -= 1
    if pending > 0 then return end
    if not server or not token then
      callback(nil, nil, "Home Assistant " .. (serverErr or tokenErr or "credentials are unavailable"))
      return
    end
    callback((server:gsub("/+$", "")), token, nil)
  end
  readSecretAsync("server_file", function(value, err)
    server, serverErr = value, err
    done()
  end)
  readSecretAsync("token_file", function(value, err)
    token, tokenErr = value, err
    done()
  end)
end

local function haRequest(server, token, body, callback)
  return noctalia.http({
    url = server .. "/api/template",
    method = "POST",
    headers = { "Authorization: Bearer " .. token, "Content-Type: application/json" },
    body = noctalia.json.encode({ template = body }),
    allow_insecure_tls = noctalia.getConfig("allow_insecure_tls") == true,
  }, callback)
end

-- ── Layout persistence ───────────────────────────────────────────────────────
-- The config file is declarative and read-only from the plugin's point of
-- view. The state file is the writable overlay, just like Noctalia's own
-- config.toml/settings.toml split. Once the panel changes anything, the state
-- file becomes authoritative until it is removed, allowing a user to try
-- changes in the panel without mutating a Home Manager-managed config file.
local CONFIG_FILE = "ha.yaml"
local STATE_FILE = "layout.yaml"
local RECENT_SECTION_FILE = "recent-section"

local configuredEntities = {}
local sections = {}
local labels = {}
local icons = {}
local entityConditions = {}
local entityRemotes = {}
local panelControls = {}
local domainControls = {}
local stateAttributes = {}
local stateTemplates = {}
local favoritePositions = {}
local layoutBarItems = {}
local layoutBarIcon = nil
local barTargetEntity = nil
local barActions = {}
local automations = {}
local attentionRules = {}
local recentSection = nil
local currentRows = {}
local layoutLoadGeneration = 0
local entitySearchGeneration = 0
local activeDetailsEntityId = nil
local cameraImagePaths = {}
local cameraRequestGeneration = {}
local detailsRequestGeneration = 0
local relatedRequestGeneration = 0
local logbookRequestGeneration = 0
local lastLogbookEntityId = nil
local lastLogbookFetchedAt = 0
local historyRequestGeneration = 0
local lastHistoryEntityId = nil
local lastHistoryFetchedAt = 0
local fetchDetails
local intervalMs

-- A details page is deliberately more eager than the normal bar refresh:
-- controls should settle visibly within a couple of seconds after a service
-- call, while the regular interval remains relaxed when no details page is open.
local DETAILS_REFRESH_INTERVAL_MS = 2000

-- Consolidated status snapshot: published in one noctalia.state.set call so
-- bar.luau and panel.luau wake once per refresh instead of seven times.
local currentStatus = {
  entities = {},
  bar_items = {},
  attention = {},
  suggestions = {},
  hidden = {},
  section_visibility = {},
  error = "",
  refreshing = false,
  refreshed_at = nil,
}

local function publishStatus(patch)
  if type(patch) == "table" then
    if patch.entities ~= nil then currentStatus.entities = patch.entities end
    if patch.bar_items ~= nil then currentStatus.bar_items = patch.bar_items end
    if patch.attention ~= nil then currentStatus.attention = patch.attention end
    if patch.suggestions ~= nil then currentStatus.suggestions = patch.suggestions end
    if patch.hidden ~= nil then currentStatus.hidden = patch.hidden end
    if patch.section_visibility ~= nil then currentStatus.section_visibility = patch.section_visibility end
    if patch.error ~= nil then currentStatus.error = patch.error end
    if patch.refreshing ~= nil then currentStatus.refreshing = patch.refreshing end
    if patch.refreshed_at ~= nil then currentStatus.refreshed_at = patch.refreshed_at end
  end
  noctalia.state.set("ha.status", {
    entities = currentStatus.entities,
    bar_items = currentStatus.bar_items,
    attention = currentStatus.attention,
    suggestions = currentStatus.suggestions,
    hidden = currentStatus.hidden,
    section_visibility = currentStatus.section_visibility,
    error = currentStatus.error,
    refreshing = currentStatus.refreshing,
    refreshed_at = currentStatus.refreshed_at,
  })
end

local function publishError(message)
  publishStatus({
    error = message,
    refreshing = false,
  })
end

local function xdgPath(variable, fallback)
  local value = noctalia.getenv(variable)
  if type(value) ~= "string" or value == "" then value = noctalia.getenv("HOME") .. fallback end
  return value
end

local function configPath()
  return xdgPath("XDG_CONFIG_HOME", "/.config") .. "/noctalia/" .. CONFIG_FILE
end

local function statePath()
  local dir, err = noctalia.pluginDataDir()
  if not dir then
    noctalia.log("ha: cannot resolve plugin data dir: " .. tostring(err))
    return nil
  end
  return dir .. "/" .. STATE_FILE
end

local function emptyLayout()
  return {
    entities = {},
    entity_conditions = {},
    sections = {},
    labels = {},
    icons = {},
    entity_remotes = {},
    panel_controls = {},
    domain_controls = {},
    state_attributes = {},
    state_templates = {},
    favorite_positions = {},
    bar_items = {},
    bar_icon = nil,
    bar_target = nil,
    bar_actions = {},
    automations = {},
  }
end

-- Single consolidated layout publish (replaces 10 individual state.set calls).
local function publishLayout()
  noctalia.state.set("ha.layout", {
    configured = configuredEntities,
    sections = sections,
    entity_remotes = entityRemotes,
    panel_controls = panelControls,
    domain_controls = domainControls,
    favorite_positions = favoritePositions,
    bar_target = barTargetEntity,
    bar_actions = barActions,
    bar_config = layoutBarItems,
    bar_icon = layoutBarIcon,
  })
end

local function applyLayout(layout)
  configuredEntities = layout.entities or {}
  sections = layout.sections or {}
  labels = layout.labels or {}
  icons = layout.icons or {}
  entityConditions = layout.entity_conditions or {}
  entityRemotes = layout.entity_remotes or {}
  panelControls = layout.panel_controls or {}
  domainControls = layout.domain_controls or {}
  stateAttributes = layout.state_attributes or {}
  stateTemplates = layout.state_templates or {}
  favoritePositions = layout.favorite_positions or {}
  barTargetEntity = layout.bar_target
  barActions = layout.bar_actions or {}
  layoutBarItems = layout.bar_items or {}
  layoutBarIcon = layout.bar_icon
  automations = layout.automations or {}
  publishLayout()
end

local function currentLayout()
  return {
    entities = configuredEntities,
    entity_conditions = entityConditions,
    sections = sections,
    labels = labels,
    icons = icons,
    entity_remotes = entityRemotes,
    panel_controls = panelControls,
    domain_controls = domainControls,
    state_attributes = stateAttributes,
    state_templates = stateTemplates,
    favorite_positions = favoritePositions,
    bar_target = barTargetEntity,
    bar_actions = barActions,
    bar_items = layoutBarItems,
    bar_icon = layoutBarIcon,
    automations = automations,
  }
end

local function saveLayout()
  local path = statePath()
  if not path then return false end
  local ok, writeErr = noctalia.writeFile(path, layoutFile.serialize(currentLayout()))
  if not ok then
    noctalia.log("ha: failed to save layout: " .. tostring(writeErr))
    return false
  end
  publishLayout()
  return true
end

local function readLayoutAsync(path, callback)
  if not path or path == "" then
    callback(nil)
    return
  end
  local queued = noctalia.readFileAsync(path, function(data, _err)
    if type(data) ~= "string" or data == "" then
      callback(nil)
      return
    end
    local parsed = layoutFile.parse(data)
    callback(type(parsed) == "table" and parsed or nil)
  end)
  if not queued then
    callback(nil)
  end
end

-- The panel cannot edit these, so they always come from the declarative file.
local function applyAttention(layout)
  attentionRules = {}
  for _, rule in ipairs(layout and layout.attention or {}) do
    if overview.validRule(rule) then
      attentionRules[#attentionRules + 1] = rule
    else
      noctalia.log("ha: ignoring an attention rule without entity_id or without state, above or below")
    end
  end
end

local function loadLayoutAsync(onDone)
  layoutLoadGeneration += 1
  local loadGen = layoutLoadGeneration
  -- State wins over config. This is intentional: it mirrors Noctalia's own
  -- runtime overrides and means declarative changes take effect after the
  -- state overlay is removed.
  readLayoutAsync(statePath(), function(stateLayout)
    if loadGen ~= layoutLoadGeneration then return end
    readLayoutAsync(configPath(), function(configLayout)
      if loadGen ~= layoutLoadGeneration then return end
      applyAttention(configLayout)
      applyLayout(stateLayout or configLayout or emptyLayout())
      if onDone then onDone() end
    end)
  end)
end

local function hasEntity(entityId)
  for _, id in ipairs(configuredEntities) do
    if id == entityId then return true end
  end
  return false
end

local function conditionEntityIds()
  local ids = {}
  for _, condition in pairs(entityConditions) do
    if type(condition) == "table" and type(condition.entity) == "string" then
      ids[condition.entity] = true
    end
  end
  for _, section in ipairs(sections) do
    local condition = section.when
    if type(condition) == "table" and type(condition.entity) == "string" then
      ids[condition.entity] = true
    end
  end
  for _, item in ipairs(layoutBarItems) do
    local condition = item.conditions
    if type(condition) == "table" and type(condition.entity) == "string" then
      ids[condition.entity] = true
    end
  end
  return ids
end

local function queryIds()
  local ids = {}
  for _, entityId in ipairs(configuredEntities) do ids[entityId] = true end
  for _, item in ipairs(layoutBarItems) do
    ids[item.entity_id] = true
    if type(item.total_entity_id) == "string" then ids[item.total_entity_id] = true end
    for _, detailId in ipairs(item.details or {}) do ids[detailId] = true end
  end
  for entityId in pairs(conditionEntityIds()) do ids[entityId] = true end
  for _, rule in ipairs(attentionRules) do ids[rule.entity_id] = true end
  for _, automation in ipairs(automations) do
    for _, trigger in ipairs(automation.triggers or {}) do
      local triggerIds = trigger.entity_id
      if type(triggerIds) == "string" then
        ids[triggerIds] = true
      elseif type(triggerIds) == "table" then
        for _, entityId in ipairs(triggerIds) do
          if type(entityId) == "string" and entityId ~= "" then ids[entityId] = true end
        end
      end
    end
  end
  local ordered = {}
  for entityId in pairs(ids) do ordered[#ordered + 1] = entityId end
  table.sort(ordered)
  return ordered
end

local function stateMatches(actual, expected)
  if type(expected) == "table" then
    for _, candidate in ipairs(expected) do
      if tostring(actual or "") == tostring(candidate) then return true end
    end
    return false
  end
  return tostring(actual or "") == tostring(expected)
end

local function conditionMatches(condition, states)
  if type(condition) ~= "table" or type(condition.entity) ~= "string" or condition.state == nil then
    return true
  end
  local record = states[condition.entity]
  local state = record
  if type(record) == "table" then state = record.state end
  local matches = stateMatches(state, condition.state)
  if condition["not"] == true then matches = not matches end
  if not matches then return false end

  local duration = condition["for"]
  if duration == nil then return true end
  local seconds
  if type(duration) == "number" then
    seconds = duration
  else
    local text = shared.trim(duration)
    local hours, minutes, remainder = text:match("^(%d+):(%d+):(%d+)$")
    if hours then
      seconds = tonumber(hours) * 3600 + tonumber(minutes) * 60 + tonumber(remainder)
    else
      local simpleMinutes, simpleSeconds = text:match("^(%d+):(%d+)$")
      if simpleMinutes then
        seconds = tonumber(simpleMinutes) * 60 + tonumber(simpleSeconds)
      else
        seconds = tonumber(text)
      end
    end
  end
  if not seconds or seconds <= 0 then return true end
  local changedAt = type(record) == "table" and tonumber(record.last_changed) or nil
  return changedAt ~= nil and os.time() - changedAt >= seconds
end

local function replaceAutomationTokens(text, entityId, oldState, newState)
  text = tostring(text or "")
  local tokens = {
    ["{{ trigger.entity_id }}"] = entityId,
    ["{{ trigger.from_state.state }}"] = oldState,
    ["{{ trigger.to_state.state }}"] = newState,
  }
  for token, value in pairs(tokens) do
    text = text:gsub(token:gsub("([%(%)%.%+%-%*%?%[%]%^%$%%])", "%%%1"), function() return tostring(value or "") end)
  end
  return text
end

local function notifyAutomationTransitions(previousRows, nextRows)
  for _, automation in ipairs(automations) do
    local matchingTransition = nil
    for _, trigger in ipairs(automation.triggers or {}) do
      if trigger.platform == nil or trigger.platform == "state" then
        local triggerIds = trigger.entity_id
        if type(triggerIds) == "string" then triggerIds = { triggerIds } end
        for _, entityId in ipairs(type(triggerIds) == "table" and triggerIds or {}) do
          local previous = previousRows[entityId]
          local current = nextRows[entityId]
          if previous and current and previous.state ~= current.state
            and (trigger.from == nil or stateMatches(previous.state, trigger.from))
            and (trigger.to == nil or stateMatches(current.state, trigger.to)) then
            matchingTransition = { entity_id = entityId, from = previous.state, to = current.state }
            break
          end
        end
      end
      if matchingTransition then break end
    end

    if matchingTransition then
      for _, action in ipairs(automation.actions or {}) do
        if action.service == "notify" then
          local data = action.data or {}
          local title = data.title
          if type(title) ~= "string" or shared.trim(title) == "" then title = automation.alias end
          if type(title) ~= "string" or shared.trim(title) == "" then title = "Home Assistant" end
          title = replaceAutomationTokens(title, matchingTransition.entity_id, matchingTransition.from, matchingTransition.to)
          local message = data.message or (matchingTransition.entity_id .. " changed to " .. matchingTransition.to)
          message = replaceAutomationTokens(message, matchingTransition.entity_id, matchingTransition.from, matchingTransition.to)
          noctalia.notify(title, message, {
            actions = {
              { id = "open_entity", label = "Open in Home Assistant" },
            },
            onAction = "onAutomationNotificationAction",
            context = matchingTransition.entity_id,
          })
        end
      end
    end
  end
end

-- ── Status refresh (the bar + "My entities" panel view) ────────────────────
local function quoteJinja(value)
  return "'" .. tostring(value):gsub("\\", "\\\\"):gsub("'", "\\'") .. "'"
end

-- Attributes only the panel's heating and blinds widgets need. They are
-- queried for those domains alone; every other row gets empty columns.
local WIDGET_ATTRIBUTES = {
  climate = { "temperature", "current_temperature", "min_temp", "max_temp", "target_temp_step", "hvac_action" },
  cover = { "device_class" },
  sensor = { "device_class" },
  binary_sensor = { "device_class" },
}
local WIDGET_COLUMNS = { "temperature", "current_temperature", "min_temp", "max_temp", "target_temp_step", "hvac_action", "device_class" }

local function widgetColumns(id)
  local wanted = {}
  for _, attribute in ipairs(WIDGET_ATTRIBUTES[shared.domainOf(id)] or {}) do wanted[attribute] = true end
  local columns = {}
  for index, attribute in ipairs(WIDGET_COLUMNS) do
    columns[index] = wanted[attribute]
      and ("\t{{ state_attr(id,'" .. attribute .. "') if state_attr(id,'" .. attribute .. "') is not none else '' }}")
      or "\t"
  end
  return table.concat(columns)
end

local function statusTemplate(ids)
  local quoted = {}
  for _, id in ipairs(ids) do
    quoted[#quoted + 1] = quoteJinja(id)
  end
  local list = "[" .. table.concat(quoted, ",") .. "]"
  local rows = {}
  for _, id in ipairs(ids) do
    local displayAttribute = stateAttributes[id]
    local displayTemplate = stateTemplates[id]
    local displayExpression
    if displayTemplate and displayTemplate ~= "" then
      local expression = displayTemplate:match("^%s*{{(.-)}}%s*$") or displayTemplate
      displayExpression = "(" .. expression .. ")"
    else
      displayExpression = displayAttribute and ("state_attr(id," .. quoteJinja(displayAttribute) .. ") or states(id)") or "states(id)"
    end
    rows[#rows + 1] = "{% if id == " .. quoteJinja(id) .. " %}"
      .. "{{ id }}\t{{ states(id) }}\t"
      .. "{{ (state_attr(id,'friendly_name') or id) | replace('\\t',' ') | replace('\\n',' ') }}\t"
      .. "{{ (" .. displayExpression .. ") | string | replace('\\t',' ') | replace('\\n',' ') }}\t"
      .. "{{ state_attr(id,'brightness') or '' }}\t{{ state_attr(id,'percentage') or '' }}\t"
      -- 0 is a real position (closed), so `or ''` would lose it.
      .. "{{ state_attr(id,'current_position') if state_attr(id,'current_position') is not none else '' }}\t{{ state_attr(id,'volume_level') or '' }}\t"
      .. "{{ state_attr(id,'is_volume_muted') or '' }}\t"
      .. "{{ (state_attr(id,'media_title') or '') | string | replace('\\t',' ') | replace('\\n',' ') }}\t"
      .. "{{ (state_attr(id,'media_artist') or '') | string | replace('\\t',' ') | replace('\\n',' ') }}\t"
      .. "{{ state_attr(id,'rgb_color')[0] if state_attr(id,'rgb_color') else '' }}\t"
      .. "{{ state_attr(id,'rgb_color')[1] if state_attr(id,'rgb_color') else '' }}\t"
      .. "{{ state_attr(id,'rgb_color')[2] if state_attr(id,'rgb_color') else '' }}\t"
      .. "{{ as_timestamp(states[id].last_changed) if states[id] else '' }}\t"
      .. "{{ state_attr(id,'oscillating') if state_attr(id,'oscillating') is not none else '' }}\t"
      .. "{{ state_attr(id,'supported_features') or '' }}\t"
      .. "{{ state_attr(id,'icon') or '' }}\t"
      .. "{{ (state_attr(id,'supported_color_modes') or []) | join(',') }}\t"
      .. "{{ state_attr(id,'color_temp_kelvin') or '' }}\t"
      .. "{{ state_attr(id,'min_color_temp_kelvin') or '' }}\t"
      .. "{{ state_attr(id,'max_color_temp_kelvin') or '' }}\t"
      .. "{{ (state_attr(id,'unit_of_measurement') or '') | string | replace('\\t',' ') | replace('\\n',' ') }}"
      .. widgetColumns(id) .. "\n{% endif %}"
  end
  return "{% for id in " .. list .. " %}" .. table.concat(rows) .. "{% endfor %}"
end

local function splitFields(line, count)
  local fields = {}
  local start = 1
  for i = 1, count - 1 do
    local tabPos = line:find("\t", start, true)
    if not tabPos then
      fields[i] = line:sub(start)
      for j = i + 1, count do fields[j] = "" end
      return fields
    end
    fields[i] = line:sub(start, tabPos - 1)
    start = tabPos + 1
  end
  fields[count] = line:sub(start)
  return fields
end

local function parseStatusResponse(body)
  local rows = {}
  for line in tostring(body or ""):gmatch("[^\n]+") do
    local f = splitFields(line, 23 + #WIDGET_COLUMNS)
    local id = f[1]
    if id and id ~= "" then
      local oscillating
      if f[16] ~= "" then oscillating = f[16]:lower() == "true" end
      rows[#rows + 1] = {
        entity_id = id,
        state = f[2],
        name = (f[3] ~= "" and f[3] or id),
        display_state = (f[4] ~= "" and f[4] or f[2]),
        brightness = f[5] ~= "" and tonumber(f[5]) or nil,
        percentage = f[6] ~= "" and tonumber(f[6]) or nil,
        position = f[7] ~= "" and tonumber(f[7]) or nil,
        volume_level = f[8] ~= "" and tonumber(f[8]) or nil,
        volume_muted = f[9]:lower() == "true",
        media_title = f[10],
        media_artist = f[11],
        remote = entityRemotes[id],
        rgb = f[12] ~= "" and tonumber(f[12]) or nil,
        rgb_g = f[13] ~= "" and tonumber(f[13]) or nil,
        rgb_b = f[14] ~= "" and tonumber(f[14]) or nil,
        last_changed = f[15] ~= "" and tonumber(f[15]) or nil,
        oscillating = oscillating,
        panel_controls = panelControls[id] or domainControls[shared.domainOf(id)],
        supported_features = f[17] ~= "" and tonumber(f[17]) or nil,
        icon = f[18] ~= "" and f[18] or nil,
        supported_color_modes = f[19] ~= "" and f[19] or nil,
        color_temp_kelvin = f[20] ~= "" and tonumber(f[20]) or nil,
        min_color_temp_kelvin = f[21] ~= "" and tonumber(f[21]) or nil,
        max_color_temp_kelvin = f[22] ~= "" and tonumber(f[22]) or nil,
        unit_of_measurement = f[23] ~= "" and f[23] or nil,
        temperature = tonumber(f[24]),
        current_temperature = tonumber(f[25]),
        min_temp = tonumber(f[26]),
        max_temp = tonumber(f[27]),
        target_temp_step = tonumber(f[28]),
        hvac_action = f[29] ~= "" and f[29] or nil,
        device_class = f[30] ~= "" and f[30] or nil,
      }
    end
  end
  return rows
end

local function refresh()
  local nowMs = noctalia.nowMs()
  if statusRequestActive and nowMs - statusRequestSince < STATUS_TIMEOUT_MS then
    return
  end

  local ids = queryIds()
  if #ids == 0 then
    statusRequestActive = false
    statusRequestSince = 0
    publishStatus({
      entities = {},
      bar_items = {},
      attention = {},
      suggestions = {},
      hidden = {},
      section_visibility = {},
      error = "",
      refreshing = false,
      refreshed_at = os.time(),
    })
    return
  end

  generation += 1
  local myGeneration = generation
  statusRequestActive = true
  statusRequestSince = nowMs

  withCredentials(function(server, token, err)
    if myGeneration ~= generation then return end
    if err or not server or not token then
      statusRequestActive = false
      statusRequestSince = 0
      publishError(err or "Home Assistant credentials are unavailable")
      return
    end

    local currentIds = queryIds()
    if #currentIds == 0 then
      statusRequestActive = false
      statusRequestSince = 0
      publishStatus({
        entities = {},
        bar_items = {},
        attention = {},
        suggestions = {},
        hidden = {},
        section_visibility = {},
        error = "",
        refreshing = false,
        refreshed_at = os.time(),
      })
      return
    end

    local started = haRequest(server, token, statusTemplate(currentIds), function(response)
      if myGeneration ~= generation then return end
      statusRequestActive = false
      statusRequestSince = 0
      if not response.ok or response.status ~= 200 then
        publishError("Home Assistant status query failed (HTTP " .. tostring(response.status) .. ")")
        return
      end
      local allRows = parseStatusResponse(response.body)
      local byId = {}
      for _, row in ipairs(allRows) do byId[row.entity_id] = row end
      notifyAutomationTransitions(currentRows, byId)
      currentRows = byId

      local sectionVisibility = {}
      local sectionHiddenEntities = {}
      for index, section in ipairs(sections) do
        sectionVisibility[index] = conditionMatches(section.when, byId)
        if not sectionVisibility[index] then
          for _, entityId in ipairs(section.entities or {}) do
            sectionHiddenEntities[entityId] = true
          end
        end
      end

      local visibleRows = {}
      local hidden = {}
      for _, entityId in ipairs(configuredEntities) do
        local row = byId[entityId]
        local visible = conditionMatches(entityConditions[entityId], byId) and not sectionHiddenEntities[entityId]
        if row and visible then
          local override = labels[entityId]
          if override and override ~= "" then row.name = override end
          local icon = icons[entityId]
          if icon and icon ~= "" then row.icon = icon end
          visibleRows[#visibleRows + 1] = row
        elseif not visible then
          hidden[entityId] = true
        end
      end

      local barRows = {}
      for _, item in ipairs(layoutBarItems) do
        local row = byId[item.entity_id]
        if row then
          -- The popup of the item needs all of it.
          if labels[item.entity_id] and labels[item.entity_id] ~= "" then row.name = labels[item.entity_id] end
          local details = {}
          for _, detailId in ipairs(item.details or {}) do
            local detail = byId[detailId]
            if detail then
              details[#details + 1] = {
                entity_id = detailId,
                state = detail.state,
                display_state = detail.display_state,
                name = labels[detailId] or detail.name,
                icon = icons[detailId] or detail.icon,
                device_class = detail.device_class,
                unit_of_measurement = detail.unit_of_measurement,
              }
            end
          end
          barRows[#barRows + 1] = {
            row = row,
            details = details,
            entity_id = item.entity_id,
            state = row.state,
            display_state = row.display_state,
            name = row.name,
            icon = item.icon or row.icon,
            widget = item.widget or "text",
            total_state = item.total_entity_id and byId[item.total_entity_id] and byId[item.total_entity_id].state or nil,
            total_unit = item.total_unit or (item.total_entity_id and byId[item.total_entity_id] and byId[item.total_entity_id].unit_of_measurement or nil),
            total_entity_id = item.total_entity_id,
            state_format = item.state_format,
            color = item.color,
            position = item.position or "top_right",
            visible = conditionMatches(item.conditions, byId),
          }
        end
      end

      publishStatus({
        entities = visibleRows,
        bar_items = barRows,
        attention = overview.evaluate(attentionRules, byId, conditionMatches, labels, icons),
        suggestions = habits.suggest(byId, hidden, os.time()),
        hidden = hidden,
        section_visibility = sectionVisibility,
        error = "",
        refreshing = false,
        refreshed_at = os.time(),
      })
      habits.learn(configuredEntities)
    end)
    if not started then
      statusRequestActive = false
      statusRequestSince = 0
      publishError("Could not start Home Assistant status query")
    end
  end)
end

local function renameEntity(entityId, label)
  if type(entityId) ~= "string" or entityId == "" then return end
  label = shared.trim(label)
  labels[entityId] = label ~= "" and label or nil
  saveLayout()
  refresh()
end

-- ── Service calls: toggle, cover open/stop/close, brightness, fan speed ─────

local function callService(domain, service, entityId, extraData)
  if type(entityId) ~= "string" or entityId == "" then return end
  withCredentials(function(server, token, err)
    if err or not server or not token then
      publishError(err or "Home Assistant credentials are unavailable")
      return
    end
    local payload = { entity_id = entityId }
    if type(extraData) == "table" then
      for k, v in pairs(extraData) do payload[k] = v end
    end
    local started = noctalia.http({
      url = server .. "/api/services/" .. domain .. "/" .. service,
      method = "POST",
      headers = { "Authorization: Bearer " .. token, "Content-Type: application/json" },
      body = noctalia.json.encode(payload),
      allow_insecure_tls = noctalia.getConfig("allow_insecure_tls") == true,
    }, function(response)
      if not response.ok then
        publishError(domain .. "." .. service .. " failed for " .. entityId .. " (HTTP " .. tostring(response.status) .. ")")
      end
      refresh()
      if activeDetailsEntityId then fetchDetails(activeDetailsEntityId) end
    end)
    if not started then
      publishError("Could not start " .. domain .. "." .. service .. " request for " .. entityId)
    end
  end)
end

local function toggleEntity(entityId)
  callService("homeassistant", "toggle", entityId)
end

local function urlPathPart(value)
  return tostring(value):gsub("([^%w%._%-])", function(character)
    return string.format("%%%02X", string.byte(character))
  end)
end

local function shq(value)
  local quoted = tostring(value or ""):gsub("'", "'\\''")
  return "'" .. quoted .. "'"
end

local function openDashboard()
  readSecretAsync("server_file", function(server, serverErr)
    if not server then
      publishError("Home Assistant " .. (serverErr or "credentials are unavailable"))
      return
    end
    local path = shared.trim(noctalia.getConfig("panel_dashboard_path"))
    if path == "" then path = "/" end
    if path:sub(1, 1) ~= "/" then path = "/" .. path end
    local url = shq(server:gsub("/+$", "") .. path)
    noctalia.runAsync("gio open " .. url .. " || xdg-open " .. url, function(result)
      if result.exitCode ~= 0 then
        noctalia.log("ha: open dashboard failed: " .. shared.trim(result.stderr))
      end
    end, 10000)
  end)
end

local function openEntityInHomeAssistant(entityId)
  if type(entityId) ~= "string" or entityId == "" then return end
  readSecretAsync("server_file", function(server, serverErr)
    if not server then
      publishError("Home Assistant " .. (serverErr or "credentials are unavailable"))
      return
    end
    local url = server:gsub("/+$", "") .. "/?more-info-entity-id=" .. urlPathPart(entityId)
    noctalia.runAsync("gio open " .. shq(url) .. " || xdg-open " .. shq(url), function(result)
      if result.exitCode ~= 0 then
        noctalia.log("ha: open entity failed: " .. shared.trim(result.stderr))
      end
    end, 10000)
  end)
end

function onAutomationNotificationAction(id, entityId)
  if id == "open_entity" and type(entityId) == "string" and entityId ~= "" then
    openEntityInHomeAssistant(entityId)
  end
end

-- Read the token file inside the child shell and feed it to `curl --config -`
-- over stdin so the Bearer token never appears in any process's /proc/pid/cmdline,
-- and pipe the MJPEG stream to VLC or mpv on stdin.
local function openCameraStream(entityId)
  if shared.domainOf(entityId) ~= "camera" then return end
  local tokenPath = shared.trim(noctalia.getConfig("token_file"))
  if tokenPath == "" then
    publishError("Home Assistant token file is not configured")
    return
  end
  local expandedTokenPath = noctalia.expandPath(tokenPath)
  readSecretAsync("server_file", function(server, serverErr)
    if not server then
      publishError("Home Assistant " .. (serverErr or "credentials are unavailable"))
      return
    end
    if not noctalia.commandExists("curl") then
      noctalia.notifyError("Camera stream", "Install curl alongside VLC or mpv to stream cameras")
      return
    end

    local encodedEntityId = urlPathPart(entityId)
    local url = server:gsub("/+$", "") .. "/api/camera_proxy_stream/" .. encodedEntityId
    local insecureFlag = noctalia.getConfig("allow_insecure_tls") == true and " --insecure" or ""
    local curlCmd = "token=$(tr -d '\\r\\n' < " .. shq(expandedTokenPath) .. "); "
      .. "printf 'header = \"Authorization: Bearer %s\"\\n' \"$token\" | "
      .. "curl --config - --fail --silent --show-error --no-buffer --location" .. insecureFlag .. " " .. shq(url)

    if noctalia.commandExists("vlc") then
      local started = noctalia.runAsync(curlCmd .. " | vlc --demux=mjpeg -")
      if not started then noctalia.notifyError("Camera stream", "Could not start VLC") end
      return
    end

    if noctalia.commandExists("mpv") then
      local started = noctalia.runAsync(
        curlCmd .. " | mpv --force-window=yes --cache=no --demuxer=lavf --demuxer-lavf-format=mpjpeg -"
      )
      if not started then noctalia.notifyError("Camera stream", "Could not start mpv") end
      return
    end

    noctalia.notifyError("Camera stream", "Install VLC or mpv (with curl) to view camera streams")
  end)
end

local COVER_SERVICES = { open = "open_cover", close = "close_cover", stop = "stop_cover" }

local function coverCommand(entityId, command)
  local service = COVER_SERVICES[command]
  if not service then return end
  callService("cover", service, entityId)
end

local function setBrightness(entityId, brightness)
  local value = math.floor((tonumber(brightness) or 0) + 0.5)
  callService("light", "turn_on", entityId, { brightness = math.max(0, math.min(255, value)) })
end

local function setLightColor(entityId, color)
  if type(color) ~= "table" then return end
  local rgb = {}
  for index = 1, 3 do
    local value = tonumber(color[index])
    if value == nil then return end
    rgb[index] = math.max(0, math.min(255, math.floor(value + 0.5)))
  end
  callService("light", "turn_on", entityId, { rgb_color = rgb })
end

local function setLightColorTemperature(entityId, kelvin)
  local value = math.floor((tonumber(kelvin) or 0) + 0.5)
  if value <= 0 then return end
  callService("light", "turn_on", entityId, { color_temp_kelvin = value })
end

local function setFanPercentage(entityId, percentage)
  local value = math.floor((tonumber(percentage) or 0) + 0.5)
  callService("fan", "set_percentage", entityId, { percentage = math.max(0, math.min(100, value)) })
end

local function setFanOscillation(entityId, oscillating)
  if type(oscillating) ~= "boolean" then return end
  callService("fan", "oscillate", entityId, { oscillating = oscillating })
end

local function setFanDirection(entityId, direction)
  direction = tostring(direction or ""):lower()
  if direction ~= "forward" and direction ~= "reverse" then return end
  callService("fan", "set_direction", entityId, { direction = direction })
end

local function setClimateTemperature(entityId, temperature)
  local value = tonumber(temperature)
  if value == nil then return end
  callService("climate", "set_temperature", entityId, { temperature = value })
end

local LOCK_SERVICES = { lock = "lock", unlock = "unlock", open = "open" }

local function lockCommand(entityId, command)
  local service = LOCK_SERVICES[command]
  if not service then return end
  callService("lock", service, entityId)
end

local MEDIA_SERVICES = {
  play_pause = "media_play_pause",
}

local function mediaCommand(entityId, command, value)
  if command == "volume_set" then
    local volume = tonumber(value)
    if volume == nil then return end
    callService("media_player", "volume_set", entityId, { volume_level = math.max(0, math.min(1, volume)) })
    return
  end
  if command == "volume_mute" then
    callService("media_player", "volume_mute", entityId, { is_volume_muted = value == true })
    return
  end
  if command == "power" then
    callService("homeassistant", "toggle", entityId)
    return
  end
  local service = MEDIA_SERVICES[command]
  if service then callService("media_player", service, entityId) end
end

local function barService(entityId, action)
  if type(entityId) ~= "string" or entityId == "" or type(action) ~= "string" then return end
  local domain = shared.domainOf(entityId)
  if action == "toggle" then
    toggleEntity(entityId)
  elseif action == "brightness_up" and domain == "light" then
    callService("light", "turn_on", entityId, { brightness_step_pct = 10 })
  elseif action == "brightness_down" and domain == "light" then
    callService("light", "turn_on", entityId, { brightness_step_pct = -10 })
  elseif action == "volume_up" and domain == "media_player" then
    callService("media_player", "volume_up", entityId)
  elseif action == "volume_down" and domain == "media_player" then
    callService("media_player", "volume_down", entityId)
  elseif action == "play_pause" and domain == "media_player" then
    callService("media_player", "media_play_pause", entityId)
  elseif action == "percentage_up" and domain == "fan" then
    local percentage = currentRows[entityId] and tonumber(currentRows[entityId].percentage)
    if percentage ~= nil then setFanPercentage(entityId, percentage + 10) end
  elseif action == "percentage_down" and domain == "fan" then
    local percentage = currentRows[entityId] and tonumber(currentRows[entityId].percentage)
    if percentage ~= nil then setFanPercentage(entityId, percentage - 10) end
  else
    local serviceDomain, service = action:match("^([%w_]+)%.([%w_]+)$")
    if serviceDomain and service then callService(serviceDomain, service, entityId) end
  end
end

local function panelService(entityId, serviceName, data)
  if type(entityId) ~= "string" or entityId == "" or type(serviceName) ~= "string" then return end
  local serviceDomain, service = serviceName:match("^([%w_]+)%.([%w_]+)$")
  if serviceDomain and service then
    callService(serviceDomain, service, entityId, type(data) == "table" and data or nil)
  end
end

local REMOTE_COMMANDS = {
  up = "DPAD_UP",
  down = "DPAD_DOWN",
  left = "DPAD_LEFT",
  right = "DPAD_RIGHT",
  select = "DPAD_CENTER",
  home = "HOME",
  back = "BACK",
}

local function remoteCommand(remoteId, command)
  local remoteCommandName = REMOTE_COMMANDS[command]
  if not remoteCommandName then return end
  callService("remote", "send_command", remoteId, { command = remoteCommandName })
end

-- ── Add / remove ─────────────────────────────────────────────────────────────

local function addEntity(entityId)
  entityId = shared.trim(entityId)
  if entityId == "" or hasEntity(entityId) then return end
  table.insert(configuredEntities, entityId)
  saveLayout()
  refresh()
end

local function removeEntity(entityId)
  local newList = {}
  for _, id in ipairs(configuredEntities) do
    if id ~= entityId then table.insert(newList, id) end
  end
  configuredEntities = newList
  for _, section in ipairs(sections) do
    local kept = {}
    for _, id in ipairs(section.entities or {}) do
      if id ~= entityId then kept[#kept + 1] = id end
    end
    section.entities = kept
  end
  labels[entityId] = nil
  icons[entityId] = nil
  stateAttributes[entityId] = nil
  stateTemplates[entityId] = nil
  entityRemotes[entityId] = nil
  favoritePositions[entityId] = nil
  panelControls[entityId] = nil
  entityConditions[entityId] = nil
  if barTargetEntity == entityId then
    barTargetEntity = nil
    barActions = {}
  end
  saveLayout()
  refresh()
end

local function reorderList(list, value, direction)
  local index
  for i, candidate in ipairs(list) do
    if candidate == value then
      index = i
      break
    end
  end
  if not index then return false end
  local target = index + direction
  if target < 1 or target > #list then return false end
  list[index], list[target] = list[target], list[index]
  return true
end

local function sectionIndexOf(entityId)
  for index, section in ipairs(sections) do
    for _, id in ipairs(section.entities or {}) do
      if id == entityId then return index end
    end
  end
  return 0
end

local function reorderEntity(entityId, direction)
  local sectionIndex = sectionIndexOf(entityId)
  local changed = false
  if sectionIndex > 0 then
    changed = reorderList(sections[sectionIndex].entities, entityId, direction)
  else
    local positions = {}
    for index, id in ipairs(configuredEntities) do
      if sectionIndexOf(id) == 0 then positions[#positions + 1] = index end
    end
    local current
    for position, index in ipairs(positions) do
      if configuredEntities[index] == entityId then
        current = position
        break
      end
    end
    local target = current and (current + direction) or nil
    if target and positions[target] then
      local index = positions[current]
      local targetIndex = positions[target]
      configuredEntities[index], configuredEntities[targetIndex] = configuredEntities[targetIndex], configuredEntities[index]
      changed = true
    end
  end
  if changed then
    saveLayout()
    refresh()
  end
end

local function moveEntity(entityId, targetSection)
  targetSection = tonumber(targetSection) or 0
  if targetSection < 0 or targetSection > #sections then return end
  for _, section in ipairs(sections) do
    local kept = {}
    for _, id in ipairs(section.entities or {}) do
      if id ~= entityId then kept[#kept + 1] = id end
    end
    section.entities = kept
  end
  if targetSection > 0 then
    table.insert(sections[targetSection].entities, entityId)
  end
  saveLayout()
  refresh()
end

local function removeAll(list, value)
  local kept = {}
  for _, candidate in ipairs(list) do
    if candidate ~= value then kept[#kept + 1] = candidate end
  end
  for index = #list, 1, -1 do list[index] = nil end
  for _, candidate in ipairs(kept) do list[#list + 1] = candidate end
end

local function insertBeforeOrAppend(list, value, before)
  if before and before ~= "" then
    for index, candidate in ipairs(list) do
      if candidate == before then
        table.insert(list, index, value)
        return
      end
    end
  end
  table.insert(list, value)
end

local function dropEntity(entityId, targetSection, beforeEntity)
  targetSection = tonumber(targetSection) or 0
  if type(entityId) ~= "string" or entityId == "" or targetSection < 0 or targetSection > #sections then return end

  for _, section in ipairs(sections) do removeAll(section.entities, entityId) end
  if targetSection > 0 then
    insertBeforeOrAppend(sections[targetSection].entities, entityId, beforeEntity)
  else
    removeAll(configuredEntities, entityId)
    insertBeforeOrAppend(configuredEntities, entityId, beforeEntity)
  end
  saveLayout()
  refresh()
end

local function reorderSection(index, direction)
  index = tonumber(index)
  direction = tonumber(direction)
  if not index or not direction then return end
  local target = index + direction
  if index < 1 or target < 1 or target > #sections then return end
  sections[index], sections[target] = sections[target], sections[index]
  saveLayout()
  refresh()
end

local function renameSection(index, name)
  index = tonumber(index)
  name = shared.trim(name)
  if not index or not sections[index] or name == "" then return end
  sections[index].name = name
  saveLayout()
  refresh()
end

local function addSection(name)
  name = shared.trim(name)
  if name == "" then return end
  sections[#sections + 1] = { name = name, collapsed = false, entities = {} }
  saveLayout()
  refresh()
end

local function dropSection(fromIndex, targetIndex)
  fromIndex = tonumber(fromIndex)
  targetIndex = tonumber(targetIndex)
  if not fromIndex or not targetIndex or fromIndex < 1 or fromIndex > #sections then return end
  if targetIndex < 1 or targetIndex > #sections + 1 then return end
  local section = table.remove(sections, fromIndex)
  if fromIndex < targetIndex then targetIndex = targetIndex - 1 end
  table.insert(sections, math.max(1, math.min(targetIndex, #sections + 1)), section)
  saveLayout()
  refresh()
end

-- ── Browse & live search ─────────────────────────────────────────────────────
local function browseSource(domain)
  if type(domain) == "string" and shared.isKnownDomain(domain) then
    return "states." .. domain
  end
  return "states"
end

local function pageSize()
  local n = tonumber(shared.config("browser_page_size", 200)) or 200
  return math.max(50, math.min(250, n))
end

-- Single-pass live search: scopes to `states.<domain>` when a known domain
-- prefix is typed, avoids sorting all 7000+ entities, and collects actionable
-- matches ahead of passive sensors up to `limit`.
local function entitySearchTemplate(query)
  local normalized = shared.trim(query):lower()
  local domain, remainder = normalized:match("^([%w_]+)%.(.*)$")
  if not domain then remainder = normalized end
  local scoped = domain and shared.isKnownDomain(domain)
  local source = scoped and ("states." .. domain) or "states"
  local needle = quoteJinja(remainder)
  local domainFilterStart = (domain and not scoped) and ("{% if eid.startswith(" .. quoteJinja(domain .. ".") .. ") -%}") or ""
  local domainFilterEnd = (domain and not scoped) and "{% endif -%}" or ""
  local limit = tostring(pageSize())
  return "{% set ns = namespace(act=[], other=[]) -%}"
    .. "{% set needle = " .. needle .. " -%}"
    .. "{% set terms = needle.replace('.', ' ').replace('_', ' ').replace('-', ' ').split() -%}"
    .. "{% set actionable_domains = ['automation','button','climate','cover','fan','input_boolean','input_button','light','lock','media_player','scene','script','switch','vacuum'] -%}"
    .. "{% for s in " .. source .. " -%}"
    .. "{% set eid = s.entity_id | lower -%}"
    .. domainFilterStart
    .. "{% set actionable = eid.split('.')[0] in actionable_domains -%}"
    .. "{% if (actionable and (ns.act | length) < " .. limit .. ") or ((not actionable) and ((ns.act | length) + (ns.other | length)) < " .. limit .. ") -%}"
    .. "{% set name = (s.name or s.entity_id) | string -%}"
    .. "{% set name_lower = name | lower -%}"
    .. "{% set haystack = eid ~ ' ' ~ eid.replace('.', ' ').replace('_', ' ') ~ ' ' ~ name_lower ~ ' ' ~ (s.state | string | lower) -%}"
    .. "{% set match = namespace(ok=true) -%}"
    .. "{% for t in terms -%}"
    .. "{% if t not in haystack -%}"
    .. "{% set match.ok = false -%}"
    .. "{% endif -%}"
    .. "{% endfor -%}"
    .. "{% if (terms | length == 0) or match.ok or (needle in eid) or (needle in name_lower) -%}"
    .. "{% set row = s.entity_id ~ '\t' ~ s.state ~ '\t' ~ (name | replace('\t',' ') | replace('\n',' ')) ~ '\t' ~ (s.attributes.get('current_position', '') if s.attributes.get('current_position') is not none else '') ~ '\t' ~ ((state_attr(s.entity_id,'unit_of_measurement') or '') | string | replace('\t',' ') | replace('\n',' ')) ~ '\t' ~ (s.attributes.get('device_class') or '') ~ '\t' ~ (s.attributes.get('icon') or '') ~ '\t' ~ (s.attributes.get('brightness') or '') -%}"
    .. "{% if actionable -%}{% set ns.act = ns.act + [row] -%}{% else -%}{% set ns.other = ns.other + [row] -%}{% endif -%}"
    .. "{% endif -%}"
    .. "{% endif -%}"
    .. domainFilterEnd
    .. "{% endfor -%}"
    .. "{{ (ns.act + ns.other)[:" .. limit .. "] | join('\n') }}"
end

local function relatedRowsLine(group, idExpr)
  return group .. "\t{{ " .. idExpr .. " }}\t{{ (state_attr(" .. idExpr .. ",'friendly_name') or " .. idExpr
    .. ") | replace('\\t',' ') | replace('\\n',' ') }}\n"
end

local function relatedEntitiesTemplate(entityId)
  return "{% set current = " .. quoteJinja(entityId) .. " -%}"
    .. "{% set did = device_id(current) -%}"
    .. "{% if did -%}{% for id in (device_entities(did) | sort | list) -%}"
    .. "{% if id != current -%}" .. relatedRowsLine("device", "id") .. "{% endif -%}"
    .. "{% endfor -%}{% endif -%}"
end

local function relatedNamesTemplate(usedBy)
  local parts = {}
  for _, row in ipairs(usedBy) do
    parts[#parts + 1] = "{% set id = " .. quoteJinja(row.entity_id) .. " -%}" .. relatedRowsLine(row.group, "id")
  end
  return table.concat(parts)
end

local function parseRelatedRows(body, rows, seen)
  for line in tostring(body or ""):gmatch("[^\n]+") do
    local group, id, name = line:match("^([^\t]*)\t([^\t]*)\t(.*)$")
    if id and id ~= "" and not seen[id] then
      seen[id] = true
      rows[#rows + 1] = { group = group, entity_id = id, name = name ~= "" and name or id }
    end
  end
end

local function searchRelated(entityId, callback)
  local pluginDir = noctalia.pluginDir()
  if not pluginDir then
    callback({})
    return
  end
  local argv = {
    pluginDir .. "/search-related.py",
    shared.trim(noctalia.getConfig("server_file")),
    shared.trim(noctalia.getConfig("token_file")),
    entityId,
  }
  if noctalia.getConfig("allow_insecure_tls") == true then argv[#argv + 1] = "--insecure" end
  local started = noctalia.runAsync(argv, function(result)
    local rows = {}
    if result.exitCode ~= 0 then
      noctalia.log("ha: related search failed: " .. shared.trim(result.stderr or ""))
    else
      for line in tostring(result.stdout or ""):gmatch("[^\n]+") do
        local group, id = line:match("^([^\t]+)\t(.+)$")
        if id then rows[#rows + 1] = { group = group, entity_id = id } end
      end
    end
    callback(rows)
  end, 15000)
  if not started then
    callback({})
  end
end

local function fetchRelatedEntities(server, token, entityId)
  relatedRequestGeneration += 1
  local relatedId = relatedRequestGeneration
  local function current() return activeDetailsEntityId == entityId and relatedId == relatedRequestGeneration end
  local deviceRows, usedByRows = nil, nil
  local deviceError = ""
  local function publish()
    local rows, seen = {}, { [entityId] = true }
    for _, row in ipairs(deviceRows or {}) do
      if not seen[row.entity_id] then
        seen[row.entity_id] = true
        rows[#rows + 1] = row
      end
    end
    for _, row in ipairs(usedByRows or {}) do
      if not seen[row.entity_id] then
        seen[row.entity_id] = true
        rows[#rows + 1] = row
      end
    end
    noctalia.state.set("ha.related_entities", {
      entity_id = entityId,
      rows = rows,
      loading = deviceRows == nil or usedByRows == nil,
      error = #rows == 0 and deviceError or "",
    })
  end

  local started = haRequest(server, token, relatedEntitiesTemplate(entityId), function(response)
    if not current() then return end
    deviceRows = {}
    if not response.ok or response.status ~= 200 then
      deviceError = "Could not load related entities (HTTP " .. tostring(response.status) .. ")"
    else
      parseRelatedRows(response.body, deviceRows, {})
    end
    publish()
  end)
  if not started then
    deviceRows = {}
    deviceError = "Could not start related entities request"
  end

  searchRelated(entityId, function(found)
    if not current() then return end
    if #found == 0 then
      usedByRows = {}
      publish()
      return
    end
    local namesStarted = haRequest(server, token, relatedNamesTemplate(found), function(response)
      if not current() then return end
      usedByRows = {}
      if response.ok and response.status == 200 then
        parseRelatedRows(response.body, usedByRows, {})
      else
        for _, row in ipairs(found) do
          usedByRows[#usedByRows + 1] = { group = row.group, entity_id = row.entity_id, name = row.entity_id }
        end
      end
      publish()
    end)
    if not namesStarted then
      usedByRows = found
      publish()
    end
  end)
end

local function browseTemplate(domain, area, offset, limit)
  local slice = "[" .. offset .. ":" .. (offset + limit) .. "]"
  if type(area) == "string" and area ~= "" and area ~= "all" then
    local source = "area_entities(" .. quoteJinja(area) .. ")"
    if type(domain) == "string" and shared.isKnownDomain(domain) then
      source = source .. " | select('match', '^" .. domain .. "\\\\.')"
    end
    return "{% for id in (" .. source .. " | sort | list)" .. slice .. " %}"
      .. "{{ id }}\t{{ (state_attr(id,'friendly_name') or id) | replace('\\t',' ') | replace('\\n',' ') }}\n"
      .. "{% endfor %}"
  end
  local source = browseSource(domain)
  return "{% for s in (" .. source .. " | sort(attribute='entity_id') | list)" .. slice .. " %}"
    .. "{{ s.entity_id }}\t{{ (s.name or s.entity_id) | replace('\\t',' ') | replace('\\n',' ') }}\n"
    .. "{% endfor %}"
end

local function searchEntities(query)
  entitySearchGeneration += 1
  local myGeneration = entitySearchGeneration
  query = shared.trim(query)
  if query == "" then
    noctalia.state.set("ha.entity_search_loading", false)
    noctalia.state.set("ha.entity_search_error", "")
    noctalia.state.set("ha.entity_search_result", { generation = myGeneration, query = query, rows = {} })
    return
  end

  noctalia.state.set("ha.entity_search_loading", true)
  noctalia.state.set("ha.entity_search_error", "")

  withCredentials(function(server, token, err)
    if myGeneration ~= entitySearchGeneration then return end
    if err or not server or not token then
      noctalia.state.set("ha.entity_search_loading", false)
      noctalia.state.set("ha.entity_search_error", err or "Home Assistant credentials are unavailable")
      return
    end
    local started = haRequest(server, token, entitySearchTemplate(query), function(response)
      if myGeneration ~= entitySearchGeneration then return end
      if not response.ok or response.status ~= 200 then
        noctalia.state.set("ha.entity_search_loading", false)
        noctalia.state.set("ha.entity_search_error", "Live Home Assistant search failed (HTTP " .. tostring(response.status) .. ")")
        return
      end

      local rows = {}
      for line in tostring(response.body or ""):gmatch("[^\n]+") do
        local f = splitFields(line, 8)
        local id = f[1]
        if id and id ~= "" then
          rows[#rows + 1] = {
            entity_id = id,
            state = f[2],
            name = (f[3] ~= "" and f[3] or id),
            position = f[4] ~= "" and tonumber(f[4]) or nil,
            unit_of_measurement = f[5] ~= "" and f[5] or nil,
            device_class = f[6] ~= "" and f[6] or nil,
            icon = f[7] ~= "" and f[7] or nil,
            brightness = f[8] ~= "" and tonumber(f[8]) or nil,
          }
        end
      end
      noctalia.state.set("ha.entity_search_result", { generation = myGeneration, query = query, rows = rows })
      noctalia.state.set("ha.entity_search_loading", false)
    end)
    if not started then
      noctalia.state.set("ha.entity_search_loading", false)
      noctalia.state.set("ha.entity_search_error", "Could not start live Home Assistant search")
    end
  end)
end

local function browse(domain, area, offset)
  offset = tonumber(offset) or 0
  local limit = pageSize()
  withCredentials(function(server, token, err)
    if err or not server or not token then
      noctalia.state.set("ha.browse_error", err or "Home Assistant credentials are unavailable")
      return
    end
    local started = haRequest(server, token, browseTemplate(domain, area, offset, limit), function(response)
      if not response.ok or response.status ~= 200 then
        noctalia.state.set("ha.browse_error", "Browse failed (HTTP " .. tostring(response.status) .. ")")
        return
      end
      local rows = {}
      for line in tostring(response.body or ""):gmatch("[^\n]+") do
        local id, name = line:match("^([^\t]*)\t(.*)$")
        if id and id ~= "" then
          rows[#rows + 1] = { entity_id = id, name = (name ~= "" and name or id) }
        end
      end
      noctalia.state.set("ha.browse_error", "")
      noctalia.state.set("ha.browse_result", {
        domain = domain or "all",
        area = area or "all",
        offset = offset,
        limit = limit,
        rows = rows,
        more = #rows >= limit,
      })
    end)
    if not started then
      noctalia.state.set("ha.browse_error", "Could not start browse request")
    end
  end)
end

local function listAreas()
  withCredentials(function(server, token, err)
    if err or not server or not token then
      noctalia.state.set("ha.browse_error", err or "Home Assistant credentials are unavailable")
      return
    end
    local template = "{% for a in areas() %}{{ a }}\t{{ area_name(a) | replace('\\t',' ') | replace('\\n',' ') }}\n{% endfor %}"
    local started = haRequest(server, token, template, function(response)
      if not response.ok or response.status ~= 200 then
        noctalia.state.set("ha.browse_error", "Could not list areas (HTTP " .. tostring(response.status) .. ")")
        return
      end
      local rows = {}
      for line in tostring(response.body or ""):gmatch("[^\n]+") do
        local id, name = line:match("^([^\t]*)\t(.*)$")
        if id and id ~= "" then
          rows[#rows + 1] = { id = id, name = (name ~= "" and name or id) }
        end
      end
      noctalia.state.set("ha.areas", rows)
    end)
    if not started then
      noctalia.state.set("ha.browse_error", "Could not start area list request")
    end
  end)
end

local function cleanupCameraImages(sweepDataDir)
  for entityId, path in pairs(cameraImagePaths) do
    if type(path) == "string" and path ~= "" then
      noctalia.removeFile(path)
    end
    cameraImagePaths[entityId] = nil
  end
  if sweepDataDir then
    local dataDir = noctalia.pluginDataDir()
    if dataDir then
      local entries = noctalia.listDir(dataDir)
      for _, name in ipairs(entries or {}) do
        if type(name) == "string" and name:match("^camera%-.*%.jpg$") then
          noctalia.removeFile(dataDir .. "/" .. name)
        end
      end
    end
  end
end

local function cameraImageDestination(entityId)
  local dataDir, err = noctalia.pluginDataDir()
  if not dataDir then
    noctalia.log("ha: cannot download camera preview: " .. tostring(err))
    return nil
  end
  local filePart = tostring(entityId):gsub("[^%w_-]", "_")
  return dataDir .. "/camera-" .. filePart .. "-" .. tostring(math.floor(noctalia.nowMs())) .. ".jpg"
end

local function downloadCameraImage(server, entityId, parsed)
  if shared.domainOf(entityId) ~= "camera" then return end
  local attributes = parsed.attributes or {}
  local picture = attributes.entity_picture
  if type(picture) ~= "string" or picture == "" then return end
  -- The live picture is already there.
  if noctalia.state.get("ha.camera_live") == entityId then return end

  local url = picture
  if picture:match("^https?://") == nil then
    url = server .. (picture:sub(1, 1) == "/" and picture or "/" .. picture)
  end
  local destination = cameraImageDestination(entityId)
  if not destination then return end

  local requestId = (cameraRequestGeneration[entityId] or 0) + 1
  cameraRequestGeneration[entityId] = requestId

  local function onComplete(ok)
    if not ok then
      noctalia.removeFile(destination)
      noctalia.log("ha: camera preview download failed for " .. entityId)
      return
    end
    if activeDetailsEntityId ~= entityId or cameraRequestGeneration[entityId] ~= requestId then
      noctalia.removeFile(destination)
      return
    end

    local previous = cameraImagePaths[entityId]
    cameraImagePaths[entityId] = destination
    local current = noctalia.state.get("ha.details")
    if type(current) == "table" and current.entity_id == entityId then
      current.camera_image = destination
      noctalia.state.set("ha.details", current)
    end
    if previous and previous ~= destination then noctalia.removeFile(previous) end
  end

  if noctalia.getConfig("allow_insecure_tls") == true then
    local started = noctalia.runAsync({
      "curl", "--fail", "--silent", "--show-error", "--location", "--insecure",
      "--output", destination, url,
    }, function(result)
      onComplete(result.exitCode == 0)
    end, 15000)
    if not started then
      noctalia.log("ha: could not start insecure camera preview download for " .. entityId)
    end
    return
  end

  local started = noctalia.download(url, destination, onComplete)
  if not started then
    noctalia.log("ha: could not start camera preview download for " .. entityId)
  end
end

local function logbookStartTimestamp()
  return os.date("!%Y-%m-%dT%H:%M:%S+00:00", os.time() - 24 * 60 * 60)
end

local function activityActor(entry)
  local userId = type(entry) == "table" and entry.context_user_id or nil
  if type(userId) ~= "string" or userId == "" then return nil end
  local names = noctalia.getConfig("activity_user_names")
  if type(names) ~= "table" then return nil end
  local name = names[userId]
  if type(name) ~= "string" then return nil end
  name = shared.trim(name)
  return name ~= "" and name or nil
end

local function isIntermediateState(state)
  return state == "locking" or state == "unlocking" or state == "opening" or state == "closing"
end

local function fetchLogbook(server, token, entityId)
  logbookRequestGeneration += 1
  local requestId = logbookRequestGeneration
  local url = server .. "/api/logbook/" .. urlPathPart(logbookStartTimestamp()) .. "?entity=" .. urlPathPart(entityId)
  local started = noctalia.http({
    url = url,
    method = "GET",
    headers = { "Authorization: Bearer " .. token, "Content-Type: application/json" },
    allow_insecure_tls = noctalia.getConfig("allow_insecure_tls") == true,
  }, function(response)
    if activeDetailsEntityId ~= entityId or requestId ~= logbookRequestGeneration then return end
    if not response.ok or response.status ~= 200 then
      noctalia.state.set("ha.logbook_error", "Could not load activity (HTTP " .. tostring(response.status) .. ")")
      return
    end
    local raw = noctalia.json.decode(response.body or "")
    if type(raw) ~= "table" then
      noctalia.state.set("ha.logbook_error", "Home Assistant returned invalid activity data")
      return
    end
    local transitions = {}
    local previousState = nil
    local previousActor = nil
    for _, entry in ipairs(raw) do
      if type(entry) == "table" and type(entry.state) == "string" and entry.state ~= "" then
        local actor = activityActor(entry)
        if actor then previousActor = actor end
        if previousState == nil or entry.state ~= previousState then
          transitions[#transitions + 1] = {
            when = entry.when,
            name = entry.name,
            message = entry.message,
            domain = entry.domain,
            state = entry.state,
            actor = actor or (isIntermediateState(previousState) and previousActor or nil),
          }
        end
        previousState = entry.state
        if not isIntermediateState(entry.state) then previousActor = nil end
      end
    end

    local entries = {}
    for index = #transitions, 1, -1 do
      entries[#entries + 1] = transitions[index]
      if #entries >= 50 then break end
    end
    noctalia.state.set("ha.logbook_error", "")
    noctalia.state.set("ha.logbook", entries)
  end)
  if not started then
    noctalia.state.set("ha.logbook_error", "Could not start activity request")
  end
end

local function historyStartTimestamp(nowSec)
  return os.date("!%Y-%m-%dT%H:%M:%S+00:00", nowSec - 24 * 60 * 60)
end

local function processHistory(rawList, startIso, endIso, nowEpoch)
  if type(rawList) ~= "table" or #rawList == 0 then return nil end
  local tStart = shared.parseIsoTimestamp(startIso)
  local tEnd = shared.parseIsoTimestamp(endIso)
  if not tStart or not tEnd or tEnd <= tStart then return nil end
  local duration = tEnd - tStart

  local clean = {}
  local minVal = nil
  local maxVal = nil
  local sumVal = 0

  for _, item in ipairs(rawList) do
    if type(item) == "table" then
      local val = tonumber(item.state)
      if val ~= nil then
        local tsStr = item.last_changed or item.last_updated
        local t = shared.parseIsoTimestamp(tsStr)
        if t ~= nil then
          clean[#clean + 1] = { time = t, val = val }
          if minVal == nil or val < minVal then minVal = val end
          if maxVal == nil or val > maxVal then maxVal = val end
          sumVal += val
        end
      end
    end
  end

  if #clean == 0 or minVal == nil or maxVal == nil then return nil end

  local sampleCount = 96
  local normalized = {}
  local rawSamples = {}
  local ptIdx = 1
  local lastVal = clean[1].val
  local span = maxVal - minVal

  for i = 1, sampleCount do
    local fraction = i / sampleCount
    local tBucketEnd = tStart + fraction * duration
    local bucketSum = 0
    local bucketCount = 0

    while ptIdx <= #clean and clean[ptIdx].time < tBucketEnd do
      local v = clean[ptIdx].val
      bucketSum += v
      bucketCount += 1
      lastVal = v
      ptIdx += 1
    end

    local avgVal
    if bucketCount > 0 then
      avgVal = bucketSum / bucketCount
    else
      avgVal = lastVal
    end

    rawSamples[i] = avgVal
    if span > 0.00001 then
      local norm = (avgVal - minVal) / span
      normalized[i] = math.max(0.0, math.min(1.0, norm))
    else
      normalized[i] = 0.5
    end
  end

  return {
    available = true,
    min = minVal,
    max = maxVal,
    avg = sumVal / #clean,
    current = clean[#clean].val,
    normalized = normalized,
    rawValues = rawSamples,
    start_time = nowEpoch - 24 * 3600,
    end_time = nowEpoch,
  }
end

local function fetchHistory(server, token, entityId, unit)
  historyRequestGeneration += 1
  local requestId = historyRequestGeneration
  local nowEpoch = os.time()
  local startIso = historyStartTimestamp(nowEpoch)
  local endIso = os.date("!%Y-%m-%dT%H:%M:%S+00:00", nowEpoch)
  local url = server .. "/api/history/period/" .. urlPathPart(startIso)
    .. "?filter_entity_id=" .. urlPathPart(entityId)
    .. "&minimal_response=1&no_attributes=1&significant_changes_only=1"

  noctalia.state.set("ha.history_loading", true)
  noctalia.state.set("ha.history_error", "")

  local started = noctalia.http({
    url = url,
    method = "GET",
    headers = { "Authorization: Bearer " .. token, "Content-Type: application/json" },
    allow_insecure_tls = noctalia.getConfig("allow_insecure_tls") == true,
  }, function(response)
    if activeDetailsEntityId ~= entityId or requestId ~= historyRequestGeneration then return end
    noctalia.state.set("ha.history_loading", false)
    if not response.ok or response.status ~= 200 then
      noctalia.state.set("ha.history_error", "Could not load history (HTTP " .. tostring(response.status) .. ")")
      return
    end
    local body = response.body or ""
    if #body > MAX_HISTORY_BODY_BYTES then
      noctalia.state.set("ha.history_error", "History response too large to render")
      return
    end
    local raw = noctalia.json.decode(body)
    if type(raw) ~= "table" then
      noctalia.state.set("ha.history_error", "Home Assistant returned invalid history data")
      return
    end
    local list = raw[1]
    local processed = processHistory(list, startIso, endIso, nowEpoch)
    if not processed then
      noctalia.state.set("ha.history", { entity_id = entityId, available = false })
      noctalia.state.set("ha.history_error", "")
      return
    end
    processed.entity_id = entityId
    processed.unit = unit or ""
    noctalia.state.set("ha.history_error", "")
    noctalia.state.set("ha.history", processed)
  end)
  if not started then
    noctalia.state.set("ha.history_loading", false)
    noctalia.state.set("ha.history_error", "Could not start history request")
  end
end

fetchDetails = function(entityId)
  if type(entityId) ~= "string" or entityId == "" then return end
  detailsRequestGeneration += 1
  local requestId = detailsRequestGeneration
  noctalia.state.set("ha.details_error", "")

  withCredentials(function(server, token, err)
    if activeDetailsEntityId ~= entityId or requestId ~= detailsRequestGeneration then return end
    if err or not server or not token then
      noctalia.state.set("ha.details_error", err or "Home Assistant credentials are unavailable")
      return
    end
    local started = noctalia.http({
      url = server .. "/api/states/" .. urlPathPart(entityId),
      method = "GET",
      headers = { "Authorization: Bearer " .. token, "Content-Type: application/json" },
      allow_insecure_tls = noctalia.getConfig("allow_insecure_tls") == true,
    }, function(response)
      if activeDetailsEntityId ~= entityId or requestId ~= detailsRequestGeneration then return end
      if not response.ok or response.status ~= 200 then
        noctalia.state.set("ha.details_error", "Could not load details (HTTP " .. tostring(response.status) .. ")")
        return
      end
      local parsed = noctalia.json.decode(response.body or "")
      if type(parsed) ~= "table" then
        noctalia.state.set("ha.details_error", "Home Assistant returned invalid entity details")
        return
      end
      parsed.camera_image = cameraImagePaths[entityId]
      noctalia.state.set("ha.details", parsed)
      downloadCameraImage(server, entityId, parsed)
      local now = os.time()
      if lastLogbookEntityId ~= entityId or now - lastLogbookFetchedAt >= 15 then
        lastLogbookEntityId = entityId
        lastLogbookFetchedAt = now
        fetchLogbook(server, token, entityId)
      end
      local isNumeric = shared.isNumericEntity(parsed)
      if isNumeric then
        local unit = (type(parsed.attributes) == "table" and parsed.attributes.unit_of_measurement) or ""
        if lastHistoryEntityId ~= entityId or now - lastHistoryFetchedAt >= 30 then
          lastHistoryEntityId = entityId
          lastHistoryFetchedAt = now
          fetchHistory(server, token, entityId, unit)
        end
      else
        noctalia.state.set("ha.history", { entity_id = entityId, available = false })
        noctalia.state.set("ha.history_loading", false)
      end
    end)
    if not started then
      noctalia.state.set("ha.details_error", "Could not start entity details request")
    end
  end)
end

-- ── Commands + lifecycle ─────────────────────────────────────────────────────

local function publishRecentSection(name)
  recentSection = name
  noctalia.state.set("ha.recent_section", name)
end

-- Remembers the section of a controlled entity; the file is only written when
-- another section is used.
local function noteUse(entityId)
  local index = sectionIndexOf(entityId)
  local section = index and sections[index] or nil
  if not section or section.name == recentSection then return end
  publishRecentSection(section.name)
  local dir = noctalia.pluginDataDir()
  if dir then noctalia.writeFile(dir .. "/" .. RECENT_SECTION_FILE, section.name) end
end

local function runCommand(command)
  if type(command) ~= "table" then return end
  if overview.USE_ACTIONS[command.action] then noteUse(command.entity_id) end
  if type(command.habit) == "string" then habits.accept(command.habit) end
  if command.action == "batch" then
    for _, entry in ipairs(command.commands or {}) do
      if type(entry) == "table" and entry.action ~= "batch" then runCommand(entry) end
    end
  elseif command.action == "refresh" then
    refresh()
  elseif command.action == "habit_hide" then
    habits.hide(command.key, command.forever == true)
    publishStatus({ suggestions = habits.without(currentStatus.suggestions, command.key) })
  elseif command.action == "search" then
    searchEntities(command.query)
  elseif command.action == "open_dashboard" then
    openDashboard()
  elseif command.action == "open_entity" then
    openEntityInHomeAssistant(command.entity_id)
  elseif command.action == "open_camera_stream" then
    openCameraStream(command.entity_id)
  elseif command.action == "toggle" then
    toggleEntity(command.entity_id)
  elseif command.action == "cover" then
    coverCommand(command.entity_id, command.command)
  elseif command.action == "set_cover_position" then
    local position = tonumber(command.value)
    if position ~= nil then
      callService("cover", "set_cover_position", command.entity_id, { position = math.max(0, math.min(100, math.floor(position + 0.5))) })
    end
  elseif command.action == "set_brightness" then
    setBrightness(command.entity_id, command.value)
  elseif command.action == "set_color" then
    setLightColor(command.entity_id, command.color)
  elseif command.action == "set_color_temperature" then
    setLightColorTemperature(command.entity_id, command.value)
  elseif command.action == "set_temperature" then
    setClimateTemperature(command.entity_id, command.value)
  elseif command.action == "set_percentage" then
    setFanPercentage(command.entity_id, command.value)
  elseif command.action == "oscillate" then
    setFanOscillation(command.entity_id, command.value)
  elseif command.action == "direction" then
    setFanDirection(command.entity_id, command.value)
  elseif command.action == "lock" then
    lockCommand(command.entity_id, command.command)
  elseif command.action == "media" then
    mediaCommand(command.entity_id, command.command, command.value)
  elseif command.action == "bar_service" then
    barService(command.entity_id, command.service)
  elseif command.action == "panel_service" then
    panelService(command.entity_id, command.service, command.data)
  elseif command.action == "remote" then
    remoteCommand(command.entity_id, command.command)
  elseif command.action == "add" then
    addEntity(command.entity_id)
  elseif command.action == "remove" then
    removeEntity(command.entity_id)
  elseif command.action == "rename" then
    renameEntity(command.entity_id, command.label)
  elseif command.action == "reorder" then
    reorderEntity(command.entity_id, command.direction)
  elseif command.action == "move" then
    moveEntity(command.entity_id, command.target_section)
  elseif command.action == "drop" then
    dropEntity(command.entity_id, command.target_section, command.before_entity)
  elseif command.action == "reorder_section" then
    reorderSection(command.section_index, command.direction)
  elseif command.action == "rename_section" then
    renameSection(command.section_index, command.name)
  elseif command.action == "add_section" then
    addSection(command.name)
  elseif command.action == "drop_section" then
    dropSection(command.from_index, command.target_index)
  elseif command.action == "browse" then
    browse(command.domain, command.area, command.offset)
  elseif command.action == "list_areas" then
    listAreas()
  elseif command.action == "details" then
    local entityId = command.entity_id
    activeDetailsEntityId = entityId
    noctalia.state.set("ha.related_entities", { entity_id = entityId, rows = {}, loading = true, error = "" })
    withCredentials(function(relatedServer, relatedToken, relatedError)
      if activeDetailsEntityId ~= entityId then return end
      if relatedError or not relatedServer or not relatedToken then
        noctalia.state.set("ha.related_entities", {
          entity_id = entityId,
          rows = {},
          loading = false,
          error = relatedError or "Home Assistant credentials are unavailable",
        })
      else
        fetchRelatedEntities(relatedServer, relatedToken, entityId)
      end
    end)
    lastLogbookEntityId = nil
    lastLogbookFetchedAt = 0
    lastHistoryEntityId = nil
    lastHistoryFetchedAt = 0
    noctalia.state.set("ha.logbook_error", "")
    noctalia.state.set("ha.history_error", "")
    noctalia.state.set("ha.history_loading", true)
    noctalia.setUpdateInterval(DETAILS_REFRESH_INTERVAL_MS)
    fetchDetails(entityId)
  elseif command.action == "details_close" then
    activeDetailsEntityId = nil
    detailsRequestGeneration += 1
    relatedRequestGeneration += 1
    cleanupCameraImages(false)
    noctalia.state.set("ha.related_entities", { entity_id = "", rows = {}, loading = false, error = "" })
    logbookRequestGeneration += 1
    historyRequestGeneration += 1
    lastLogbookEntityId = nil
    lastLogbookFetchedAt = 0
    lastHistoryEntityId = nil
    lastHistoryFetchedAt = 0
    noctalia.state.set("ha.logbook", {})
    noctalia.state.set("ha.logbook_error", "")
    noctalia.state.set("ha.history", {})
    noctalia.state.set("ha.history_error", "")
    noctalia.state.set("ha.history_loading", false)
    noctalia.setUpdateInterval(intervalMs())
  end
end

noctalia.state.watch("ha.command", runCommand)

intervalMs = function()
  local seconds = tonumber(shared.config("refresh_interval", 30)) or 30
  return math.max(5, math.min(300, seconds)) * 1000
end

function update()
  refresh()
  if activeDetailsEntityId then fetchDetails(activeDetailsEntityId) end
end

function onConfigChanged()
  secretCache = {}
  noctalia.setUpdateInterval(activeDetailsEntityId and DETAILS_REFRESH_INTERVAL_MS or intervalMs())
  loadLayoutAsync(refresh)
end

function onSuspend()
  generation += 1
  statusRequestActive = false
  statusRequestSince = 0
end

function onResume()
  generation += 1
  statusRequestActive = false
  statusRequestSince = 0
  refresh()
  if activeDetailsEntityId then fetchDetails(activeDetailsEntityId) end
end

function onExit(_signal, _reason)
  cleanupCameraImages(true)
end

function onIpc(event)
  if event == "refresh" then refresh() end
end

noctalia.setUpdateInterval(intervalMs())
habits.load()
do
  local dir = noctalia.pluginDataDir()
  if dir then
    noctalia.readFileAsync(dir .. "/" .. RECENT_SECTION_FILE, function(data)
      if type(data) == "string" and recentSection == nil then publishRecentSection(shared.trim(data)) end
    end)
  end
end
loadLayoutAsync(refresh)
