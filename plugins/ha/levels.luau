--!nonstrict

-- Optimistic numeric values (brightness, blind position, target temperature)
-- by key. `drag` is the value under the pointer; `value` is what was asked
-- for and stays on screen until Home Assistant reports it or the timeout
-- fires. `sendAt` delays the command so quick repeated steps become one call.

local shared = require("./shared.luau")
local widgets = require("./widgets.luau")

local M = {}

local TIMEOUT_MS = 5000
local STEP_DELAY_MS = 500
-- The slider reports a wheel step or arrow key as a change that ends at once,
-- while a press on the same spot takes longer to be released.
local INSTANT_CHANGE_MS = 15
local TAP_MS = 500
local INSTANT_CHANGE_MAX = widgets.LEVEL_STEP * 2

local levels = {}
local sendCommand = function(_command) end
local changed = function() end

-- send(command) passes a command to the service, onChange() schedules a render.
function M.setup(send, onChange)
  sendCommand = send
  changed = onChange
end

function M.any()
  return next(levels) ~= nil
end

function M.has(key)
  return levels[key] ~= nil
end

function M.clear(key)
  levels[key] = nil
end

function M.clearAll()
  levels = {}
end

function M.hasDelayed()
  for _, level in pairs(levels) do
    if level.sendAt ~= nil then return true end
  end
  return false
end

local function sendLevel(level)
  level.sendAt = nil
  level.since = noctalia.nowMs()
  sendCommand(level.command)
end

function M.sendDelayed(force)
  local now = noctalia.nowMs()
  for _, level in pairs(levels) do
    if level.sendAt ~= nil and (force or now >= level.sendAt) then sendLevel(level) end
  end
end

-- Drops values that Home Assistant confirmed or that timed out. Without rows
-- it only expires old ones.
function M.reconcile(rows)
  if next(levels) == nil then return end
  local now = noctalia.nowMs()
  local byId = {}
  for _, row in ipairs(rows or {}) do byId[row.entity_id] = row end
  for key, level in pairs(levels) do
    if level.value ~= nil and level.drag == nil and level.sendAt == nil then
      local row = byId[level.entityId]
      local actual = row and tonumber(level.read(row))
      if now - level.since >= TIMEOUT_MS or (actual ~= nil and math.abs(actual - level.value) <= level.tolerance) then
        levels[key] = nil
      end
    end
  end
end

function M.value(key, actual)
  local level = levels[key]
  if level == nil then return actual end
  if level.drag ~= nil and not level.maybeTap then return level.drag end
  if level.value ~= nil then return level.value end
  return actual
end

-- spec: entityId, value, command, read(row), tolerance
local function hold(key, spec, delayMs)
  spec.since = noctalia.nowMs()
  levels[key] = spec
  if delayMs > 0 then
    spec.sendAt = spec.since + delayMs
  else
    sendLevel(spec)
  end
  changed()
end

-- What each slider was last given. The host reports a value that a render sets
-- through onChange too, and when renders lag behind quick wheel steps such an
-- echo would look like a drag that never ends. So the value stays as it is
-- while a level exists, and the host leaves the slider to the pointer. `at` is
-- where the slider itself stands.
local sliders = {}
local ECHO_MS = 300

local function sliderValue(entityId, rounded)
  local slider = sliders[entityId]
  if slider == nil then
    slider = { value = rounded, at = rounded, nudge = 0, setAt = 0 }
    sliders[entityId] = slider
  elseif levels[entityId] == nil then
    if slider.value ~= rounded then
      slider.previous = slider.value
      slider.setAt = noctalia.nowMs()
      slider.value = rounded
      slider.at = rounded
    end
    -- The host only applies a changed value, so an unchanged one needs a nudge
    -- (smaller than a step) to bring a moved slider back.
    if slider.touched then
      slider.touched = false
      slider.at = rounded
      slider.nudge = 0.001 - slider.nudge
    end
  end
  return slider
end

-- Value and handlers for a widget's upright slider. opts: command(value),
-- read(row) and `instant`, which says whether wheel steps and arrow keys
-- count: they dim a lamp, but must not move a blind when someone only wanted
-- to scroll.
-- A widget can set `tapBelow` and `onTap` on the result: a short press that
-- starts below that value and does not move is then a tap (on the icon drawn
-- there), while a drag may still start at the same place. With `tapAnywhere`
-- every press that does not move is a tap, however long it takes.
function M.slider(entityId, shown, opts)
  local rounded = widgets.roundLevel(shown)
  local slider = sliderValue(entityId, rounded)
  local handle
  local function release(level)
    level.drag = nil
    level.maybeTap = nil
    if level.value == nil then levels[entityId] = nil end
    changed()
  end
  handle = {
    value = slider.value + slider.nudge,
    onChange = function(nextValue)
      local value = widgets.roundLevel(nextValue)
      local level = levels[entityId]
      if level == nil then
        if value == slider.value then return end
        if value == slider.previous and noctalia.nowMs() - slider.setAt < ECHO_MS then return end
        level = {}
        levels[entityId] = level
      end
      slider.touched = true
      if level.drag == nil then
        level.dragSince = noctalia.nowMs()
        level.dragFrom = slider.at
        level.pressedAt = value
        level.maybeTap = handle.tapAnywhere or (handle.tapBelow ~= nil and value <= handle.tapBelow)
      elseif math.abs(value - level.pressedAt) > widgets.LEVEL_STEP then
        level.maybeTap = false
      end
      slider.at = value
      level.drag = value
      changed()
    end,
    onDragEnd = function()
      local level = levels[entityId]
      if level == nil or level.drag == nil then
        -- Pressed exactly where the slider already stood. (The host does not
        -- report wheel steps past either end, so this is no wheel.)
        if handle.tapAnywhere or (handle.tapBelow ~= nil and slider.at > 0 and slider.at <= handle.tapBelow) then handle.onTap() end
        return
      end
      local value = level.drag
      local instant = noctalia.nowMs() - level.dragSince < INSTANT_CHANGE_MS
        and math.abs(value - level.dragFrom) <= INSTANT_CHANGE_MAX
      if instant and not opts.instant then
        release(level)
        return
      end
      if level.maybeTap and not instant and (handle.tapAnywhere or noctalia.nowMs() - level.dragSince < TAP_MS) then
        release(level)
        handle.onTap()
        return
      end
      hold(entityId, {
        entityId = entityId,
        value = value,
        command = opts.command(value),
        read = opts.read,
        tolerance = 3,
      }, instant and STEP_DELAY_MS or 0)
    end,
  }
  return handle
end

function M.climateTarget(entity)
  return M.value(entity.entity_id .. ":temperature", tonumber(entity.temperature))
end

function M.stepClimate(entity, direction)
  local target = M.climateTarget(entity)
  if target == nil then return end
  local step = tonumber(entity.target_temp_step) or 0.5
  if step <= 0 then step = 0.5 end
  target = math.floor(target / step + direction + 0.5) * step
  target = math.max(tonumber(entity.min_temp) or 7, math.min(tonumber(entity.max_temp) or 35, target))
  hold(entity.entity_id .. ":temperature", {
    entityId = entity.entity_id,
    value = target,
    command = { action = "set_temperature", entity_id = entity.entity_id, value = target },
    read = function(row) return row.temperature end,
    tolerance = 0.05,
  }, STEP_DELAY_MS)
end

-- Position of moving covers is polled faster than the normal status interval.
local COVER_REFRESH_MS = 2000
local lastCoverRefreshAt = 0
local coverSource = nil
local coverMoving = false

-- Memoized per entities table identity.
function M.coverIsMoving(entities)
  if coverSource ~= entities then
    coverSource = entities
    coverMoving = false
    for _, entity in ipairs(entities) do
      if (entity.state == "opening" or entity.state == "closing") and entity.entity_id:find("cover.", 1, true) == 1 then
        coverMoving = true
        break
      end
    end
  end
  return coverMoving
end

function M.refreshMovingCovers(entities)
  if not M.coverIsMoving(entities) then return end
  local now = noctalia.nowMs()
  if now - lastCoverRefreshAt < COVER_REFRESH_MS then return end
  lastCoverRefreshAt = now
  sendCommand({ action = "refresh" })
end

-- Home Assistant clears the brightness of a light that is off, and restores
-- it when the light turns on.
local lastBrightness = {}

function M.rememberBrightness(entityId, percent)
  if percent > 0 then lastBrightness[entityId] = percent end
end

function M.rememberedBrightness(entityId)
  return lastBrightness[entityId] or 100
end

local function brightnessPercent(row)
  return shared.isOn(row.state) and row.brightness and math.floor(row.brightness / 255 * 100 + 0.5) or 0
end

-- The visual widget of a light, thermostat or window covering, with everything
-- it needs to act. env: key, selected, pending (the running action, or nil),
-- busyGlyph, beginPending(opts), send(command), openDetails, openMenu
function M.widget(entity, width, env)
  local entityId = entity.entity_id
  local domain = shared.domainOf(entityId)
  local pending = env.pending
  local on = shared.isOn(entity.state)
  if pending and pending.checked ~= nil then on = pending.checked end
  local ctx = {
    key = env.key,
    selected = env.selected,
    on = on,
    busyGlyph = env.busyGlyph,
    openDetails = env.openDetails,
    openMenu = env.openMenu,
    toggle = function()
      env.beginPending({ checked = not on, action = "toggle" })
      env.send({ action = "toggle", entity_id = entityId })
    end,
  }
  if domain == "light" then
    local actual = brightnessPercent(entity)
    M.rememberBrightness(entityId, actual)
    -- Turning on restores the previous brightness; show that until HA answers.
    if pending and pending.checked == true and actual == 0 then actual = M.rememberedBrightness(entityId) end
    ctx.level = M.value(entityId, actual)
    if M.has(entityId) then ctx.on = ctx.level > 0 end
    ctx.slider = M.slider(entityId, ctx.level, {
      instant = true,
      command = function(value) return { action = "set_brightness", entity_id = entityId, value = (value / 100) * 255 } end,
      read = brightnessPercent,
    })
    return widgets.light(entity, width, ctx)
  elseif domain == "climate" then
    ctx.target = M.climateTarget(entity)
    ctx.step = function(direction) M.stepClimate(entity, direction) end
    return widgets.climate(entity, width, ctx)
  end
  ctx.position = M.value(entityId, tonumber(entity.position))
  ctx.slider = M.slider(entityId, ctx.position, {
    instant = false,
    command = function(value) return { action = "set_cover_position", entity_id = entityId, value = value } end,
    read = function(row) return row.position end,
  })
  ctx.command = function(command)
    M.clear(entityId)
    env.beginPending({ action = "cover:" .. command })
    env.send({ action = "cover", entity_id = entityId, command = command })
  end
  return widgets.cover(entity, width, ctx)
end

return M
