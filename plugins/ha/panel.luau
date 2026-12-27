--!nonstrict

local shared = require("./shared.luau")
local widgets = require("./widgets.luau")
local levels = require("./levels.luau")

local panelOpen = false
local view = "list" -- "list" | "browse" | "details"

local configuredEntities = {}
local sections = {}
local entityRemotes = {}
local panelControls = {}
local domainControls = {}
local favoritePositions = {}
local entities = {}
local hidden = {}
local sectionVisibility = {}
local errorMessage = ""
local lastRefreshedAt = nil

local entitySearchLoading = noctalia.state.get("ha.entity_search_loading") == true
local entitySearchError = noctalia.state.get("ha.entity_search_error") or ""
local liveSearchEntities = {}
local liveSearchResults = nil

local domainFilter = "all"
local areaFilter = "all"
local areas = noctalia.state.get("ha.areas") or {} -- {id, name}, from Home Assistant's own area registry
local searchText = ""
local listSearchText = ""
local pendingSearchQuery = nil
local searchDebounceMs = 0
local SEARCH_DEBOUNCE_MS = 180
local focusListSearch = false
local focusBrowseSearch = false
local listSearchFocusRevision = 0
local browseSearchFocusRevision = 0
local visibleItems = {}
local selectedItemIndex = nil
local collapsedSections = {}
local editMode = false
local editingEntityId = nil
local editingLabelDraft = ""
local editingSectionIndex = nil
local editingSectionDraft = ""
local addingSection = false
local addingSectionDraft = ""
local browseRows = {}
local browseOffset = 0
local browseMore = false
local browseLoading = false
local browseErrorMessage = noctalia.state.get("ha.browse_error") or ""
local details = noctalia.state.get("ha.details") or {}
local relatedEntityData = noctalia.state.get("ha.related_entities") or {}
local detailsLoading = false
local detailsErrorMessage = noctalia.state.get("ha.details_error") or ""
local detailsEntityId = nil
-- Entities whose details page led to the current one via a related-entity
-- link, oldest first; the back button walks this before returning to the list.
local detailsHistory = {}
local lastDetailValueClickAt = {}
local logbook = noctalia.state.get("ha.logbook") or {}
local logbookLoading = false
local logbookErrorMessage = noctalia.state.get("ha.logbook_error") or ""
local logbookExpanded = false
local history = noctalia.state.get("ha.history") or {}
local historyLoading = false
local historyErrorMessage = noctalia.state.get("ha.history_error") or ""
local historyHover = nil

local CARD_STYLE = { fill = "surface_container/0.58", radius = 12, padding = 10, gap = 2 }
local LIGHT_COLOR_SWATCHES = {
  "#FFFFFF", "#FFF1E0", "#FFD2A1", "#FFB46B",
  "#EF4444", "#F97316", "#EAB308", "#22C55E",
  "#06B6D4", "#3B82F6", "#8B5CF6", "#EC4899",
}

local ENTITY_DRAG_TYPE = "ha-entity"
local SECTION_DRAG_TYPE = "ha-section"
local animationAngle = 0
local animationElapsedMs = 0
local ANIMATION_STEP_DEG = 20
local ANIMATION_STEP_MS = 55

-- Optimistic / pending state per entity_id until HA confirms or timeout fires.
local PENDING_TIMEOUT_MS = 5000
local BUSY_GLYPHS = { "hourglass-empty", "hourglass-low", "hourglass-high", "hourglass" }
local BUSY_INTERVAL_MS = 200
local pendingActions = {}
local busyFrame = 1
local busyElapsedMs = 0
local colorPreviews = {}

local function sectionHeading(glyph, text, fontSize)
  return ui.row({ align = "center", gap = 6 }, {
    ui.glyph({ name = glyph, size = 14, color = "on_surface_variant" }),
    ui.label({ text = text, fontSize = fontSize or 13, fontWeight = "semibold" }),
  })
end

-- Prune collapsedSections entries only for sections that no longer exist.
local function pruneCollapsedSections()
  local validKeys = {}
  for index, section in ipairs(sections) do
    validKeys[tostring(index) .. ":" .. tostring(section.name)] = true
  end
  for key in pairs(collapsedSections) do
    if not validKeys[key] then collapsedSections[key] = nil end
  end
end

local function applyLayout(layout)
  if type(layout) ~= "table" then return end
  configuredEntities = type(layout.configured) == "table" and layout.configured or {}
  sections = type(layout.sections) == "table" and layout.sections or {}
  entityRemotes = type(layout.entity_remotes) == "table" and layout.entity_remotes or {}
  panelControls = type(layout.panel_controls) == "table" and layout.panel_controls or {}
  domainControls = type(layout.domain_controls) == "table" and layout.domain_controls or {}
  favoritePositions = type(layout.favorite_positions) == "table" and layout.favorite_positions or {}
  pruneCollapsedSections()
end

local function reconcilePendingFromEntities(rows)
  if next(pendingActions) == nil then return end
  local now = noctalia.nowMs()
  local byId = {}
  for _, row in ipairs(rows or {}) do byId[row.entity_id] = row end
  for entityId, entry in pairs(pendingActions) do
    local row = byId[entityId]
    if now - entry.since >= PENDING_TIMEOUT_MS then
      pendingActions[entityId] = nil
    elseif row then
      if entry.checked ~= nil and shared.isOn(row.state) == entry.checked then
        pendingActions[entityId] = nil
      elseif entry.action == "oscillate" and row.oscillating ~= entry.initialOscillating then
        pendingActions[entityId] = nil
      elseif entry.checked == nil and entry.action ~= "oscillate" and row.state ~= entry.initialState then
        pendingActions[entityId] = nil
      end
    end
  end
end

local function reconcilePendingFromDetails(detailObj)
  if type(detailObj) ~= "table" or type(detailObj.entity_id) ~= "string" then return end
  local entry = pendingActions[detailObj.entity_id]
  if not entry then return end
  local now = noctalia.nowMs()
  local attrs = detailObj.attributes or {}
  if now - entry.since >= PENDING_TIMEOUT_MS then
    pendingActions[detailObj.entity_id] = nil
  elseif entry.checked ~= nil and shared.isOn(detailObj.state) == entry.checked then
    pendingActions[detailObj.entity_id] = nil
  elseif entry.action == "oscillate" and attrs.oscillating ~= entry.initialOscillating then
    pendingActions[detailObj.entity_id] = nil
  elseif entry.checked == nil and entry.action ~= "oscillate" and detailObj.state ~= entry.initialState then
    pendingActions[detailObj.entity_id] = nil
  end
end

local function applyStatus(status)
  if type(status) ~= "table" then return end
  entities = type(status.entities) == "table" and status.entities or {}
  hidden = type(status.hidden) == "table" and status.hidden or {}
  sectionVisibility = type(status.section_visibility) == "table" and status.section_visibility or {}
  errorMessage = type(status.error) == "string" and status.error or ""
  lastRefreshedAt = status.refreshed_at
  reconcilePendingFromEntities(entities)
  levels.reconcile(entities)
  widgets.overview.setAttention(status.attention)
end

applyLayout(noctalia.state.get("ha.layout"))
applyStatus(noctalia.state.get("ha.status"))

-- Forward-declared: referenced by action handlers defined before its real
-- body below.
local render
local renderPending = false

local function hasPendingActions()
  return next(pendingActions) ~= nil
end

local function animationsEnabled()
  return noctalia.getConfig("animations_enabled") ~= false
end

local function pendingGlyph()
  if animationsEnabled() then return BUSY_GLYPHS[busyFrame] end
  return "hourglass"
end

-- Memoize fan animation check per entities table identity.
local animatedFanSource = nil
local animatedFanFound = false

local function panelAnimationActive()
  if not animationsEnabled() or view ~= "list" then return false end
  if animatedFanSource ~= entities then
    animatedFanSource = entities
    animatedFanFound = false
    for _, entity in ipairs(entities) do
      local hasOverride = type(entity.icon) == "string" and entity.icon ~= ""
      if shared.domainOf(entity.entity_id) == "fan" and not hasOverride and shared.isOn(entity.state) then
        animatedFanFound = true
        break
      end
    end
  end
  return animatedFanFound
end

local function needsFrameTick()
  if not panelOpen then return false end
  return renderPending
    or levels.hasDelayed()
    or panelAnimationActive()
    or pendingSearchQuery ~= nil
    or (hasPendingActions() and animationsEnabled())
end

local function syncPanelTicks()
  panel.setNeedsFrameTick(needsFrameTick())
  panel.setWantsSecondTicks(panelOpen and (
    (hasPendingActions() and not animationsEnabled()) or levels.any() or levels.coverIsMoving(entities)
  ))
end

local function requestRender()
  if not panelOpen then return end
  if not renderPending then
    renderPending = true
    panel.setNeedsFrameTick(true)
  end
end

local commandSerial = 0

-- The nonce keeps two identical commands (toggling the same entity twice)
-- distinct state values, so the service's watcher always sees the second.
local function sendCommand(command)
  commandSerial += 1
  command.n = tostring(noctalia.nowMs()) .. "-" .. tostring(commandSerial)
  noctalia.state.set("ha.command", command)
end

levels.setup(sendCommand, function()
  syncPanelTicks()
  requestRender()
end)

local function beginPending(entity, opts)
  if type(entity) ~= "table" or type(entity.entity_id) ~= "string" then return end
  pendingActions[entity.entity_id] = {
    checked = opts and opts.checked,
    initialState = entity.state,
    initialOscillating = entity.oscillating,
    action = opts and opts.action or "action",
    since = noctalia.nowMs(),
  }
  syncPanelTicks()
  requestRender()
end

local function entityIcon(entity, size)
  local domain = shared.domainOf(entity.entity_id)
  local hasOverride = type(entity.icon) == "string" and entity.icon ~= ""
  if domain == "fan" and not hasOverride and shared.isOn(entity.state) and panelAnimationActive() then
    return ui.glyph({
      name = "propeller",
      size = size,
      color = shared.iconColor(entity),
      rotation = animationAngle,
    })
  end
  return ui.glyph({ name = shared.glyphFor(domain, entity.icon, entity.state), size = size, color = shared.iconColor(entity) })
end

-- Memoized lookup index per entities table identity.
local entityIndexSource = nil
local entityIndex = {}

local function findConfiguredEntity(entityId)
  if type(entityId) ~= "string" or entityId == "" then return nil end
  if entityIndexSource ~= entities then
    entityIndexSource = entities
    entityIndex = {}
    for _, entity in ipairs(entities) do
      if entityIndex[entity.entity_id] == nil then entityIndex[entity.entity_id] = entity end
    end
  end
  return entityIndex[entityId] or liveSearchEntities[entityId]
end

-- Memoized configured-entity set per configuredEntities identity.
local configuredSetSource = nil
local configuredSetCache = {}

local function configuredSet()
  if configuredSetSource ~= configuredEntities then
    configuredSetSource = configuredEntities
    configuredSetCache = {}
    for _, id in ipairs(configuredEntities) do configuredSetCache[id] = true end
  end
  return configuredSetCache
end

-- navigation: "push" remembers the current details page so back returns to
-- it, "back" is a history pop, and anything else starts a fresh history.
local function openDetails(entityId, navigation)
  if navigation == "push" then
    if view == "details" and detailsEntityId and detailsEntityId ~= entityId then
      detailsHistory[#detailsHistory + 1] = detailsEntityId
    end
  elseif navigation ~= "back" then
    detailsHistory = {}
  end
  view = "details"
  detailsEntityId = entityId
  details = {}
  relatedEntityData = { rows = {}, loading = true, error = "" }
  detailsLoading = true
  detailsErrorMessage = ""
  lastDetailValueClickAt = {}
  logbook = {}
  logbookLoading = true
  logbookErrorMessage = ""
  logbookExpanded = false
  history = {}
  historyLoading = true
  historyErrorMessage = ""
  historyHover = nil
  colorPreviews = {}
  requestRender()
  sendCommand({ action = "details", entity_id = entityId })
end

local function handleSelectOrOpen()
  if view ~= "list" or editMode then return end
  local selected = selectedItemIndex ~= nil and visibleItems[selectedItemIndex] or nil
  if selected == nil and visibleItems[1] and visibleItems[1].run then selected = visibleItems[1] end
  if selected then
    if selected.run then
      selected.run()
      return
    elseif selected.type == "section" then
      local isCollapsed = collapsedSections[selected.key]
      if isCollapsed == nil then isCollapsed = widgets.overview.startsCollapsed(selected.section) end
      collapsedSections[selected.key] = not isCollapsed
      requestRender()
      return
    elseif selected.type == "entity" then
      openDetails(selected.entityId)
      return
    end
  end
  for _, item in ipairs(visibleItems) do
    if item.type == "entity" then
      openDetails(item.entityId)
      return
    end
  end
  if #visibleItems > 0 and visibleItems[1].type == "section" then
    local first = visibleItems[1]
    local isCollapsed = collapsedSections[first.key]
    if isCollapsed == nil then isCollapsed = widgets.overview.startsCollapsed(first.section) end
    collapsedSections[first.key] = not isCollapsed
    requestRender()
    return
  end
end

local PANEL_DOMAIN_CHIPS = {
  "light", "switch", "script", "automation", "scene", "fan", "lock", "cover",
  "climate", "media_player", "sensor", "binary_sensor", "input_boolean", "camera",
}

local function fetchBrowsePage(reset)
  if reset then
    browseRows = {}
    browseOffset = 0
    browseMore = false
  end
  browseLoading = true
  requestRender()
  sendCommand({ action = "browse", domain = domainFilter, area = areaFilter, offset = browseOffset })
end

local function setDomainFilter(domain)
  if domainFilter == domain then return end
  domainFilter = domain
  fetchBrowsePage(true)
end

local function setAreaFilter(area)
  if areaFilter == area then return end
  areaFilter = area
  fetchBrowsePage(true)
end

local function filteredBrowseRows()
  local pq = shared.prepareSearch(searchText)
  if not pq then return browseRows end
  local scored = {}
  for _, row in ipairs(browseRows) do
    local score = shared.fuzzyScore(row, pq)
    if score then
      scored[#scored + 1] = { row = row, score = score }
    end
  end
  table.sort(scored, function(a, b) return a.score > b.score end)
  local out = {}
  for _, s in ipairs(scored) do
    out[#out + 1] = s.row
  end
  return out
end

local function splitSearchDomain(query)
  local domain, remainder = shared.trim(query):match("^([%w_]+)%.(.*)$")
  local normalizedDomain = domain and domain:lower() or nil
  if not shared.isKnownDomain(normalizedDomain) then return nil, nil end
  return normalizedDomain, remainder
end

-- Keep an editable, zero-width character in an empty suffix. This lets the
-- native input report Backspace when the user has typed only `domain.`; the
-- callback then turns the filter back into plain `domain` text.
local EMPTY_SEARCH_SUFFIX = "\226\128\139"

local function searchDomainToken(domain, onClick)
  if not domain then return nil end
  return ui.row({
    align = "center",
    fill = "primary/0.14",
    radius = 6,
    paddingH = 6,
    paddingV = 2,
    tooltip = "Click to clear domain filter",
    onClick = onClick,
  }, {
    ui.label({ text = domain, color = "primary", fontSize = 10, fontWeight = "semibold" }),
  })
end

local function searchBox(query, focusRevision, focus, onChange, onDomainClick, onSubmit, onClear)
  local domain, remainder = splitSearchDomain(query)
  local children = { ui.glyph({ name = "search", size = 15, color = "on_surface_variant" }) }
  if domain then
    children[#children + 1] = searchDomainToken(domain, onDomainClick)
  end
  children[#children + 1] = ui.input({
    key = "ha_search_" .. tostring(focusRevision) .. ":" .. (domain or ""),
    placeholder = "Search entities…",
    value = domain and (remainder ~= "" and remainder or EMPTY_SEARCH_SUFFIX) or query,
    flexGrow = 1,
    focus = focus,
    frameVisible = false,
    onChange = onChange,
    onSubmit = onSubmit,
  })
  if onClear and query ~= "" then
    children[#children + 1] = ui.button({ glyph = "x", variant = "ghost", controlSize = "sm", tooltip = "Clear search", onClick = onClear })
  end
  return ui.row({
    align = "center",
    gap = 6,
    fill = "surface_container/0.35",
    border = "outline_variant/0.45",
    borderWidth = 1,
    radius = 8,
    paddingH = 8,
    paddingV = 3,
  }, children)
end

local function updateSearchQuery(currentQuery, inputValue)
  local activeDomain = splitSearchDomain(currentQuery)
  if activeDomain then
    if inputValue == "" then return activeDomain, true end
    return activeDomain .. "." .. inputValue, false
  end
  local pastedDomain = splitSearchDomain(inputValue)
  return inputValue, pastedDomain ~= nil
end

local function normalizeSearchInput(value)
  return (value or ""):gsub(EMPTY_SEARCH_SUFFIX, "")
end

-- ── Context menu (API 28) ────────────────────────────────────────────────────

local function editButtonHidden()
  return noctalia.getConfig("panel_hide_edit_button") == true
end

local function preservePanelState()
  return noctalia.getConfig("panel_preserve_state") == true
end

local function startRename(entity)
  editingEntityId = entity.entity_id
  editingLabelDraft = entity.name or entity.entity_id
  editingSectionIndex = nil
  requestRender()
end

local function openEntityContextMenu(entity, isOther)
  local items = {
    { kind = "header", label = entity.name or entity.entity_id },
    { id = "details", label = "Details" },
    { id = "open_ha", label = "Open in Home Assistant" },
    { id = "copy_id", label = "Copy entity ID" },
  }
  if isOther then
    items[#items + 1] = { kind = "separator" }
    items[#items + 1] = { id = "add", label = "Add to dashboard" }
  elseif not editButtonHidden() then
    items[#items + 1] = { kind = "separator" }
    items[#items + 1] = { id = "rename", label = "Rename" }
    items[#items + 1] = { id = "remove", label = "Remove" }
  end
  panel.openContextMenu({
    items = items,
    onActivate = "onEntityContextMenuAction",
    context = entity.entity_id,
  })
end

function onEntityContextMenuAction(actionId, entityId)
  if type(entityId) ~= "string" or entityId == "" then return end
  if actionId == "details" then
    openDetails(entityId)
  elseif actionId == "open_ha" then
    sendCommand({ action = "open_entity", entity_id = entityId })
  elseif actionId == "copy_id" then
    if noctalia.copyToClipboard(entityId, "text/plain") then
      noctalia.notify("Home Assistant", "Copied " .. entityId .. " to clipboard")
    else
      noctalia.notifyError("Home Assistant", "Could not copy " .. entityId .. " to clipboard")
    end
  elseif actionId == "rename" then
    if editButtonHidden() then return end
    local entity = findConfiguredEntity(entityId) or { entity_id = entityId, name = entityId }
    startRename(entity)
  elseif actionId == "remove" then
    if editButtonHidden() then return end
    sendCommand({ action = "remove", entity_id = entityId })
  elseif actionId == "add" then
    sendCommand({ action = "add", entity_id = entityId })
  end
end

-- ── "My entities" view ───────────────────────────────────────────────────────

local sliderPreviews = {}

local function coverButtons(entity, onRightClick)
  local pending = pendingActions[entity.entity_id]
  local function button(glyph, tooltip, command)
    local isBusy = pending ~= nil and pending.action == ("cover:" .. command)
    return ui.button({
      glyph = isBusy and pendingGlyph() or glyph,
      variant = "ghost",
      controlSize = "sm",
      tooltip = isBusy and "Sending…" or tooltip,
      enabled = not isBusy,
      onClick = function()
        beginPending(entity, { action = "cover:" .. command })
        sendCommand({ action = "cover", entity_id = entity.entity_id, command = command })
      end,
      onRightClick = onRightClick,
    })
  end
  return ui.row({ gap = 2 }, {
    button("arrow-up", "Open", "open"),
    button("player-stop", "Stop", "stop"),
    button("arrow-down", "Close", "close"),
  })
end

local function controlServiceParts(serviceName)
  return type(serviceName) == "string" and serviceName:match("^([%w_]+)%.([%w_]+)$")
end

local function defaultControlGlyph(serviceName)
  local domain, service = controlServiceParts(serviceName)
  if domain == "lock" and service == "lock" then return "lock" end
  if domain == "lock" and service == "unlock" then return "lock-open" end
  if domain == "lock" and service == "open" then return "door-enter" end
  if domain == "cover" and service == "open_cover" then return "arrow-up" end
  if domain == "cover" and service == "close_cover" then return "arrow-down" end
  if domain == "cover" and service == "stop_cover" then return "player-stop" end
  if service == "toggle" then return "power" end
  return "settings"
end

local function defaultControlTooltip(serviceName)
  local _, service = controlServiceParts(serviceName)
  return service and (service:gsub("_", " ")) or serviceName
end

local function customPanelControls(entity, onRightClick)
  if entity.panel_controls == nil then return nil end
  local pending = pendingActions[entity.entity_id]
  local buttons = {}
  for _, control in ipairs(entity.panel_controls) do
    local serviceName = type(control) == "string" and control or control.service
    if type(serviceName) == "string" and serviceName ~= "" then
      local glyph = type(control) == "table" and control.glyph or nil
      local tooltip = type(control) == "table" and control.tooltip or nil
      local data = type(control) == "table" and control.data or nil
      local actionKey = "custom:" .. serviceName
      local isBusy = pending ~= nil and pending.action == actionKey
      buttons[#buttons + 1] = ui.button({
        glyph = isBusy and pendingGlyph() or (glyph or defaultControlGlyph(serviceName)),
        variant = "ghost",
        controlSize = "sm",
        tooltip = isBusy and "Sending…" or (tooltip or defaultControlTooltip(serviceName)),
        enabled = not isBusy,
        onClick = function()
          beginPending(entity, { action = actionKey })
          sendCommand({ action = "panel_service", entity_id = entity.entity_id, service = serviceName, data = data })
        end,
        onRightClick = onRightClick,
      })
    end
  end
  return #buttons > 0 and ui.row({ gap = 2 }, buttons) or nil
end

local function previewSlider(entity, value01to100, commit, previewName)
  local previewKey = entity.entity_id .. (previewName and (":" .. previewName) or "")
  local previewed = sliderPreviews[previewKey]
  local value = previewed or value01to100 or 0
  return ui.slider({
    min = 0,
    max = 100,
    step = 1,
    value = value,
    width = 200,
    controlSize = "sm",
    onChange = function(nextValue)
      sliderPreviews[previewKey] = tonumber(nextValue) or value
      requestRender()
    end,
    onDragEnd = function(nextValue)
      local target = sliderPreviews[previewKey] or tonumber(nextValue) or value
      sliderPreviews[previewKey] = nil
      commit(target)
    end,
  })
end

local function coverPositionSlider(entity)
  return previewSlider(entity, entity.position or 0, function(target)
    sendCommand({ action = "set_cover_position", entity_id = entity.entity_id, value = target })
  end)
end

-- API 60 ui.segmented for cover favorite positions (falls back to a button when
-- only a single favorite is configured).
local function coverFavoriteButtons(entity)
  local positions = entity.favorite_positions
  if type(positions) ~= "table" or #positions == 0 then return nil end
  if #positions == 1 then
    local position = positions[1]
    return ui.row({ gap = 2 }, {
      ui.button({
        text = tostring(position) .. "%",
        variant = tonumber(entity.position) == position and "primary" or "ghost",
        controlSize = "sm",
        tooltip = "Move to " .. tostring(position) .. "%",
        onClick = function()
          sendCommand({ action = "set_cover_position", entity_id = entity.entity_id, value = position })
        end,
      }),
    })
  end
  local options = {}
  local selectedIndex = nil
  local currentPos = tonumber(entity.position)
  for index, position in ipairs(positions) do
    options[#options + 1] = {
      label = tostring(position) .. "%",
      value = tostring(position),
      tooltip = "Move to " .. tostring(position) .. "%",
    }
    if currentPos ~= nil and math.floor(currentPos + 0.5) == position then
      selectedIndex = index - 1
    end
  end
  return ui.segmented({
    key = "ha-cover-favorites-" .. entity.entity_id,
    options = options,
    selectedIndex = selectedIndex,
    onChange = function(_index, value)
      local pos = tonumber(value)
      if pos ~= nil then
        sendCommand({ action = "set_cover_position", entity_id = entity.entity_id, value = pos })
      end
    end,
  })
end

local function brightnessPercent(entity)
  return entity.brightness and math.floor((entity.brightness / 255) * 100 + 0.5) or 0
end

local function brightnessSlider(entity)
  local pct = brightnessPercent(entity)
  return previewSlider(entity, pct, function(target)
    sendCommand({ action = "set_brightness", entity_id = entity.entity_id, value = (target / 100) * 255 })
  end)
end

local function lightColorHex(entity)
  if entity.rgb ~= nil and entity.rgb_g ~= nil and entity.rgb_b ~= nil then
    return string.format("#%02x%02x%02x", entity.rgb, entity.rgb_g, entity.rgb_b)
  end
  return "#ffffff"
end

local function parseHexRgb(color)
  if type(color) ~= "string" then return nil end
  local red, green, blue = color:match("^#(%x%x)(%x%x)(%x%x)")
  if not red or not green or not blue then return nil end
  return { tonumber(red, 16), tonumber(green, 16), tonumber(blue, 16) }
end

local function lightHasColor(entity)
  local modes = entity.supported_color_modes
  if type(modes) == "string" and modes ~= "" then
    for mode in modes:gmatch("[^,%s]+") do
      if mode == "hs" or mode == "xy" or mode == "rgb" or mode == "rgbw" or mode == "rgbww" then
        return true
      end
    end
    return false
  end
  return entity.rgb ~= nil and entity.rgb_g ~= nil and entity.rgb_b ~= nil
end

local function lightHasColorTemperature(entity)
  local modes = entity.supported_color_modes
  if type(modes) == "string" and modes ~= "" then
    for mode in modes:gmatch("[^,%s]+") do
      if mode == "color_temp" then return true end
    end
    return false
  end
  return entity.color_temp_kelvin ~= nil
end

local function openLightColor(entity)
  noctalia.openColorPicker(lightColorHex(entity), function(color)
    local rgb = parseHexRgb(color)
    if not rgb then return end
    sendCommand({
      action = "set_color",
      entity_id = entity.entity_id,
      color = rgb,
    })
  end)
end

local function lightColorTemperatureSlider(entity)
  local minimum = tonumber(entity.min_color_temp_kelvin)
  local maximum = tonumber(entity.max_color_temp_kelvin)
  local current = tonumber(entity.color_temp_kelvin)
  if not minimum or not maximum or not current or maximum <= minimum then return nil end
  local pct = math.max(0, math.min(100, ((current - minimum) / (maximum - minimum)) * 100))
  return previewSlider(entity, pct, function(target)
    local kelvin = minimum + (target / 100) * (maximum - minimum)
    sendCommand({ action = "set_color_temperature", entity_id = entity.entity_id, value = kelvin })
  end, "color_temperature")
end

local function lightColorTemperatureRow(entity)
  local slider = lightColorTemperatureSlider(entity)
  if not slider then return nil end
  local minimum = tonumber(entity.min_color_temp_kelvin)
  local maximum = tonumber(entity.max_color_temp_kelvin)
  local current = tonumber(entity.color_temp_kelvin)
  local previewKey = entity.entity_id .. ":color_temperature"
  local shown = sliderPreviews[previewKey]
  local kelvin = shown and (minimum + (shown / 100) * (maximum - minimum)) or current
  return ui.row({ align = "center", gap = 6 }, {
    ui.row({ width = 28, align = "center" }, {
      ui.glyph({ name = "temperature", size = 14, color = "on_surface_variant" }),
    }),
    slider,
    ui.label({ text = tostring(math.floor(kelvin + 0.5)) .. " K", width = 52, fontSize = 11, color = "on_surface_variant" }),
  })
end

local function fanSlider(entity)
  return previewSlider(entity, entity.percentage or 0, function(target)
    sendCommand({ action = "set_percentage", entity_id = entity.entity_id, value = target })
  end)
end

local function fanOscillationButton(entity, onRightClick)
  if entity.oscillating == nil or not shared.isOn(entity.state) then return nil end
  local pending = pendingActions[entity.entity_id]
  local isBusy = pending ~= nil and pending.action == "oscillate"
  return ui.button({
    glyph = isBusy and pendingGlyph() or "arrows-left-right",
    variant = entity.oscillating and "primary" or "ghost",
    controlSize = "sm",
    tooltip = isBusy and "Updating…" or (entity.oscillating and "Stop oscillation" or "Start oscillation"),
    enabled = not isBusy,
    onClick = function()
      beginPending(entity, { action = "oscillate" })
      sendCommand({ action = "oscillate", entity_id = entity.entity_id, value = not entity.oscillating })
    end,
    onRightClick = onRightClick,
  })
end

-- API 60 ui.segmented for fan direction in details view.
local function fanDirectionSegmented(entity)
  if not shared.fanSupportsDirection(entity) then return nil end
  local direction = tostring(entity.direction or "forward"):lower()
  if direction ~= "reverse" then direction = "forward" end
  return ui.segmented({
    key = "ha-fan-direction-" .. entity.entity_id,
    options = {
      { label = "Forward", value = "forward", glyph = "rotate-clockwise-2", tooltip = "Forward direction" },
      { label = "Reverse", value = "reverse", glyph = "rotate-2", tooltip = "Reverse direction" },
    },
    selectedIndex = direction == "reverse" and 1 or 0,
    onChange = function(_index, value)
      if value == "forward" or value == "reverse" then
        sendCommand({ action = "direction", entity_id = entity.entity_id, value = value })
      end
    end,
  })
end

local function lockButtons(entity, includeOpen, onRightClick)
  local locked = tostring(entity.state or ""):lower() == "locked"
  local pending = pendingActions[entity.entity_id]
  local lockAction = locked and "unlock" or "lock"
  local isLockBusy = pending ~= nil and pending.action == ("lock:" .. lockAction)
  local buttons = {
    ui.button({
      glyph = isLockBusy and pendingGlyph() or (locked and "lock-open" or "lock"),
      variant = "ghost",
      controlSize = "sm",
      tooltip = isLockBusy and (locked and "Unlocking…" or "Locking…") or (locked and "Unlock" or "Lock"),
      enabled = not isLockBusy,
      onClick = function()
        beginPending(entity, { action = "lock:" .. lockAction })
        sendCommand({ action = "lock", entity_id = entity.entity_id, command = lockAction })
      end,
      onRightClick = onRightClick,
    }),
  }
  if includeOpen and shared.lockSupportsOpen(entity) then
    local isOpenBusy = pending ~= nil and pending.action == "lock:open"
    buttons[#buttons + 1] = ui.button({
      glyph = isOpenBusy and pendingGlyph() or "door-enter",
      variant = "ghost",
      controlSize = "sm",
      tooltip = isOpenBusy and "Opening…" or "Open door",
      enabled = not isOpenBusy,
      onClick = function()
        beginPending(entity, { action = "lock:open" })
        sendCommand({ action = "lock", entity_id = entity.entity_id, command = "open" })
      end,
      onRightClick = onRightClick,
    })
  end
  return ui.row({ gap = 2 }, buttons)
end

-- Compact target temperature control for the plain card and the details view.
local function climateButtons(entity, onRightClick)
  local target = levels.climateTarget(entity)
  if target == nil or not shared.isOn(entity.state) then return nil end
  local function button(glyph, tooltip, direction)
    return ui.button({
      glyph = glyph,
      variant = "ghost",
      controlSize = "sm",
      tooltip = tooltip,
      onClick = function() levels.stepClimate(entity, direction) end,
      onRightClick = onRightClick,
    })
  end
  return ui.row({ gap = 2, align = "center" }, {
    button("minus", "Cooler", -1),
    ui.label({ text = widgets.formatTemperature(target), width = 44, fontSize = 13, fontWeight = "semibold", textAlign = "center" }),
    button("plus", "Warmer", 1),
  })
end

local function mediaVolumeSlider(entity)
  local pct = entity.volume_level and math.floor(entity.volume_level * 100 + 0.5) or 0
  return previewSlider(entity, pct, function(target)
    sendCommand({ action = "media", entity_id = entity.entity_id, command = "volume_set", value = target / 100 })
  end)
end

local function mediaButton(entity, glyph, tooltip, command, value, onRightClick)
  local pending = pendingActions[entity.entity_id]
  local isBusy = pending ~= nil and pending.action == ("media:" .. command)
  return ui.button({
    glyph = isBusy and pendingGlyph() or glyph,
    variant = "ghost",
    controlSize = "sm",
    tooltip = isBusy and "Sending…" or tooltip,
    enabled = not isBusy,
    onClick = function()
      beginPending(entity, { action = "media:" .. command })
      sendCommand({ action = "media", entity_id = entity.entity_id, command = command, value = value })
    end,
    onRightClick = onRightClick,
  })
end

local function mediaButtons(entity, onRightClick)
  local playGlyph = entity.state == "playing" and "player-pause" or "player-play"
  local muteGlyph = entity.volume_muted and "volume-off" or "volume-2"
  return ui.row({ gap = 2 }, {
    mediaButton(entity, playGlyph, entity.state == "playing" and "Pause" or "Play", "play_pause", nil, onRightClick),
    mediaButton(entity, muteGlyph, entity.volume_muted and "Unmute" or "Mute", "volume_mute", not entity.volume_muted, onRightClick),
    mediaButton(entity, "power", "Turn media player on/off", "power", nil, onRightClick),
  })
end

local function remoteButton(entity, glyph, tooltip, command)
  return ui.button({
    glyph = glyph,
    variant = "ghost",
    controlSize = "sm",
    tooltip = tooltip,
    onClick = function()
      sendCommand({ action = "remote", entity_id = entity.remote, command = command })
    end,
  })
end

local function remoteControls(entity)
  if type(entity.remote) ~= "string" or entity.remote == "" then return nil end
  return ui.column({ gap = 2 }, {
    ui.row({ justify = "center", gap = 2 }, {
      remoteButton(entity, "arrow-up", "Up", "up"),
    }),
    ui.row({ justify = "center", gap = 2 }, {
      remoteButton(entity, "arrow-left", "Left", "left"),
      remoteButton(entity, "circle-check", "OK", "select"),
      remoteButton(entity, "arrow-right", "Right", "right"),
    }),
    ui.row({ justify = "center", gap = 2 }, {
      remoteButton(entity, "arrow-down", "Down", "down"),
    }),
    ui.row({ justify = "center", gap = 2 }, {
      remoteButton(entity, "home", "Home", "home"),
      remoteButton(entity, "arrow-left", "Back", "back"),
    }),
  })
end

local function detailsEntity()
  local attributes = details.attributes or {}
  local rgb = attributes.rgb_color
  local id = details.entity_id or detailsEntityId
  return {
    entity_id = id,
    state = details.state,
    name = attributes.friendly_name,
    icon = attributes.icon,
    remote = entityRemotes[id],
    brightness = attributes.brightness,
    percentage = attributes.percentage,
    oscillating = attributes.oscillating,
    direction = attributes.direction,
    temperature = attributes.temperature,
    min_temp = attributes.min_temp,
    max_temp = attributes.max_temp,
    target_temp_step = attributes.target_temp_step,
    supported_features = attributes.supported_features,
    panel_controls = panelControls[id] or domainControls[shared.domainOf(id)],
    position = attributes.current_position,
    favorite_positions = favoritePositions[id],
    volume_level = attributes.volume_level,
    volume_muted = attributes.is_volume_muted == true,
    media_title = attributes.media_title,
    media_artist = attributes.media_artist,
    supported_color_modes = type(attributes.supported_color_modes) == "table"
      and table.concat(attributes.supported_color_modes, ",") or attributes.supported_color_modes,
    color_temp_kelvin = attributes.color_temp_kelvin,
    min_color_temp_kelvin = attributes.min_color_temp_kelvin,
    max_color_temp_kelvin = attributes.max_color_temp_kelvin,
    rgb = type(rgb) == "table" and rgb[1] or nil,
    rgb_g = type(rgb) == "table" and rgb[2] or nil,
    rgb_b = type(rgb) == "table" and rgb[3] or nil,
    camera_image = details.camera_image,
    unit_of_measurement = attributes.unit_of_measurement,
    attributes = attributes,
  }
end

-- Optimistic toggle: shows the new state immediately and stays pending until
-- HA confirms or PENDING_TIMEOUT_MS elapses.
local function entityToggle(entity)
  local unavailable = shared.isUnavailable(entity.state)
  local pending = pendingActions[entity.entity_id]
  local checked = (pending and pending.checked ~= nil) and pending.checked or shared.isOn(entity.state)
  return ui.toggle({
    key = "ha-toggle-" .. entity.entity_id,
    width = 44,
    height = 24,
    checked = checked,
    enabled = not unavailable and pending == nil,
    onChange = function()
      beginPending(entity, { checked = not checked, action = "toggle" })
      sendCommand({ action = "toggle", entity_id = entity.entity_id })
    end,
  })
end

local function detailToggleButtons(entity, domain)
  local buttons = {}
  if domain == "fan" then
    local oscillationButton = fanOscillationButton(entity)
    if oscillationButton then buttons[#buttons + 1] = oscillationButton end
  elseif domain == "climate" then
    local temperature = climateButtons(entity)
    if temperature then buttons[#buttons + 1] = temperature end
  end
  buttons[#buttons + 1] = entityToggle(entity)
  return ui.row({ gap = 2, align = "center" }, buttons)
end

local function detailsControls(entity)
  local domain = shared.domainOf(entity.entity_id)
  local rows = {}

  if entity.panel_controls ~= nil then
    local custom = customPanelControls(entity)
    if custom then rows[#rows + 1] = custom end
  elseif domain == "cover" then
    rows[#rows + 1] = coverButtons(entity)
    if entity.position ~= nil then
      local shownPosition = sliderPreviews[entity.entity_id] or entity.position
      rows[#rows + 1] = ui.row({ align = "center", gap = 6 }, {
        ui.glyph({ name = "arrows-vertical", size = 14, color = "on_surface_variant" }),
        coverPositionSlider(entity),
        ui.label({ text = tostring(math.floor(shownPosition + 0.5)) .. "%", width = 38, fontSize = 11, color = "on_surface_variant" }),
      })
    end
    local favorites = coverFavoriteButtons(entity)
    if favorites then rows[#rows + 1] = favorites end
  elseif domain == "media_player" then
    rows[#rows + 1] = mediaButtons(entity)
    local remote = remoteControls(entity)
    if remote then rows[#rows + 1] = remote end
  elseif domain == "lock" then
    rows[#rows + 1] = lockButtons(entity, true)
  elseif shared.isToggleable(domain) then
    rows[#rows + 1] = detailToggleButtons(entity, domain)
  end

  if domain == "light" then
    if shared.isOn(entity.state) and entity.brightness ~= nil then
      local shownBrightness = sliderPreviews[entity.entity_id] or brightnessPercent(entity)
      rows[#rows + 1] = ui.row({ align = "center", gap = 6 }, {
        ui.row({ width = 28, align = "center" }, {
          ui.glyph({ name = "sun", size = 14, color = "on_surface_variant" }),
        }),
        brightnessSlider(entity),
        ui.label({ text = tostring(shownBrightness) .. "%", width = 38, fontSize = 11, color = "on_surface_variant" }),
      })
    end
    local temperature = lightHasColorTemperature(entity) and lightColorTemperatureRow(entity) or nil
    if temperature then rows[#rows + 1] = temperature end
    -- API 41 inline color picker with swatches inside Light details view.
    if lightHasColor(entity) then
      local entityId = entity.entity_id
      rows[#rows + 1] = ui.colorPicker({
        key = "ha-details-color-" .. entityId,
        value = colorPreviews[entityId] or lightColorHex(entity),
        alpha = false,
        inputs = "hex",
        swatches = LIGHT_COLOR_SWATCHES,
        onChange = function(color)
          if type(color) == "string" then
            colorPreviews[entityId] = color
          end
        end,
        onChangeEnd = function(color)
          colorPreviews[entityId] = nil
          local rgb = parseHexRgb(color)
          if rgb then
            sendCommand({ action = "set_color", entity_id = entityId, color = rgb })
          end
        end,
      })
    end
  elseif domain == "fan" then
    local directionControl = fanDirectionSegmented(entity)
    if directionControl then rows[#rows + 1] = directionControl end
    if shared.isOn(entity.state) and entity.percentage ~= nil then
      rows[#rows + 1] = ui.row({ align = "center", gap = 6 }, {
        ui.box({ width = 28, height = 1, fill = "on_surface/0" }),
        fanSlider(entity),
      })
    end
  elseif domain == "media_player" and entity.volume_level ~= nil then
    rows[#rows + 1] = ui.row({ align = "center", gap = 6 }, {
      ui.glyph({ name = entity.volume_muted and "volume-off" or "volume-2", size = 14, color = "on_surface_variant" }),
      mediaVolumeSlider(entity),
    })
  end

  if #rows == 0 then return nil end
  return ui.column({ gap = 6 }, rows)
end

local function toggleEditMode()
  if not editMode and editButtonHidden() then return end
  editMode = not editMode
  editingEntityId = nil
  editingSectionIndex = nil
  addingSection = false
  requestRender()
end

local function cancelRename()
  editingEntityId = nil
  requestRender()
end

local function saveRename()
  if editingEntityId then
    sendCommand({ action = "rename", entity_id = editingEntityId, label = editingLabelDraft })
  end
  editingEntityId = nil
  requestRender()
end

local function sectionIndexOf(entityId)
  for index, section in ipairs(sections) do
    for _, id in ipairs(section.entities or {}) do
      if id == entityId then return index end
    end
  end
  return 0
end

local function sectionName(index)
  if index and index > 0 and sections[index] then return sections[index].name end
  return "section-less"
end

local function nextSectionIndex(entityId)
  local current = sectionIndexOf(entityId)
  return current < #sections and current + 1 or 0
end

local function entityDropValue(sectionIndex, beforeEntity)
  if beforeEntity and beforeEntity ~= "" then
    return "section:" .. tostring(sectionIndex) .. ":before:" .. beforeEntity
  end
  return "section:" .. tostring(sectionIndex) .. ":end"
end

local function entityDropZone(sectionIndex, beforeEntity)
  return ui.dropZone({
    key = "ha-entity-gap-" .. tostring(sectionIndex) .. ":" .. tostring(beforeEntity or "end"),
    accepts = { ENTITY_DRAG_TYPE },
    value = entityDropValue(sectionIndex, beforeEntity),
    onDrop = "onEntityDropped",
    height = 3,
    radius = 6,
    expandOnDrag = true,
    hitSlop = 24,
  })
end

function onEntityDropped(payload, value)
  local sectionText, beforeEntity = value:match("^section:(%d+):before:(.+)$")
  if sectionText == nil then sectionText = value:match("^section:(%d+):end$") end
  if sectionText == nil or payload == nil or payload == "" then return end
  sendCommand({
    action = "drop",
    entity_id = payload,
    target_section = tonumber(sectionText) or 0,
    before_entity = beforeEntity,
  })
end

local function sectionDropZone(targetIndex)
  return ui.dropZone({
    key = "ha-section-gap-" .. tostring(targetIndex),
    accepts = { SECTION_DRAG_TYPE },
    value = tostring(targetIndex),
    onDrop = "onSectionDropped",
    height = 4,
    radius = 6,
    expandOnDrag = true,
    hitSlop = 20,
  })
end

function onSectionDropped(payload, value)
  local fromIndex = tonumber(payload)
  local targetIndex = tonumber(value)
  if not fromIndex or not targetIndex then return end
  sendCommand({ action = "drop_section", from_index = fromIndex, target_index = targetIndex })
end

local function startRenameSection(index)
  editingSectionIndex = index
  editingSectionDraft = sections[index].name or ""
  editingEntityId = nil
  requestRender()
end

local function cancelRenameSection()
  editingSectionIndex = nil
  requestRender()
end

local function startAddSection()
  editMode = true
  editingEntityId = nil
  editingSectionIndex = nil
  addingSection = true
  addingSectionDraft = ""
  requestRender()
end

local function cancelAddSection()
  addingSection = false
  addingSectionDraft = ""
  requestRender()
end

local function saveAddSection()
  local name = shared.trim(addingSectionDraft)
  if name == "" then return end
  addingSection = false
  addingSectionDraft = ""
  sendCommand({ action = "add_section", name = name })
  requestRender()
end

local function detailClipboardValue(value)
  local text
  if type(value) == "table" then
    text = noctalia.json.encode(value)
  elseif value == nil then
    text = "—"
  else
    text = tostring(value)
  end
  return text or "—"
end

local function detailValue(value)
  local text = detailClipboardValue(value)
  if #text > 500 then return text:sub(1, 497) .. "…", true end
  return text, false
end

local function detailTooltip(value)
  local full = detailClipboardValue(value)
  if #full > 80 then
    return full:sub(1, 240) .. (#full > 240 and "…" or "") .. "\nDouble-click to copy"
  end
  return "Double-click to copy"
end

local function copyDetailValueOnDoubleClick(label, value)
  local now = noctalia.nowMs()
  local previous = lastDetailValueClickAt[label] or 0
  if previous > 0 and now - previous <= 400 then
    lastDetailValueClickAt[label] = 0
    local copied = noctalia.copyToClipboard(detailClipboardValue(value), "text/plain")
    if copied then
      noctalia.notify("Home Assistant", "Copied " .. label .. " to clipboard")
    else
      noctalia.notifyError("Home Assistant", "Could not copy " .. label .. " to clipboard")
    end
  else
    lastDetailValueClickAt[label] = now
  end
end

local function detailRow(label, value)
  local shown = detailValue(value)
  return ui.row({ align = "start", gap = 10, paddingV = 4 }, {
    ui.label({ text = label, width = 125, fontSize = 11, color = "on_surface_variant", maxLines = 1 }),
    ui.row({
      key = "ha-detail-value-" .. label,
      flexGrow = 1,
      tooltip = detailTooltip(value),
      onClick = function() copyDetailValueOnDoubleClick(label, value) end,
    }, {
      ui.label({ text = shown, flexGrow = 1, fontSize = 12, maxLines = 4 }),
    }),
  })
end

local function attributeRow(label, value, index)
  local shown = detailValue(value)
  return ui.row({
    align = "start",
    gap = 10,
    padding = 6,
    radius = 6,
    fill = index % 2 == 0 and "surface/0.28" or "surface/0.16",
  }, {
    ui.label({ text = label, width = 135, fontSize = 11, color = "on_surface_variant", maxLines = 2 }),
    ui.row({
      key = "ha-attribute-value-" .. label,
      flexGrow = 1,
      tooltip = detailTooltip(value),
      onClick = function() copyDetailValueOnDoubleClick(label, value) end,
    }, {
      ui.label({ text = shown, flexGrow = 1, fontSize = 12, maxLines = 4 }),
    }),
  })
end

local function cameraPreview(entity)
  local previewHeight = 200
  local openStream = function()
    sendCommand({ action = "open_camera_stream", entity_id = entity.entity_id })
  end
  local preview
  if type(entity.camera_image) == "string" and entity.camera_image ~= "" then
    preview = ui.image({
      path = entity.camera_image,
      height = previewHeight,
      radius = 8,
      fit = "contain",
      tooltip = "Click to open live camera stream",
      onClick = openStream,
    })
  else
    preview = ui.column({
      height = previewHeight,
      radius = 8,
      fill = "surface/0.35",
      align = "center",
      justify = "center",
      gap = 8,
      tooltip = "Click to open live camera stream",
      onClick = openStream,
    }, {
      ui.glyph({ name = "camera-off", size = 32, color = "on_surface_variant" }),
      ui.label({ text = "No camera snapshot available", fontSize = 12, color = "on_surface_variant" }),
    })
  end
  return ui.column({ gap = 2 }, {
    preview,
    ui.row({ height = 36, justify = "end", align = "center" }, {
      ui.button({ text = "Open stream", glyph = "external-link", glyphSize = 16, height = 32, variant = "ghost", tooltip = "Open camera stream in VLC/mpv", onClick = openStream }),
    }),
  })
end

-- Convert HA's UTC / offset ISO-8601 timestamps into local time via noctalia.formatTime.
local function logbookTime(value)
  local epoch = shared.parseIsoTimestamp(value)
  if epoch ~= nil then
    return noctalia.formatTime("%Y-%m-%d", epoch), noctalia.formatTime("%H:%M", epoch)
  end
  local text = tostring(value or "")
  local date, time = text:match("^(%d%d%d%d%-%d%d%-%d%d)T(%d%d:%d%d)")
  return date, time or text:sub(1, 16)
end

local function logbookDayLabel(date)
  if not date then return "Activity" end
  local today = noctalia.formatTime("%Y-%m-%d")
  if date == today then return "Today" end
  local yesterday = noctalia.formatTime("%Y-%m-%d", os.time() - 24 * 60 * 60)
  if date == yesterday then return "Yesterday" end
  return date
end

local function logbookStateColor(entry)
  return shared.activityColorFor(entry.state, entry.message)
end

local function logbookMessage(entry)
  if type(entry.state) == "string" and entry.state ~= "" then return entry.state end
  return entry.message or "Activity"
end

local function activityEntry(entity, entry, isLast)
  local date, time = logbookTime(entry.when)
  local domain = type(entry.domain) == "string" and entry.domain or shared.domainOf(entity.entity_id)
  local activityColor = logbookStateColor(entry)
  local rail = {
    ui.row({ width = 14, height = 18, align = "center", justify = "center" }, {
      ui.glyph({ name = shared.glyphFor(domain, entity.icon, entry.state), size = 14, color = activityColor }),
    }),
  }
  if not isLast then
    rail[#rail + 1] = ui.box({ width = 2, height = 10, flexGrow = 1, fill = "outline_variant/0.55" })
  end
  local activityText = {
    ui.label({ text = tostring(logbookMessage(entry)), fontSize = 12, maxLines = 8 }),
  }
  if entry.actor then
    activityText[#activityText + 1] = ui.label({ text = tostring(entry.actor), fontSize = 11, color = "on_surface_variant", maxLines = 3 })
  end
  return {
    date = date,
    row = ui.row({ align = "stretch", gap = 8 }, {
      ui.column({ width = 14, align = "center", gap = 4, paddingV = 3 }, rail),
      ui.column({ flexGrow = 1, gap = 1, paddingV = 3 }, {
        ui.row({ align = "start", gap = 8 }, {
          ui.column({ flexGrow = 1, gap = 1 }, activityText),
          ui.label({ text = time, width = 40, fontSize = 11, color = "on_surface_variant", maxLines = 1 }),
        }),
      }),
    }),
  }
end

local function activityCard(entity)
  local body = {}
  if logbookErrorMessage ~= "" then
    body[#body + 1] = ui.label({ text = logbookErrorMessage, fontSize = 12, color = "error" })
  elseif logbookLoading then
    body[#body + 1] = ui.label({ text = "Loading activity…", fontSize = 12, color = "on_surface_variant" })
  elseif #logbook == 0 then
    body[#body + 1] = ui.label({ text = "No activity in the last 24 hours", fontSize = 12, color = "on_surface_variant" })
  else
    local rows = {}
    local visibleCount = logbookExpanded and #logbook or math.min(5, #logbook)
    local previousDate = nil
    for index = 1, visibleCount do
      local rendered = activityEntry(entity, logbook[index], index == visibleCount)
      if rendered.date ~= previousDate then
        rows[#rows + 1] = ui.label({ text = logbookDayLabel(rendered.date), fontSize = 11, fontWeight = "semibold", color = "on_surface_variant" })
        previousDate = rendered.date
      end
      rows[#rows + 1] = rendered.row
    end
    if #logbook > 5 then
      rows[#rows + 1] = ui.row({ justify = "center" }, {
        ui.button({
          text = logbookExpanded and "Show less" or ("Show " .. tostring(#logbook - 5) .. " more"),
          variant = "ghost",
          controlSize = "sm",
          onClick = function()
            logbookExpanded = not logbookExpanded
            requestRender()
          end,
        }),
      })
    end
    body[#body + 1] = ui.column({ gap = 0 }, rows)
  end
  return ui.column(CARD_STYLE, {
    sectionHeading("activity", "Activity"),
    ui.column({ gap = 0 }, body),
  })
end

-- Only re-render when the hovered bucket index actually changes.
local function handleGraphPointerMove(normX, _normY)
  local x = tonumber(normX)
  if not x or not history or not history.rawValues or #history.rawValues == 0 then
    return
  end
  local count = #history.rawValues
  local idx = math.max(1, math.min(count, math.floor(x * (count - 1) + 0.5) + 1))
  if historyHover and historyHover.idx == idx then return end
  local val = history.rawValues[idx]
  local startTime = history.start_time or (os.time() - 24 * 3600)
  local endTime = history.end_time or os.time()
  local bucketFraction = count > 1 and ((idx - 1) / (count - 1)) or 0
  local ts = startTime + bucketFraction * (endTime - startTime)
  local timeStr = noctalia.formatTime("%H:%M", math.floor(ts))
  historyHover = {
    idx = idx,
    value = val,
    time = timeStr,
    x = x,
  }
  requestRender()
end

local function handleGraphPointerLeave()
  if historyHover ~= nil then
    historyHover = nil
    requestRender()
  end
end

local function formatHistoryValue(val, unit)
  local num = tonumber(val)
  if num == nil then return tostring(val or "") end
  local str
  if math.abs(num - math.floor(num)) < 0.001 then
    str = string.format("%d", math.floor(num))
  elseif math.abs(num * 10 - math.floor(num * 10)) < 0.01 then
    str = string.format("%.1f", num)
  else
    str = string.format("%.2f", num)
  end
  if unit and unit ~= "" then
    local sep = (unit == "%") and "" or " "
    return str .. sep .. unit
  end
  return str
end

local function historyCard(entity)
  if not shared.isNumericEntity(entity) then
    return nil
  end

  local unit = entity.unit_of_measurement
    or (entity.attributes and entity.attributes.unit_of_measurement)
    or (history and history.unit)
    or ""

  if historyErrorMessage ~= "" then
    return ui.column(CARD_STYLE, {
      sectionHeading("chart-line", "History (24h)"),
      ui.label({ text = historyErrorMessage, fontSize = 12, color = "error" }),
    })
  end

  if historyLoading and (not history or history.entity_id ~= entity.entity_id or not history.available) then
    return ui.column(CARD_STYLE, {
      sectionHeading("chart-line", "History (24h)"),
      ui.label({ text = "Loading history…", fontSize = 12, color = "on_surface_variant" }),
    })
  end

  if not history or history.entity_id ~= entity.entity_id or not history.available or not history.normalized or #history.normalized == 0 then
    return nil
  end

  local headerRight
  if historyHover and historyHover.value ~= nil then
    headerRight = ui.row({ align = "center", gap = 6 }, {
      ui.label({ text = historyHover.time, fontSize = 11, color = "on_surface_variant" }),
      ui.label({
        text = formatHistoryValue(historyHover.value, unit),
        fontSize = 12,
        fontWeight = "semibold",
        color = "primary",
      }),
    })
  else
    local liveVal = tonumber(entity.state) or history.current
    headerRight = ui.label({
      text = formatHistoryValue(liveVal, unit),
      fontSize = 12,
      fontWeight = "semibold",
      color = "on_surface_variant",
    })
  end

  local graphControl = ui.graph({
    key = "ha-details-history-graph",
    values = history.normalized,
    color = "primary",
    lineWidth = 1.8,
    fillOpacity = 0.2,
    height = 90,
    onPointerMove = handleGraphPointerMove,
    onPointerLeave = handleGraphPointerLeave,
  })

  local footer = ui.row({ align = "center", justify = "space_between" }, {
    ui.label({ text = "24h ago", fontSize = 10, color = "on_surface_variant" }),
    ui.row({ align = "center", gap = 12 }, {
      ui.label({ text = "Min: " .. formatHistoryValue(history.min, unit), fontSize = 11, color = "on_surface_variant" }),
      ui.label({ text = "Max: " .. formatHistoryValue(history.max, unit), fontSize = 11, color = "on_surface_variant" }),
    }),
    ui.label({ text = "Now", fontSize = 10, color = "on_surface_variant" }),
  })

  return ui.column(CARD_STYLE, {
    ui.row({ align = "center", justify = "space_between" }, {
      sectionHeading("chart-line", "History (24h)"),
      headerRight,
    }),
    graphControl,
    footer,
  })
end

local RELATED_GROUP_LIMIT = 8
local RELATED_GROUP_LABELS = {
  device = "Same device",
  automation = "Used by automations",
  script = "Used by scripts",
  scene = "Used by scenes",
  group = "Member of groups",
}

local function detailsView()
  if detailsLoading then
    return ui.column({ flexGrow = 1, gap = 10 }, {
      ui.label({ text = "Loading entity details…", color = "on_surface_variant", fontSize = 12 }),
    })
  end
  if detailsErrorMessage ~= "" then
    return ui.column({ flexGrow = 1, gap = 10 }, {
      ui.label({ text = detailsErrorMessage, color = "error", fontSize = 12 }),
    })
  end

  local entity = detailsEntity()
  local controls = detailsControls(entity)
  local content = {}
  if not configuredSet()[entity.entity_id] then
    content[#content + 1] = ui.column(CARD_STYLE, {
      ui.row({ align = "center", justify = "space_between" }, {
        sectionHeading("smart-home", "Dashboard"),
        ui.button({
          text = "Add to dashboard",
          glyph = "plus",
          variant = "primary",
          controlSize = "sm",
          onClick = "onAddDetailsEntity",
        }),
      }),
    })
  end
  if controls then
    content[#content + 1] = ui.column(CARD_STYLE, {
      sectionHeading("settings", "Controls"),
      controls,
    })
  end
  if shared.domainOf(entity.entity_id) == "camera" then
    content[#content + 1] = ui.column(CARD_STYLE, {
      sectionHeading("camera", "Live preview"),
      cameraPreview(entity),
    })
  end
  local graphCard = historyCard(entity)
  if graphCard then
    content[#content + 1] = graphCard
  end
  content[#content + 1] = activityCard(entity)
  local detailsCard = {
    ui.row({ align = "center", justify = "space_between" }, {
      sectionHeading("info-circle", "Details"),
      ui.button({
        glyph = "external-link",
        variant = "ghost",
        controlSize = "sm",
        tooltip = "Open entity in Home Assistant",
        onClick = "onOpenEntityInHomeAssistant",
      }),
    }),
    detailRow("Entity", details.entity_id),
    detailRow("State", details.state),
    detailRow("Last changed", details.last_changed),
    detailRow("Last updated", details.last_updated),
  }
  local attributes = details.attributes or {}
  local keys = {}
  for key in pairs(attributes) do
    if tostring(key) ~= "entity_picture" then keys[#keys + 1] = tostring(key) end
  end
  table.sort(keys)
  if #keys > 0 then
    local attributeRows = {}
    for index, key in ipairs(keys) do
      if index > 80 then break end
      attributeRows[#attributeRows + 1] = attributeRow(key, attributes[key], index)
    end
    detailsCard[#detailsCard + 1] = sectionHeading("list-details", "Attributes (" .. tostring(#keys) .. ")", 12)
    detailsCard[#detailsCard + 1] = ui.column({ gap = 4 }, attributeRows)
    if #keys > 80 then
      detailsCard[#detailsCard + 1] = ui.label({ text = "Showing the first 80 attributes.", fontSize = 11, color = "on_surface_variant" })
    end
  end
  content[#content + 1] = ui.column(CARD_STYLE, detailsCard)
  local relatedRows = relatedEntityData.entity_id == entity.entity_id and relatedEntityData.rows or {}
  if #relatedRows > 0 or relatedEntityData.loading or (relatedEntityData.error or "") ~= "" then
    local relatedCard = { sectionHeading("affiliate", "Related entities") }
    if relatedEntityData.error and relatedEntityData.error ~= "" then
      relatedCard[#relatedCard + 1] = ui.label({ text = relatedEntityData.error, color = "error", fontSize = 11 })
    elseif #relatedRows == 0 then
      relatedCard[#relatedCard + 1] = ui.label({ text = "Loading related entities…", color = "on_surface_variant", fontSize = 11 })
    else
      local groupCounts = {}
      for _, row in ipairs(relatedRows) do groupCounts[row.group] = (groupCounts[row.group] or 0) + 1 end
      local shownGroup, shownInGroup = nil, 0
      for _, row in ipairs(relatedRows) do
        if row.group ~= shownGroup then
          shownGroup, shownInGroup = row.group, 0
          relatedCard[#relatedCard + 1] = ui.label({
            text = RELATED_GROUP_LABELS[shownGroup] or shownGroup,
            color = "on_surface_variant",
            fontSize = 10,
            fontWeight = "semibold",
          })
        end
        shownInGroup += 1
        if shownInGroup <= RELATED_GROUP_LIMIT then
          local domain = shared.domainOf(row.entity_id)
          local live = findConfiguredEntity(row.entity_id) or liveSearchEntities[row.entity_id]
          local clickable = {}
          for key, value in pairs(CARD_STYLE) do clickable[key] = value end
          clickable.key = "ha-related-" .. row.entity_id
          clickable.tooltip = (row.name or row.entity_id) .. "\n" .. row.entity_id
          local relatedEntityId = row.entity_id
          clickable.onClick = function() openDetails(relatedEntityId, "push") end
          relatedCard[#relatedCard + 1] = ui.row(clickable, {
            entityIcon({ entity_id = row.entity_id, name = row.name, state = live and live.state }, 18),
            ui.column({ gap = 0, flexGrow = 1 }, {
              ui.label({ text = row.name or row.entity_id, fontSize = 12, maxLines = 1 }),
              ui.label({ text = live and shared.statusText(live) or shared.domainLabel(domain), fontSize = 10, color = "on_surface_variant", maxLines = 1 }),
            }),
            ui.glyph({ name = "chevron-right", size = 13, color = "on_surface_variant" }),
          })
        elseif shownInGroup == RELATED_GROUP_LIMIT + 1 then
          relatedCard[#relatedCard + 1] = ui.label({
            text = "Showing " .. tostring(RELATED_GROUP_LIMIT) .. " of " .. tostring(groupCounts[shownGroup]) .. ".",
            color = "on_surface_variant",
            fontSize = 10,
          })
        end
      end
      if relatedEntityData.loading then
        relatedCard[#relatedCard + 1] = ui.label({ text = "Searching automations and scripts…", color = "on_surface_variant", fontSize = 10 })
      end
    end
    content[#content + 1] = ui.column(CARD_STYLE, relatedCard)
  end
  return ui.scroll({ flexGrow = 1, gap = 8 }, content)
end

local function saveRenameSection()
  if editingSectionIndex then
    sendCommand({ action = "rename_section", section_index = editingSectionIndex, name = editingSectionDraft })
  end
  editingSectionIndex = nil
  requestRender()
end

local function renameRow(entity)
  return ui.row({ align = "center", gap = 8 }, {
    entityIcon(entity, 20),
    ui.input({
      key = `ha-rename-{entity.entity_id}`,
      value = editingLabelDraft,
      flexGrow = 1,
      fontSize = 13,
      focus = true,
      selectAll = true,
      submitOnEnter = true,
      onChange = function(value) editingLabelDraft = value or "" end,
      onSubmit = function(value)
        editingLabelDraft = value or editingLabelDraft
        saveRename()
      end,
    }),
    ui.button({ glyph = "check", variant = "ghost", controlSize = "sm", tooltip = "Save", onClick = saveRename }),
    ui.button({ glyph = "x", variant = "ghost", controlSize = "sm", tooltip = "Cancel", onClick = cancelRename }),
  })
end

local function entityCardKey(entityId)
  return "ha-entity-card-" .. entityId .. ":" .. (editMode and "edit" or "view")
end

local function entityRow(entity, isOther, isSelected)
  local domain = shared.domainOf(entity.entity_id)
  if not isOther and editingEntityId == entity.entity_id then
    return ui.column(CARD_STYLE, { renameRow(entity) })
  end

  local on = shared.isOn(entity.state)
  local statusLine = shared.statusText(entity)
  local rowTooltip = (entity.name or entity.entity_id) .. "\n" .. entity.entity_id .. "\n" .. statusLine
  local openContextMenu = function() openEntityContextMenu(entity, isOther) end

  local header = {
    entityIcon(entity, 20),
    ui.column({ gap = 0, flexGrow = 1, tooltip = rowTooltip }, {
      ui.label({ text = entity.name or entity.entity_id, fontSize = 13, fontWeight = "semibold", maxLines = 1 }),
      ui.label({ text = statusLine, fontSize = 12, color = "on_surface/0.78", maxLines = 1 }),
    }),
  }
  if editMode and not isOther then
    local targetSection = nextSectionIndex(entity.entity_id)
    table.insert(header, 1, ui.dragSource({
      key = "ha-entity-grip-" .. entity.entity_id,
      dragType = ENTITY_DRAG_TYPE,
      payload = entity.entity_id,
      previewAncestor = 1,
      liftFromLayout = true,
      width = 22,
      height = 24,
      align = "center",
      justify = "center",
      tooltip = "Drag to reorder or move section",
    }, {
      ui.glyph({ name = "menu-2", size = 14, color = "on_surface_variant" }),
    }))
    header[#header + 1] = ui.button({
      glyph = "arrow-up",
      variant = "ghost",
      controlSize = "sm",
      tooltip = "Move up",
      onClick = function() sendCommand({ action = "reorder", entity_id = entity.entity_id, direction = -1 }) end,
    })
    header[#header + 1] = ui.button({
      glyph = "arrow-down",
      variant = "ghost",
      controlSize = "sm",
      tooltip = "Move down",
      onClick = function() sendCommand({ action = "reorder", entity_id = entity.entity_id, direction = 1 }) end,
    })
    header[#header + 1] = ui.button({
      glyph = "arrow-right",
      variant = "ghost",
      controlSize = "sm",
      tooltip = "Move to " .. sectionName(targetSection),
      onClick = function() sendCommand({ action = "move", entity_id = entity.entity_id, target_section = targetSection }) end,
    })
    header[#header + 1] = ui.button({
      glyph = "pencil",
      variant = "ghost",
      controlSize = "sm",
      tooltip = "Rename",
      onClick = function() startRename(entity) end,
    })
    header[#header + 1] = ui.button({
      glyph = "trash",
      variant = "ghost",
      controlSize = "sm",
      tooltip = "Remove from bar",
      onClick = function() sendCommand({ action = "remove", entity_id = entity.entity_id }) end,
    })
  elseif not isOther and entity.panel_controls ~= nil then
    local custom = customPanelControls(entity, openContextMenu)
    if custom then header[#header + 1] = custom end
  elseif not isOther and domain == "cover" then
    header[#header + 1] = coverButtons(entity, openContextMenu)
  elseif not isOther and domain == "media_player" then
    header[#header + 1] = mediaButtons(entity, openContextMenu)
  elseif not isOther and domain == "lock" then
    header[#header + 1] = lockButtons(entity, false, openContextMenu)
  elseif not isOther and shared.isToggleable(domain) then
    if domain == "light" and lightHasColor(entity) then
      header[#header + 1] = ui.button({
        glyph = "palette",
        variant = "ghost",
        controlSize = "sm",
        tooltip = "Set light color",
        onClick = function() openLightColor(entity) end,
        onRightClick = openContextMenu,
      })
    end
    if domain == "fan" then
      local oscillationButton = fanOscillationButton(entity, openContextMenu)
      if oscillationButton then header[#header + 1] = oscillationButton end
    elseif domain == "climate" then
      local temperature = climateButtons(entity, openContextMenu)
      if temperature then header[#header + 1] = temperature end
    end
    header[#header + 1] = entityToggle(entity)
  end

  -- Compact right-click target for native panel.openContextMenu on every row
  -- outside edit mode; left-clicking opens details.
  if not editMode then
    header[#header + 1] = ui.button({
      glyph = "dots-vertical",
      variant = "ghost",
      width = 24,
      height = 24,
      glyphSize = 14,
      tooltip = "Details (right-click for menu)",
      onClick = function() openDetails(entity.entity_id) end,
      onRightClick = openContextMenu,
    })
  end

  local rows = { ui.row({ align = "center", gap = 8 }, header) }
  if not editMode and not isOther then
    if domain == "light" then
      if on and entity.brightness ~= nil then
        local shownBrightness = sliderPreviews[entity.entity_id] or brightnessPercent(entity)
        rows[#rows + 1] = ui.row({ align = "center", gap = 6 }, {
          ui.row({ width = 28, align = "center" }, {
            ui.glyph({ name = "sun", size = 14, color = "on_surface_variant" }),
          }),
          brightnessSlider(entity),
          ui.label({ text = tostring(shownBrightness) .. "%", width = 38, fontSize = 11, color = "on_surface_variant" }),
        })
      end
      local temperature = lightHasColorTemperature(entity) and lightColorTemperatureRow(entity) or nil
      if temperature then rows[#rows + 1] = temperature end
    elseif domain == "fan" and on and entity.percentage ~= nil then
      rows[#rows + 1] = ui.row({ align = "center", gap = 6 }, {
        ui.box({ width = 28, height = 1, fill = "on_surface/0" }),
        fanSlider(entity),
      })
    elseif domain == "media_player" and entity.volume_level ~= nil then
      rows[#rows + 1] = ui.row({ align = "center", gap = 6 }, {
        ui.box({ width = 28, height = 1, fill = "on_surface/0" }),
        ui.glyph({ name = entity.volume_muted and "volume-off" or "volume-2", size = 14, color = "on_surface_variant" }),
        mediaVolumeSlider(entity),
      })
    end
  end
  local cardStyle = {}
  for key, value in pairs(CARD_STYLE) do cardStyle[key] = value end
  cardStyle.key = entityCardKey(entity.entity_id)
  if widgets.isCompact() then cardStyle.padding = 6 end
  if isSelected then
    cardStyle.border = "primary"
    cardStyle.borderWidth = 1
    cardStyle.fill = "surface_container/0.85"
  else
    cardStyle.border = "outline_variant/0"
    cardStyle.borderWidth = 0
  end
  if not editMode then cardStyle.onClick = function() openDetails(entity.entity_id) end end
  return ui.column(cardStyle, rows)
end

local function entityWidget(entity, width, isSelected)
  local entityId = entity.entity_id
  local domain = shared.domainOf(entityId)
  local pending = pendingActions[entityId]
  local on = shared.isOn(entity.state)
  if pending and pending.checked ~= nil then on = pending.checked end
  local ctx = {
    key = entityCardKey(entityId),
    selected = isSelected,
    on = on,
    busyGlyph = pending ~= nil and pendingGlyph() or nil,
    openDetails = function() openDetails(entityId) end,
    openMenu = function() openEntityContextMenu(entity, false) end,
    toggle = function()
      beginPending(entity, { checked = not on, action = "toggle" })
      sendCommand({ action = "toggle", entity_id = entityId })
    end,
  }
  if domain == "light" then
    local actual = shared.isOn(entity.state) and brightnessPercent(entity) or 0
    levels.rememberBrightness(entityId, actual)
    -- Turning on restores the previous brightness; show that until HA answers.
    if pending and pending.checked == true and actual == 0 then actual = levels.rememberedBrightness(entityId) end
    ctx.level = levels.value(entityId, actual)
    if levels.has(entityId) then ctx.on = ctx.level > 0 end
    ctx.slider = levels.slider(entityId, ctx.level, {
      instant = true,
      command = function(value) return { action = "set_brightness", entity_id = entityId, value = (value / 100) * 255 } end,
      read = function(row) return shared.isOn(row.state) and brightnessPercent(row) or 0 end,
    })
    return widgets.light(entity, width, ctx)
  elseif domain == "climate" then
    ctx.target = levels.climateTarget(entity)
    ctx.step = function(direction) levels.stepClimate(entity, direction) end
    return widgets.climate(entity, width, ctx)
  end
  ctx.position = levels.value(entityId, tonumber(entity.position))
  ctx.slider = levels.slider(entityId, ctx.position, {
    instant = false,
    command = function(value) return { action = "set_cover_position", entity_id = entityId, value = value } end,
    read = function(row) return row.position end,
  })
  ctx.command = function(command)
    levels.clear(entityId)
    beginPending(entity, { action = "cover:" .. command })
    sendCommand({ action = "cover", entity_id = entityId, command = command })
  end
  return widgets.cover(entity, width, ctx)
end

local function listView()
  local content = {}
  local currentVisible = {}
  local pq = shared.prepareSearch(listSearchText)
  local searchActive = pq ~= nil
  local showSearch = noctalia.getConfig("panel_show_search") == true
  local searchAtBottom = noctalia.getConfig("panel_search_position") ~= "top"
  local function entitySearch()
    return searchBox(
      listSearchText,
      listSearchFocusRevision,
      focusListSearch,
      "onEntitySearchChange",
      "onEntitySearchDomainClick",
      "onEntitySearchSubmit",
      "onEntitySearchClear"
    )
  end
  if showSearch and not searchAtBottom then content[#content + 1] = entitySearch() end
  if #entities == 0 and #configuredEntities == 0 and #sections == 0 and not searchActive then
    content[#content + 1] = ui.label({
      text = "No entities configured yet. Tap + Add to browse Home Assistant and pick some.",
      color = "on_surface_variant",
      fontSize = 12,
    })
  elseif searchActive and not editMode then
    local nodes, count = widgets.search.view(shared.trim(listSearchText), { rows = entities, sections = sections, live = liveSearchResults }, {
      selectedIndex = selectedItemIndex,
      register = function(entry)
        currentVisible[#currentVisible + 1] = entry
        return #currentVisible
      end,
      render = requestRender,
      busyGlyph = function(id) return pendingActions[id] ~= nil and pendingGlyph() or nil end,
      openDetails = openDetails,
      openMenu = openEntityContextMenu,
      send = sendCommand,
      act = function(item, primary)
        if item.configured then
          beginPending(item.row, { checked = primary.checked, action = "toggle" })
        elseif primary.checked ~= nil then
          item.row.state = primary.checked and "on" or "off"
        end
        sendCommand(primary.command)
        requestRender()
      end,
      goToRoom = function(index)
        widgets.overview.setRecentSection(sections[index].name)
        collapsedSections[tostring(index) .. ":" .. tostring(sections[index].name)] = false
        onEntitySearchClear()
      end,
    })
    for _, node in ipairs(nodes) do content[#content + 1] = node end
    if entitySearchError ~= "" then
      content[#content + 1] = ui.label({ text = "Other entities unavailable: " .. entitySearchError, color = "error", fontSize = 11 })
    elseif entitySearchLoading or pendingSearchQuery ~= nil then
      content[#content + 1] = ui.label({ text = "Searching other entities…", color = "on_surface_variant", fontSize = 12 })
    elseif count == 0 then
      content[#content + 1] = ui.label({ text = "No matching entities.", color = "on_surface_variant", fontSize = 12 })
    end
  else
    local byId, shown = {}, {}
    for _, entity in ipairs(entities) do byId[entity.entity_id] = entity end

    local function rowFor(id)
      return byId[id] or { entity_id = id, state = nil, name = id }
    end

    local function matches(entity, secName)
      if not searchActive then return true end
      return shared.matchScore(
        entity._eid_lower or entity.entity_id,
        entity._name_lower or entity.name,
        secName,
        entity.display_state or entity.state or shared.statusText(entity),
        pq
      ) ~= nil
    end

    local sectionEntities = {}
    local localMatchCount = 0
    for _, section in ipairs(sections) do
      for _, id in ipairs(section.entities or {}) do sectionEntities[id] = true end
    end

    local function sectionView(section, index)
      if sectionVisibility[index] == false and not editMode then
        for _, id in ipairs(section.entities or {}) do shown[id] = true end
        return
      end
      local sectionHasMatch = false
      if searchActive then
        for _, id in ipairs(section.entities or {}) do
          if not hidden[id] and matches(rowFor(id), section.name) then
            sectionHasMatch = true
            break
          end
        end
        if not sectionHasMatch then return end
      end
      local key = tostring(index) .. ":" .. tostring(section.name)
      local collapsed = collapsedSections[key]
      if collapsed == nil then collapsed = widgets.overview.startsCollapsed(section) end
      if searchActive then collapsed = false end

      local matchingEntities = {}
      local seenInSection = {}
      for _, id in ipairs(section.entities or {}) do
        if not hidden[id] and matches(rowFor(id), section.name) and not shown[id] and not seenInSection[id] then
          matchingEntities[#matchingEntities + 1] = id
          seenInSection[id] = true
        end
      end
      if #matchingEntities == 0 and not editMode then return end

      local headerKey = "ha-section-header-" .. tostring(index) .. ":" .. (editMode and "edit" or "view") .. ":" .. (editingSectionIndex == index and "rename" or "normal")
      local sectionItemIndex = #currentVisible + 1
      local isSectionSelected = not editMode and selectedItemIndex == sectionItemIndex
      currentVisible[sectionItemIndex] = {
        type = "section",
        index = index,
        key = key,
        scrollKey = headerKey,
        name = section.name,
        section = section,
      }

      local sectionRows, sectionShown = {}, {}
      local function register(id)
        localMatchCount += 1
        sectionShown[id] = true
        shown[id] = true
        if collapsed then return false end
        local itemIndex = #currentVisible + 1
        currentVisible[itemIndex] = {
          type = "entity",
          entityId = id,
          scrollKey = entityCardKey(id),
          sectionKey = key,
          sectionIndex = index,
        }
        return not editMode and selectedItemIndex == itemIndex
      end
      local tileIds, cardIds = {}, matchingEntities
      if not editMode and not searchActive then tileIds, cardIds = widgets.split(matchingEntities, rowFor) end
      for _, row in ipairs(widgets.rows(tileIds, rowFor, entityWidget, register)) do sectionRows[#sectionRows + 1] = row end
      for _, id in ipairs(cardIds) do
        if editMode then sectionRows[#sectionRows + 1] = entityDropZone(index, id) end
        sectionRows[#sectionRows + 1] = entityRow(rowFor(id), false, register(id))
      end
      if editMode then sectionRows[#sectionRows + 1] = entityDropZone(index) end
      local sectionHeader
      if editingSectionIndex == index then
        sectionHeader = ui.row({ key = headerKey, align = "center", gap = 4 }, {
          ui.input({
            key = `ha-section-rename-{index}`,
            value = editingSectionDraft,
            flexGrow = 1,
            fontSize = 13,
            focus = true,
            selectAll = true,
            submitOnEnter = true,
            onChange = function(value) editingSectionDraft = value or "" end,
            onSubmit = function(value)
              editingSectionDraft = value or editingSectionDraft
              saveRenameSection()
            end,
          }),
          ui.button({ glyph = "check", variant = "ghost", controlSize = "sm", tooltip = "Save section name", onClick = saveRenameSection }),
          ui.button({ glyph = "x", variant = "ghost", controlSize = "sm", tooltip = "Cancel", onClick = cancelRenameSection }),
        })
      else
        local activeIcons = {}
        local activeCount = 0
        for _, id in ipairs(section.entities or {}) do
          if sectionShown[id] and shared.domainOf(id) ~= "cover" and shared.isOn(rowFor(id).state) then
            activeCount += 1
            if #activeIcons < 8 then activeIcons[#activeIcons + 1] = entityIcon(rowFor(id), 14) end
          end
        end
        if activeCount > #activeIcons then
          activeIcons[#activeIcons + 1] = ui.label({ text = "+" .. tostring(activeCount - #activeIcons), fontSize = 10, color = "on_surface_variant" })
        end
        local sectionHeaderChildren = {
          ui.button({
            text = (collapsed and "▸ " or "▾ ") .. section.name,
            variant = "ghost",
            height = 24,
            flexGrow = 1,
            fontSize = 12,
            contentAlign = "start",
            onClick = function()
              if not editMode then selectedItemIndex = sectionItemIndex end
              collapsedSections[key] = not collapsed
              requestRender()
            end,
          }),
        }
        if #activeIcons > 0 then
          sectionHeaderChildren[#sectionHeaderChildren + 1] = ui.row({ align = "center", gap = 2 }, activeIcons)
        end
        if editMode then
          table.insert(sectionHeaderChildren, 1, ui.dragSource({
            key = "ha-section-grip-" .. tostring(index),
            dragType = SECTION_DRAG_TYPE,
            payload = tostring(index),
            previewAncestor = 1,
            liftFromLayout = true,
            width = 22,
            height = 24,
            align = "center",
            justify = "center",
            tooltip = "Drag to reorder section",
          }, {
            ui.glyph({ name = "menu-2", size = 14, color = "on_surface_variant" }),
          }))
          if index > 1 then
            sectionHeaderChildren[#sectionHeaderChildren + 1] = ui.button({
              glyph = "arrow-up",
              variant = "ghost",
              controlSize = "sm",
              tooltip = "Move section up",
              onClick = function() sendCommand({ action = "reorder_section", section_index = index, direction = -1 }) end,
            })
          end
          if index < #sections then
            sectionHeaderChildren[#sectionHeaderChildren + 1] = ui.button({
              glyph = "arrow-down",
              variant = "ghost",
              controlSize = "sm",
              tooltip = "Move section down",
              onClick = function() sendCommand({ action = "reorder_section", section_index = index, direction = 1 }) end,
            })
          end
          sectionHeaderChildren[#sectionHeaderChildren + 1] = ui.button({
            glyph = "pencil",
            variant = "ghost",
            controlSize = "sm",
            tooltip = "Rename section",
            onClick = function() startRenameSection(index) end,
          })
        end
        local headerStyle = {
          key = headerKey,
          align = "center",
          gap = 2,
          radius = 8,
          paddingH = 4,
          paddingV = 2,
        }
        if isSectionSelected then
          headerStyle.border = "primary"
          headerStyle.borderWidth = 1
          headerStyle.fill = "surface_container/0.85"
        else
          headerStyle.border = "outline_variant/0"
          headerStyle.borderWidth = 0
          headerStyle.fill = "#00000000"
        end
        sectionHeader = ui.row(headerStyle, sectionHeaderChildren)
      end
      local children = { sectionHeader }
      if not collapsed then
        children[#children + 1] = ui.column({ gap = 8 }, sectionRows)
      elseif editMode then
        children[#children + 1] = entityDropZone(index)
      end
      content[#content + 1] = ui.column({ key = "ha-section-" .. tostring(index) .. ":" .. (editMode and "edit" or "view"), gap = 4 }, children)
    end

    local needsAttention = {}
    if not editMode and not searchActive then
      for _, item in ipairs(widgets.overview.attention()) do
        local id = item.row.entity_id
        local itemIndex = #currentVisible + 1
        needsAttention[id] = true
        currentVisible[itemIndex] = { type = "entity", entityId = id, scrollKey = widgets.overview.attentionKey(id) }
        content[#content + 1] = widgets.overview.attentionCard(item, {
          selected = selectedItemIndex == itemIndex,
          busyGlyph = pendingActions[id] ~= nil and pendingGlyph() or nil,
          openDetails = function() openDetails(id) end,
          run = function(command)
            beginPending(item.row, { action = "attention" })
            sendCommand(command)
          end,
        })
      end
    end

    local ungrouped = {}
    for _, id in ipairs(configuredEntities) do
      if not sectionEntities[id] and not needsAttention[id] and not hidden[id] and matches(rowFor(id)) then
        ungrouped[#ungrouped + 1] = id
        localMatchCount += 1
        shown[id] = true
      end
    end
    local function registerUngrouped(id)
      local itemIndex = #currentVisible + 1
      currentVisible[itemIndex] = { type = "entity", entityId = id, scrollKey = entityCardKey(id) }
      return not editMode and selectedItemIndex == itemIndex
    end
    local tileIds, cardIds = {}, ungrouped
    if not editMode and not searchActive then tileIds, cardIds = widgets.split(ungrouped, rowFor) end
    for _, row in ipairs(widgets.rows(tileIds, rowFor, entityWidget, registerUngrouped)) do content[#content + 1] = row end
    for _, id in ipairs(cardIds) do
      if editMode then content[#content + 1] = entityDropZone(0, id) end
      content[#content + 1] = entityRow(rowFor(id), false, registerUngrouped(id))
    end
    if editMode then content[#content + 1] = entityDropZone(0) end
    if editMode then
      for index, section in ipairs(sections) do
        content[#content + 1] = sectionDropZone(index)
        sectionView(section, index)
      end
    else
      for _, index in ipairs(widgets.overview.sectionOrder(sections)) do sectionView(sections[index], index) end
    end
    if editMode then content[#content + 1] = sectionDropZone(#sections + 1) end

    if searchActive and localMatchCount == 0 then
      content[#content + 1] = ui.label({ text = "No matching entities.", color = "on_surface_variant", fontSize = 12 })
    end
  end
  visibleItems = currentVisible
  if selectedItemIndex ~= nil and selectedItemIndex > #visibleItems then
    selectedItemIndex = #visibleItems > 0 and #visibleItems or nil
  end
  local selectedItem = (not editMode and selectedItemIndex ~= nil) and visibleItems[selectedItemIndex] or nil
  -- The list is as wide as the header and the search field. Its scroll view is
  -- wider, so that its own padding and the scrollbar lie in the panel's margin.
  content = { ui.column({ width = widgets.CONTENT_WIDTH, gap = widgets.gap() }, content) }
  local entityList = ui.scroll({
    flexGrow = 1,
    revealKey = selectedItem and selectedItem.scrollKey or nil,
  }, content)
  -- Only a row in a column that does not stretch may be wider than the panel.
  entityList = ui.column({ flexGrow = 1, align = "start" }, {
    ui.row({
      flexGrow = 1,
      align = "stretch",
      width = widgets.CONTENT_WIDTH + widgets.SCROLL_PADDING * 2 + widgets.SCROLLBAR_LANE,
      translateX = -widgets.SCROLL_PADDING,
    }, { entityList }),
  })
  if showSearch and searchAtBottom then
    return ui.column({ flexGrow = 1, gap = 8 }, { entityList, entitySearch() })
  end
  return entityList
end

-- ── Browse view ──────────────────────────────────────────────────────────────

local function filterOptionIndex(options, selected)
  for index, option in ipairs(options) do
    if option.id == selected then return index - 1 end
  end
  return 0
end

local function optionLabels(options)
  local labels = {}
  for _, option in ipairs(options) do labels[#labels + 1] = option.label end
  return labels
end

local function domainSelect()
  local options = { { id = "all", label = "All" } }
  for _, domain in ipairs(PANEL_DOMAIN_CHIPS) do
    options[#options + 1] = { id = domain, label = shared.domainLabel(domain) }
  end
  return ui.select({
    key = "ha_domain_filter",
    options = optionLabels(options),
    selectedIndex = filterOptionIndex(options, domainFilter),
    flexGrow = 1,
    controlSize = "sm",
    onChange = function(index)
      local option = options[(tonumber(index) or 0) + 1]
      if option then setDomainFilter(option.id) end
    end,
  })
end

local function areaSelect()
  local options = { { id = "all", label = #areas == 0 and "Loading…" or "All" } }
  for _, area in ipairs(areas) do
    options[#options + 1] = { id = area.id, label = area.name }
  end
  return ui.select({
    key = "ha_area_filter",
    options = optionLabels(options),
    selectedIndex = filterOptionIndex(options, areaFilter),
    flexGrow = 1,
    controlSize = "sm",
    onChange = function(index)
      local option = options[(tonumber(index) or 0) + 1]
      if option then setAreaFilter(option.id) end
    end,
  })
end

local function browseRow(row)
  local configured = configuredSet()
  local already = configured[row.entity_id] == true
  return ui.row({ align = "center", gap = 8, paddingV = 4 }, {
    ui.column({ gap = 0, flexGrow = 1, tooltip = row.name .. "\n" .. row.entity_id }, {
      ui.label({ text = row.name, fontSize = 13, maxLines = 1 }),
      ui.label({ text = row.entity_id, fontSize = 10, color = "on_surface_variant", maxLines = 1 }),
    }),
    already
      and ui.glyph({ name = "check", size = 16, color = "primary" })
      or ui.button({
        glyph = "plus",
        variant = "ghost",
        controlSize = "sm",
        tooltip = "Add to bar",
        onClick = function() sendCommand({ action = "add", entity_id = row.entity_id }) end,
      }),
  })
end

local function browseView()
  local content = {
    searchBox(
      searchText,
      browseSearchFocusRevision,
      focusBrowseSearch,
      "onSearchChange",
      "onSearchDomainClick"
    ),
    ui.row({ align = "center", gap = 8 }, {
      ui.label({ text = "Domain", width = 52, fontSize = 11, fontWeight = "semibold", color = "on_surface_variant" }),
      domainSelect(),
    }),
    ui.row({ align = "center", gap = 8 }, {
      ui.label({ text = "Area", width = 52, fontSize = 11, fontWeight = "semibold", color = "on_surface_variant" }),
      areaSelect(),
    }),
  }
  if browseErrorMessage ~= "" then
    content[#content + 1] = ui.label({ text = browseErrorMessage, color = "error", fontSize = 11 })
  end

  local rows = filteredBrowseRows()
  local results = {}
  for _, row in ipairs(rows) do results[#results + 1] = browseRow(row) end
  if #results == 0 and not browseLoading then
    results[#results + 1] = ui.label({ text = "No matches yet.", color = "on_surface_variant", fontSize = 12 })
  end
  if browseLoading then
    results[#results + 1] = ui.label({ text = "Loading…", color = "on_surface_variant", fontSize = 12 })
  elseif browseMore then
    results[#results + 1] = ui.button({
      text = "Load more",
      variant = "ghost",
      controlSize = "sm",
      onClick = function() fetchBrowsePage(false) end,
    })
  end
  content[#content + 1] = ui.scroll({ flexGrow = 1, gap = 2 }, results)

  return ui.column({ flexGrow = 1, gap = 10 }, content)
end

-- ── Header + root ────────────────────────────────────────────────────────────

local function connectionStatus()
  if errorMessage ~= "" then return { color = "error", text = "Error" } end
  if lastRefreshedAt ~= nil then return { color = "primary", text = "Connected" } end
  return { color = "on_surface_variant", text = "Connecting…" }
end

local function header()
  if view == "list" then
    local status = connectionStatus()
    local left = ui.row({ align = "center", gap = 8 }, {
      ui.image({ path = "assets/home-assistant-icon.png", width = 32, height = 32, fit = "contain" }),
      ui.column({ gap = 1 }, {
        ui.label({ text = "Home Assistant", fontSize = 15, fontWeight = "bold" }),
        ui.row({ align = "center", gap = 5 }, {
          ui.box({ width = 8, height = 8, radius = 4, fill = status.color }),
          ui.label({ text = status.text, fontSize = 11, color = "on_surface_variant" }),
          ui.button({
            glyph = "external-link",
            variant = "ghost",
            width = 18,
            height = 18,
            glyphSize = 11,
            tooltip = "Open Home Assistant",
            onClick = "onOpenDashboard",
          }),
        }),
      }),
    })
    local right = {}
    if editMode or not editButtonHidden() then
      right[#right + 1] = ui.button({
        glyph = editMode and "check" or "pencil",
        variant = editMode and "primary" or "ghost",
        tooltip = editMode and "Done editing" or "Rename or remove entities",
        onClick = "onToggleEditMode",
      })
    end
    right[#right + 1] = ui.button({ glyph = "settings", variant = "ghost", tooltip = "Plugin settings", onClick = "onSettings" })
    return ui.row({ align = "center", justify = "space_between" }, {
      left,
      ui.row({ align = "center", gap = 2 }, right),
    })
  elseif view == "browse" then
    return ui.row({ align = "center", gap = 8 }, {
      ui.button({ glyph = "arrow-left", variant = "ghost", controlSize = "sm", onClick = "onBackToList" }),
      ui.label({ text = "Add entity", fontSize = 15, fontWeight = "bold" }),
    })
  end
  local attributes = details.attributes or {}
  local titleEntity
  if not detailsLoading and detailsErrorMessage == "" then
    titleEntity = detailsEntity()
  else
    titleEntity = findConfiguredEntity(detailsEntityId)
  end
  local title = attributes.friendly_name
    or (titleEntity and titleEntity.name)
    or details.entity_id
    or detailsEntityId
    or "Entity details"
  local children = {
    ui.button({ glyph = "arrow-left", variant = "ghost", controlSize = "sm", onClick = "onBack" }),
  }
  if titleEntity then
    children[#children + 1] = entityIcon(titleEntity, 20)
  end
  local titleLabels = {
    ui.label({ text = title, fontSize = 15, fontWeight = "bold", maxLines = 1 }),
  }
  if titleEntity then
    titleLabels[#titleLabels + 1] = ui.label({
      text = shared.statusText(titleEntity),
      fontSize = 11,
      color = "on_surface_variant",
      maxLines = 1,
    })
  end
  children[#children + 1] = ui.column({ gap = 0, flexGrow = 1 }, titleLabels)
  return ui.row({ align = "center", gap = 8 }, children)
end

local function footer()
  local children = {}
  if addingSection then
    children[#children + 1] = ui.row({ align = "center", gap = 6 }, {
      ui.input({
        key = "ha-new-section",
        placeholder = "Section name",
        value = addingSectionDraft,
        flexGrow = 1,
        fontSize = 13,
        focus = true,
        submitOnEnter = true,
        onChange = function(value) addingSectionDraft = value or "" end,
        onSubmit = function(value)
          addingSectionDraft = value or addingSectionDraft
          saveAddSection()
        end,
      }),
      ui.button({ glyph = "check", variant = "ghost", controlSize = "sm", tooltip = "Create section", onClick = saveAddSection }),
      ui.button({ glyph = "x", variant = "ghost", controlSize = "sm", tooltip = "Cancel", onClick = cancelAddSection }),
    })
  end
  local buttons = {}
  if editMode then
    buttons[#buttons + 1] = ui.button({ text = "Section", glyph = "layout-list", variant = "ghost", controlSize = "sm", tooltip = "Add section", onClick = startAddSection })
    buttons[#buttons + 1] = ui.button({ text = "Add", glyph = "plus", variant = "ghost", controlSize = "sm", tooltip = "Add entity", onClick = "onOpenBrowser" })
  end
  children[#children + 1] = ui.row({ align = "center", justify = "space_between" }, buttons)
  return ui.column({ gap = 6 }, children)
end

render = function()
  if not panelOpen then return end
  renderPending = false
  local children = { header() }
  if errorMessage ~= "" and view == "list" then
    children[#children + 1] = ui.row({ fill = "error/0.08", radius = 8, paddingH = 9, paddingV = 6, align = "center", gap = 6 }, {
      ui.glyph({ name = "alert-circle", size = 12, color = "error" }),
      ui.label({ text = errorMessage, fontSize = 11, color = "error", maxLines = 1, flexGrow = 1 }),
      ui.button({
        glyph = "refresh",
        variant = "ghost",
        controlSize = "sm",
        tooltip = "Retry connection",
        onClick = function() sendCommand({ action = "refresh" }) end,
      }),
    })
  end
  children[#children + 1] = view == "list" and listView() or (view == "browse" and browseView() or detailsView())
  if view == "list" and editMode then children[#children + 1] = footer() end
  syncPanelTicks()
  -- The host already keeps a margin around the panel.
  panel.render(ui.column({ flexGrow = 1, gap = 8 }, children))
end

-- ── State watches ────────────────────────────────────────────────────────────

noctalia.state.watch("ha.layout", function(value)
  applyLayout(value)
  requestRender()
end)

noctalia.state.watch("ha.status", function(value)
  applyStatus(value)
  requestRender()
end)

noctalia.state.watch("ha.entity_search_result", function(value)
  if type(value) ~= "table" or value.query ~= widgets.search.liveQuery(listSearchText) then return end
  liveSearchEntities = {}
  local results = {}
  for _, row in ipairs(value.rows or {}) do
    if type(row) == "table" and type(row.entity_id) == "string" then
      liveSearchEntities[row.entity_id] = row
      results[#results + 1] = row
    end
  end
  liveSearchResults = results
  requestRender()
end)

noctalia.state.watch("ha.entity_search_loading", function(value)
  entitySearchLoading = value == true
  requestRender()
end)

noctalia.state.watch("ha.entity_search_error", function(value)
  entitySearchError = type(value) == "string" and value or ""
  requestRender()
end)

noctalia.state.watch("ha.details", function(value)
  details = type(value) == "table" and value or {}
  detailsLoading = false
  reconcilePendingFromDetails(details)
  requestRender()
end)

noctalia.state.watch("ha.related_entities", function(value)
  relatedEntityData = type(value) == "table" and value or { rows = {} }
  requestRender()
end)

noctalia.state.watch("ha.details_error", function(value)
  detailsErrorMessage = type(value) == "string" and value or ""
  if detailsErrorMessage ~= "" then detailsLoading = false end
  requestRender()
end)

noctalia.state.watch("ha.logbook", function(value)
  logbook = type(value) == "table" and value or {}
  logbookLoading = false
  requestRender()
end)

noctalia.state.watch("ha.logbook_error", function(value)
  logbookErrorMessage = type(value) == "string" and value or ""
  if logbookErrorMessage ~= "" then logbookLoading = false end
  requestRender()
end)

noctalia.state.watch("ha.history", function(value)
  history = type(value) == "table" and value or {}
  historyLoading = false
  historyHover = nil
  requestRender()
end)

noctalia.state.watch("ha.history_error", function(value)
  historyErrorMessage = type(value) == "string" and value or ""
  if historyErrorMessage ~= "" then historyLoading = false end
  requestRender()
end)

noctalia.state.watch("ha.history_loading", function(value)
  historyLoading = value == true
  requestRender()
end)

noctalia.state.watch("ha.browse_error", function(value)
  browseErrorMessage = type(value) == "string" and value or ""
  if browseErrorMessage ~= "" then browseLoading = false end
  requestRender()
end)

noctalia.state.watch("ha.browse_result", function(result)
  if type(result) ~= "table" then return end
  if result.domain ~= domainFilter or result.area ~= areaFilter then return end
  browseLoading = false
  for _, row in ipairs(result.rows or {}) do
    browseRows[#browseRows + 1] = row
  end
  browseOffset = (result.offset or 0) + (result.limit or 0)
  browseMore = result.more == true
  requestRender()
end)

noctalia.state.watch("ha.areas", function(value)
  areas = type(value) == "table" and value or {}
  requestRender()
end)

-- ── Entry points ─────────────────────────────────────────────────────────────

function onConfigChanged()
  if editButtonHidden() then
    editMode = false
    addingSection = false
    addingSectionDraft = ""
  end
  requestRender()
end

function onOpen()
  panelOpen = true
  widgets.overview.setRecentSection(
    noctalia.getConfig("panel_recent_first") ~= false and noctalia.state.get("ha.recent_section") or nil
  )
  pendingActions = {}
  colorPreviews = {}
  pendingSearchQuery = nil
  searchDebounceMs = 0
  local restoredDetailsEntityId
  if preservePanelState() and view == "details" and type(detailsEntityId) == "string" and detailsEntityId ~= "" then
    restoredDetailsEntityId = detailsEntityId
  else
    view = "list"
  end
  local showSearch = noctalia.getConfig("panel_show_search") == true
  if view == "list" then
    if showSearch then
      selectedItemIndex = nil
      focusListSearch = true
    else
      selectedItemIndex = 1
      focusListSearch = false
    end
  else
    selectedItemIndex = nil
    focusListSearch = false
  end
  if preservePanelState() then
    listSearchFocusRevision += 1
    liveSearchEntities = {}
    if shared.trim(listSearchText) ~= "" then
      sendCommand({ action = "search", query = widgets.search.liveQuery(listSearchText) })
    end
  else
    listSearchText = ""
    collapsedSections = {}
    liveSearchEntities = {}
    liveSearchResults = nil
    listSearchFocusRevision += 1
    sendCommand({ action = "search", query = "" })
  end
  editMode = false
  editingEntityId = nil
  editingSectionIndex = nil
  addingSection = false
  addingSectionDraft = ""
  widgets.search.reset()
  -- The launcher asks for an entity right before it opens the panel.
  local wanted = noctalia.state.get("ha.open_entity")
  if type(wanted) == "table" and type(wanted.entity_id) == "string" and noctalia.nowMs() - (tonumber(wanted.at) or 0) < 5000 then
    noctalia.state.set("ha.open_entity", {})
    view = "details"
    detailsHistory = {}
    selectedItemIndex = nil
    focusListSearch = false
    restoredDetailsEntityId = wanted.entity_id
  end
  if restoredDetailsEntityId then
    detailsEntityId = restoredDetailsEntityId
    details = {}
    detailsLoading = true
    detailsErrorMessage = ""
    lastDetailValueClickAt = {}
    logbook = {}
    logbookLoading = true
    logbookErrorMessage = ""
    logbookExpanded = false
    history = {}
    historyLoading = true
    historyErrorMessage = ""
    historyHover = nil
  else
    detailsEntityId = nil
  end
  animationAngle = 0
  animationElapsedMs = 0
  busyFrame = 1
  busyElapsedMs = 0
  sendCommand({ action = "refresh" })
  if restoredDetailsEntityId then
    sendCommand({ action = "details", entity_id = restoredDetailsEntityId })
  end
  render()
end

function onClose()
  panelOpen = false
  -- A step made just before closing still counts.
  levels.sendDelayed(true)
  levels.clearAll()
  renderPending = false
  focusListSearch = false
  focusBrowseSearch = false
  selectedItemIndex = nil
  pendingSearchQuery = nil
  searchDebounceMs = 0
  pendingActions = {}
  colorPreviews = {}
  panel.setNeedsFrameTick(false)
  panel.setWantsSecondTicks(false)
  sendCommand({ action = "details_close" })
end

local function expirePendingActions()
  if next(pendingActions) == nil then return false end
  local now = noctalia.nowMs()
  local expired = false
  for entityId, entry in pairs(pendingActions) do
    if now - entry.since >= PENDING_TIMEOUT_MS then
      pendingActions[entityId] = nil
      expired = true
    end
  end
  return expired
end

function update()
  if not panelOpen then return end
  levels.refreshMovingCovers(entities)
  local hadLevels = levels.any()
  levels.reconcile(nil)
  if expirePendingActions() or (hadLevels and not levels.any()) then
    render()
  else
    syncPanelTicks()
  end
end

function onFrameTick(deltaMs)
  if not panelOpen then
    panel.setNeedsFrameTick(false)
    return
  end
  local dt = tonumber(deltaMs) or 16
  local shouldRender = renderPending

  if pendingSearchQuery ~= nil then
    searchDebounceMs -= dt
    if searchDebounceMs <= 0 then
      local q = pendingSearchQuery
      pendingSearchQuery = nil
      searchDebounceMs = 0
      sendCommand({ action = "search", query = q })
      shouldRender = true
    end
  end

  levels.sendDelayed(false)

  if expirePendingActions() then
    shouldRender = true
  end

  if hasPendingActions() and animationsEnabled() then
    busyElapsedMs += dt
    if busyElapsedMs >= BUSY_INTERVAL_MS then
      busyElapsedMs = busyElapsedMs % BUSY_INTERVAL_MS
      busyFrame = busyFrame % #BUSY_GLYPHS + 1
      shouldRender = true
    end
  end

  if panelAnimationActive() then
    animationElapsedMs += dt
    if animationElapsedMs >= ANIMATION_STEP_MS then
      local steps = math.floor(animationElapsedMs / ANIMATION_STEP_MS)
      animationElapsedMs = animationElapsedMs % ANIMATION_STEP_MS
      animationAngle = (animationAngle + steps * ANIMATION_STEP_DEG) % 360
      shouldRender = true
    end
  end

  if shouldRender then
    render()
  else
    syncPanelTicks()
  end
end

function onOpenDashboard()
  sendCommand({ action = "open_dashboard" })
end

function onOpenEntityInHomeAssistant()
  sendCommand({ action = "open_entity", entity_id = detailsEntityId or details.entity_id })
end

function onAddDetailsEntity()
  local entityId = detailsEntityId or details.entity_id
  if entityId then sendCommand({ action = "add", entity_id = entityId }) end
end

function onSettings()
  noctalia.openSettings()
end

function onToggleEditMode()
  toggleEditMode()
end

function onOpenBrowser()
  view = "browse"
  searchText = ""
  focusListSearch = false
  focusBrowseSearch = false
  domainFilter = "all"
  areaFilter = "all"
  browseErrorMessage = ""
  if #areas == 0 then sendCommand({ action = "list_areas" }) end
  fetchBrowsePage(true)
end

function onBack()
  if view == "details" and #detailsHistory > 0 then
    openDetails(table.remove(detailsHistory), "back")
    return
  end
  onBackToList()
end

function onBackToList()
  if view == "details" then sendCommand({ action = "details_close" }) end
  detailsHistory = {}
  colorPreviews = {}
  local previousEntityId = detailsEntityId
  view = "list"
  detailsLoading = false
  detailsEntityId = nil
  historyHover = nil
  browseRows = {}
  selectedItemIndex = nil
  if previousEntityId ~= nil then
    for idx, item in ipairs(visibleItems) do
      if item.type == "entity" and item.entityId == previousEntityId then
        selectedItemIndex = idx
        break
      end
    end
  end
  if selectedItemIndex ~= nil then
    focusListSearch = false
  else
    local showSearch = noctalia.getConfig("panel_show_search") == true
    if showSearch then
      focusListSearch = true
      listSearchFocusRevision += 1
    else
      selectedItemIndex = #visibleItems > 0 and 1 or nil
      focusListSearch = false
    end
  end
  requestRender()
end

function onSearchChange(value)
  local query, rekey = updateSearchQuery(searchText, normalizeSearchInput(value))
  searchText = query
  if rekey then browseSearchFocusRevision += 1 end
  focusBrowseSearch = rekey
  requestRender()
end

function onEntitySearchChange(value)
  local query, rekey = updateSearchQuery(listSearchText, normalizeSearchInput(value))
  listSearchText = query
  if rekey then listSearchFocusRevision += 1 end
  liveSearchEntities = {}
  liveSearchResults = nil
  selectedItemIndex = nil
  focusListSearch = rekey
  if shared.trim(listSearchText) == "" then
    pendingSearchQuery = nil
    searchDebounceMs = 0
    sendCommand({ action = "search", query = "" })
  else
    pendingSearchQuery = widgets.search.liveQuery(listSearchText)
    searchDebounceMs = SEARCH_DEBOUNCE_MS
  end
  requestRender()
end

function onSearchDomainClick()
  local _, remainder = splitSearchDomain(searchText)
  searchText = remainder or ""
  browseSearchFocusRevision += 1
  focusBrowseSearch = true
  requestRender()
end

function onEntitySearchClear()
  widgets.search.reset()
  selectedItemIndex = nil
  listSearchFocusRevision += 1
  onEntitySearchChange("")
  focusListSearch = true
end

function onEntitySearchDomainClick()
  local _, remainder = splitSearchDomain(listSearchText)
  listSearchText = remainder or ""
  listSearchFocusRevision += 1
  focusListSearch = true
  liveSearchEntities = {}
  liveSearchResults = nil
  if shared.trim(listSearchText) == "" then
    pendingSearchQuery = nil
    searchDebounceMs = 0
    sendCommand({ action = "search", query = "" })
  else
    pendingSearchQuery = widgets.search.liveQuery(listSearchText)
    searchDebounceMs = SEARCH_DEBOUNCE_MS
  end
  requestRender()
end

function onEntitySearchSubmit(_value)
  if pendingSearchQuery ~= nil then
    local q = pendingSearchQuery
    pendingSearchQuery = nil
    searchDebounceMs = 0
    sendCommand({ action = "search", query = q })
  end
  -- Enter may come before the last keystroke was drawn: without this it would
  -- run the results of the text before it.
  if renderPending then render() end
  handleSelectOrOpen()
end

function onKey(chord, pressed)
  if pressed ~= true then return end
  local k = string.lower(chord)
  if k == "ctrl+k" then
    if view == "list" then
      focusListSearch = true
      listSearchFocusRevision += 1
    elseif view == "browse" then
      focusBrowseSearch = true
      browseSearchFocusRevision += 1
    else
      return
    end
    requestRender()
    return
  end

  if view ~= "list" or editMode then return end

  if k == "down" or k == "up" then
    if #visibleItems == 0 then return end
    if selectedItemIndex == nil then
      if k == "down" then
        selectedItemIndex = 1
      else
        selectedItemIndex = #visibleItems
      end
    else
      if k == "down" then
        if selectedItemIndex >= #visibleItems then
          selectedItemIndex = nil
          focusListSearch = true
          listSearchFocusRevision += 1
        else
          selectedItemIndex += 1
        end
      else
        if selectedItemIndex <= 1 then
          selectedItemIndex = nil
          focusListSearch = true
          listSearchFocusRevision += 1
        else
          selectedItemIndex = selectedItemIndex - 1
        end
      end
    end
    if selectedItemIndex ~= nil then
      focusListSearch = false
    end
    requestRender()
    return
  end

  if k == "enter" or k == "return" or k == "kp_enter" then
    handleSelectOrOpen()
    return
  end
end
