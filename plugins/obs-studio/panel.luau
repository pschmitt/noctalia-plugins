--!nonstrict

local SNAPSHOT = "obs.snapshot"
local COMMAND = "obs.command"
local PANEL_OPEN_KEY = "obs.panel_open"

local snap = noctalia.state.get(SNAPSHOT) or {
  connected = false,
  currentScene = "",
  scenes = {},
  recording = false,
  streaming = false,
  virtualcam = false,
  micMuted = nil,
  error = "",
  customButtons = {},
  previewPath = "",
}

-- Panel state updates keep arriving from the service while the popup is
-- closed; building a whole UI tree for a panel nobody can see is wasted work,
-- so render() only runs between onOpen and onClose.
local panelIsOpen = false

local reqId = 0
local render

-- Toggles answer optimistically: a clicked button flips at once and pulses
-- until the service's snapshot confirms the new state (or PENDING_TIMEOUT_MS
-- passes, which also covers a command OBS rejected). Frame ticks are throttled
-- to FRAME_STEP_MS so the panel never re-renders at 60-144 Hz.
local PENDING_TIMEOUT_MS = 3000
local LAUNCH_TIMEOUT_MS = 15000
local PULSE_PERIOD_MS = 900
local FRAME_STEP_MS = 50
local SPIN_DEG_STEP = 30

local pendingToggles = {}
local startingObsSince = nil
local pulseMs = 0
local frameAccumMs = 0
local busyRotation = 0

local function nowMs()
  return noctalia.nowMs()
end

local function animationsOn()
  return noctalia.getConfig("animations_enabled") ~= false
end

local function hasPending()
  return next(pendingToggles) ~= nil or startingObsSince ~= nil
end

local function busyGlyph()
  if animationsOn() then
    return ui.glyph({ name = "loader-2", rotation = busyRotation })
  end
  return "hourglass"
end

local function syncTickers()
  local busy = panelIsOpen and hasPending()
  local animated = animationsOn()
  panel.setNeedsFrameTick(busy and animated)
  panel.setWantsSecondTicks(busy and not animated)
end

local function expirePending(now)
  local changed = false
  for field, pending in pairs(pendingToggles) do
    if now - pending.since >= PENDING_TIMEOUT_MS then
      pendingToggles[field] = nil
      changed = true
    end
  end
  if startingObsSince ~= nil and now - startingObsSince >= LAUNCH_TIMEOUT_MS then
    startingObsSince = nil
    changed = true
  end
  return changed
end

local function dispatch(payload)
  reqId += 1
  payload.requestId = tostring(nowMs()) .. "-" .. tostring(reqId)
  noctalia.state.set(COMMAND, payload)
end

local function header()
  local statusText = snap.connected
    and noctalia.tr("panel.connected")
    or (snap.error ~= "" and snap.error or noctalia.tr("tooltip.disconnected"))
  local statusColor = snap.connected and "primary" or "error"

  local left = ui.row({ align = "center", gap = 8 }, {
    ui.image({ path = "assets/obs-studio-icon.png", width = 32, height = 32, fit = "contain" }),
    ui.column({ gap = 1 }, {
      ui.label({ text = noctalia.tr("panel.title"), fontSize = 15, fontWeight = "bold" }),
      ui.row({ align = "center", gap = 5 }, {
        ui.box({ width = 8, height = 8, radius = 4, fill = statusColor }),
        ui.label({ text = statusText, fontSize = 11, color = statusColor, maxLines = 1 }),
      }),
    }),
  })

  local right = ui.row({ align = "center", gap = 2 }, {
    ui.button({
      glyph = "refresh",
      variant = "ghost",
      controlSize = "sm",
      tooltip = noctalia.tr("panel.refresh"),
      onClick = function() dispatch({ action = "refresh" }) end,
    }),
    ui.button({
      glyph = "settings",
      variant = "ghost",
      controlSize = "sm",
      tooltip = noctalia.tr("panel.settings"),
      onClick = function() noctalia.openSettings() end,
    }),
  })

  return ui.row({ align = "center", justify = "space_between" }, { left, right })
end

local function sceneNames()
  local names = {}
  for _, scene in snap.scenes do
    table.insert(names, scene.name)
  end
  return names
end

local function currentSceneIndex()
  for i, scene in snap.scenes do
    if scene.name == snap.currentScene then return i - 1 end
  end
  return 0
end

local function sceneSelect()
  if #snap.scenes == 0 then
    return ui.label({
      text = noctalia.tr("panel.no_scenes"),
      fontSize = 12,
      color = "on_surface_variant",
    })
  end
  local scenes = snap.scenes
  return ui.select({
    key = "obs_scene",
    options = sceneNames(),
    selectedIndex = currentSceneIndex(),
    flexGrow = 1,
    onChange = function(index)
      local scene = scenes[(tonumber(index) or 0) + 1]
      if scene then dispatch({ action = "switch_scene", scene = scene.name }) end
    end,
  })
end

local function quickActionButton(spec)
  local pending = pendingToggles[spec.field]
  local active = spec.active
  if pending ~= nil then
    active = not pending.from
  end
  local button = ui.button({
    key = spec.key,
    glyph = spec.glyph,
    variant = active and "primary" or "ghost",
    tooltip = spec.tooltip,
    controlSize = "sm",
    onClick = function()
      if spec.field ~= nil then
        pendingToggles[spec.field] = { from = spec.active == true, since = nowMs() }
        render()
      end
      spec.onClick()
    end,
  })
  if pending == nil or not animationsOn() then
    return button
  end
  -- Pulse between 45% and 100% so the wait reads as "working", not "off".
  local phase = (pulseMs % PULSE_PERIOD_MS) / PULSE_PERIOD_MS
  local opacity = 0.725 + 0.275 * math.cos(phase * 2 * math.pi)
  return ui.row({ key = spec.key .. "-pulse", opacity = opacity }, { button })
end

local function actionsRow()
  local children = {}

  if noctalia.getConfig("panel_show_scene_list") ~= false then
    table.insert(children, sceneSelect())
  end

  if noctalia.getConfig("panel_show_record_button") ~= false then
    table.insert(children, quickActionButton({
      key = "obs-action-record",
      field = "recording",
      glyph = "player-record",
      active = snap.recording,
      tooltip = noctalia.tr("panel.record"),
      onClick = function() dispatch({ action = "toggle_record" }) end,
    }))
  end

  if noctalia.getConfig("panel_show_stream_button") ~= false then
    table.insert(children, quickActionButton({
      key = "obs-action-stream",
      field = "streaming",
      glyph = "broadcast",
      active = snap.streaming,
      tooltip = noctalia.tr("panel.stream"),
      onClick = function() dispatch({ action = "toggle_stream" }) end,
    }))
  end

  if noctalia.getConfig("panel_show_virtualcam_button") ~= false then
    table.insert(children, quickActionButton({
      key = "obs-action-virtualcam",
      field = "virtualcam",
      glyph = "camera",
      active = snap.virtualcam,
      tooltip = noctalia.tr("panel.virtualcam"),
      onClick = function() dispatch({ action = "toggle_virtualcam" }) end,
    }))
  end

  if noctalia.getConfig("panel_show_mute_button") ~= false then
    table.insert(children, quickActionButton({
      key = "obs-action-mute",
      field = "micMuted",
      glyph = snap.micMuted and "microphone-off" or "microphone",
      active = snap.micMuted == true,
      tooltip = noctalia.tr("panel.mic"),
      onClick = function() dispatch({ action = "toggle_mute" }) end,
    }))
  end

  if #children == 0 then return nil end
  return ui.row({ key = "obs-actions-row", gap = 8, align = "center" }, children)
end

local function customButtonAction(button)
  if button.filter_source and button.filter_name then
    return function()
      dispatch({
        action = "run_filter",
        source = button.filter_source,
        name = button.filter_name,
        filter_action = button.filter_action,
      })
    end
  end
  if button.obs_cli then
    return function() dispatch({ action = "run_obs_cli", args = button.obs_cli }) end
  end
  if button.command then
    return function() dispatch({ action = "run_command", args = button.command }) end
  end
  return function() end
end

-- Plain ui.button uses theme variants; for buttons with explicit custom bg/fg
-- colors, render a clickable ui.row with glyph + label tinted with button.fg
-- so we never pass invalid props to ui.button.
local function customButtonWidget(button, index)
  local key = "obs-custom-button-" .. tostring(index)
  local label = button.label
  local active = button.active == true
  if not button.bg and not button.fg then
    return ui.button({
      key = key,
      text = label,
      glyph = button.icon,
      variant = active and "outline" or "ghost",
      selected = active,
      flexGrow = 1,
      onClick = customButtonAction(button),
    })
  end
  local fg = button.fg or "on_surface"
  local rowChildren = {
    ui.glyph({ name = button.icon, size = 15, color = fg }),
    ui.label({ text = label, fontSize = 12, fontWeight = "medium", color = fg, maxLines = 1 }),
  }
  if active then
    table.insert(rowChildren, ui.box({ width = 6, height = 6, radius = 3, fill = "primary" }))
  end
  return ui.row({
    key = key,
    flexGrow = 1,
    height = 36,
    paddingH = 10,
    gap = 6,
    radius = 8,
    align = "center",
    justify = "center",
    fill = button.bg or "surface_container",
    border = active and "primary" or nil,
    borderWidth = active and 2 or nil,
    onClick = customButtonAction(button),
  }, rowChildren)
end

local function customButtons()
  if #snap.customButtons == 0 then return nil end
  local columns = math.max(1, math.min(4, tonumber(noctalia.getConfig("custom_buttons_columns")) or 2))
  local rows = {}
  local currentRow = {}
  local index = 0
  for _, button in snap.customButtons do
    index += 1
    table.insert(currentRow, customButtonWidget(button, index))
    if #currentRow >= columns then
      table.insert(rows, ui.row({ key = "obs-custom-row-" .. tostring(#rows), gap = 8 }, currentRow))
      currentRow = {}
    end
  end
  if #currentRow > 0 then
    table.insert(rows, ui.row({ key = "obs-custom-row-" .. tostring(#rows), gap = 8 }, currentRow))
  end
  return ui.column({ key = "obs-custom-buttons-grid", gap = 8 }, rows)
end

local function notRunningPrompt()
  local starting = startingObsSince ~= nil
  return ui.column({ key = "obs-not-running", gap = 8, align = "center", padding = 16 }, {
    ui.glyph({ name = "video-off", size = 28, color = "on_surface_variant" }),
    ui.button({
      key = "obs-start-button",
      text = starting and noctalia.tr("panel.starting_obs") or noctalia.tr("panel.start_obs"),
      glyph = starting and busyGlyph() or "player-play",
      variant = "primary",
      enabled = not starting,
      onClick = function()
        if startingObsSince ~= nil then return end
        startingObsSince = nowMs()
        frameAccumMs = 0
        dispatch({ action = "obs_cmd" })
        render()
      end,
    }),
  })
end

local function screenshotPreview()
  if noctalia.getConfig("panel_show_screenshot") == false then return nil end
  local path = snap.previewPath
  if not path or path == "" then return nil end
  return ui.row({
    key = "obs-screenshot-container",
    align = "center",
    justify = "center",
  }, {
    ui.image({
      key = "obs-screenshot-img",
      path = path,
      width = 320,
      height = 180,
      radius = 8,
      fit = "contain",
      tooltip = noctalia.tr("panel.screenshot_tooltip"),
      onClick = function() dispatch({ action = "screenshot" }) end,
    }),
  })
end

local function render_()
  if not panelIsOpen then return end
  syncTickers()
  local body = {}

  if snap.connected then
    local actions = actionsRow()
    if actions then
      table.insert(body, actions)
    end
    local preview = screenshotPreview()
    if preview then
      table.insert(body, ui.separator({}))
      table.insert(body, preview)
    end
  else
    table.insert(body, notRunningPrompt())
  end

  if snap.connected and noctalia.getConfig("panel_show_custom_buttons") ~= false then
    local buttons = customButtons()
    if buttons then
      table.insert(body, ui.separator({}))
      table.insert(body, ui.row({ gap = 6, align = "center" }, {
        ui.glyph({ name = "bolt", size = 14, color = "on_surface_variant" }),
        ui.label({
          text = noctalia.tr("panel.custom_buttons"),
          fontSize = 12,
          fontWeight = "bold",
          color = "on_surface_variant",
        }),
      }))
      table.insert(body, buttons)
    end
  end

  local children = {
    header(),
    ui.separator({}),
    ui.scroll({ flexGrow = 1, gap = 10 }, body),
  }

  panel.render(ui.column({ gap = 10, padding = 10, align = "stretch", flexGrow = 1 }, children))
end
render = render_

function onOpen(_context)
  panelIsOpen = true
  snap = noctalia.state.get(SNAPSHOT) or snap
  noctalia.state.set(PANEL_OPEN_KEY, true)
  dispatch({ action = "refresh" })
  render()
end

function onClose()
  panelIsOpen = false
  pendingToggles = {}
  startingObsSince = nil
  panel.setNeedsFrameTick(false)
  panel.setWantsSecondTicks(false)
  noctalia.state.set(PANEL_OPEN_KEY, false)
end

function onExit()
  panelIsOpen = false
  noctalia.state.set(PANEL_OPEN_KEY, false)
end

function onConfigChanged()
  render()
end

function update()
  if not panelIsOpen or not hasPending() then
    panel.setWantsSecondTicks(false)
    return
  end
  if expirePending(nowMs()) then
    render()
  end
end

function onFrameTick(deltaMs)
  if not panelIsOpen or not hasPending() or not animationsOn() then
    syncTickers()
    return
  end
  local expired = expirePending(nowMs())
  if not hasPending() then
    render()
    return
  end
  local dt = tonumber(deltaMs) or 16
  pulseMs += dt
  frameAccumMs += dt
  if frameAccumMs >= FRAME_STEP_MS or expired then
    frameAccumMs = frameAccumMs % FRAME_STEP_MS
    if startingObsSince ~= nil then
      busyRotation = (busyRotation + SPIN_DEG_STEP) % 360
    end
    render()
  end
end

noctalia.state.watch(SNAPSHOT, function(value)
  if type(value) == "table" then
    for field, pending in pairs(pendingToggles) do
      if (value[field] == true) ~= pending.from then
        pendingToggles[field] = nil
      end
    end
    if value.connected == true then
      startingObsSince = nil
    end
    snap = value
    render()
  end
end)
