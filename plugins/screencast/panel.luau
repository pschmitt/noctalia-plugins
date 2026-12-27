--!nonstrict
-- Screencast details panel — opened by clicking the active bar widget.
--
-- The service owns the PipeWire inspection and stop operation. The panel only
-- sends a small command through shared state, keeping the UI reusable and the
-- privileged-ish graph operation in one place.

local PANEL_PADDING = 14
local STOP_TIMEOUT_MS = 6000
local SPIN_STEP_MS = 50
local SPIN_DEG_STEP = 30

local state = noctalia.state.get("screencast_status") or { active = false, apps = {} }
local action = nil
local isOpen = false
local commandNonce = 0
local stoppingSince = nil
local busyRotation = 0
local busyElapsedMs = 0

local render

local function animationsEnabled()
  return noctalia.getConfig("animations_enabled") ~= false
end

local function isStopping()
  return action ~= nil and action.action == "stop" and action.success == nil
end

local function busyGlyph()
  if animationsEnabled() then
    return ui.glyph({ name = "loader-2", rotation = busyRotation })
  end
  return "hourglass"
end

local function syncTickers()
  local stopping = isOpen and isStopping()
  local animated = animationsEnabled()
  panel.setNeedsFrameTick(stopping and animated)
  panel.setWantsSecondTicks(stopping and not animated)
end

local function checkStopTimeout()
  if isStopping() and stoppingSince ~= nil and (noctalia.nowMs() - stoppingSince) >= STOP_TIMEOUT_MS then
    stoppingSince = nil
    action = { action = "stop", success = false, message = "Timed out waiting to stop screen sharing" }
    return true
  end
  return false
end

local function sendCommand(name)
  commandNonce += 1
  noctalia.state.set("screencast_cmd", { n = noctalia.nowMs() + commandNonce, action = name })
end

local function header()
  return ui.row({ gap = 8, align = "center", justify = "space_between" }, {
    ui.row({ gap = 8, align = "center", flexGrow = 1 }, {
      ui.box({ width = 10, height = 10, radius = 5, fill = state.active and "error" or "on_surface_variant" }),
      ui.label({
        text = state.active and "Screen sharing is active" or "No active screen share",
        fontSize = 14,
        fontWeight = "bold",
        color = state.active and "error" or "on_surface_variant",
        maxLines = 1,
      }),
    }),
    ui.button({
      glyph = "settings",
      variant = "ghost",
      controlSize = "sm",
      tooltip = "Plugin settings",
      onClick = function() noctalia.openSettings() end,
    }),
  })
end

local CLIENT_ICONS = {
  { match = "firefox", glyph = "brand-firefox" },
  { match = "librewolf", glyph = "brand-firefox" },
  { match = "chromium", glyph = "brand-chrome" },
  { match = "chrome", glyph = "brand-chrome" },
  { match = "discord", glyph = "brand-discord" },
  { match = "slack", glyph = "brand-slack" },
  { match = "zoom", glyph = "brand-zoom" },
  { match = "teams", glyph = "brand-teams" },
  { match = "telegram", glyph = "brand-telegram" },
  { match = "whatsapp", glyph = "brand-whatsapp" },
  { match = "skype", glyph = "brand-skype" },
  { match = "spotify", glyph = "brand-spotify" },
  { match = "steam", glyph = "brand-steam" },
  { match = "vlc", glyph = "brand-vlc" },
  { match = "code", glyph = "brand-vscode" },
  { match = "obs", glyph = "video" },
}

local function clientIcon(name)
  local lower = name:lower()
  for _, entry in ipairs(CLIENT_ICONS) do
    if lower:find(entry.match, 1, true) then
      return entry.glyph
    end
  end
  return "app-window"
end

-- Best-effort window focus on Hyprland: tries pid first, falling back to a
-- class/title substring match. No-op on other compositors.
local function focusApp(app)
  if noctalia.compositor.name() ~= "hyprland" then
    return
  end
  noctalia.runAsync({ "hyprctl", "-j", "clients" }, function(result)
    if result.exitCode ~= 0 then
      noctalia.log("screencast: hyprctl clients failed: " .. noctalia.string.trim(result.stderr or "unknown error"))
      return
    end
    local ok, clients = pcall(noctalia.json.decode, result.stdout or "")
    if not ok or type(clients) ~= "table" then
      return
    end

    local function focus(client)
      noctalia.runAsync({ "hyprctl", "dispatch", "focuswindow", "address:" .. tostring(client.address) })
    end

    local pid = tonumber(app.pid)
    if pid then
      for _, client in ipairs(clients) do
        if tonumber(client.pid) == pid then
          focus(client)
          return
        end
      end
    end

    local needle = (app.name or ""):lower()
    if needle == "" then
      return
    end
    for _, client in ipairs(clients) do
      local class = tostring(client.class or client.initialClass or ""):lower()
      local title = tostring(client.title or client.initialTitle or ""):lower()
      if class:find(needle, 1, true) or title:find(needle, 1, true) then
        focus(client)
        return
      end
    end
  end, 3000)
end

local function appList()
  local apps = state.apps or {}
  local rows = {}
  if #apps == 0 then
    table.insert(rows, ui.label({
      text = "No PipeWire clients reported",
      fontSize = 12,
      color = "on_surface_variant",
    }))
  else
    for _, app in ipairs(apps) do
      table.insert(rows, ui.row({
        gap = 8,
        align = "center",
        padding = 5,
        onClick = function() focusApp(app) end,
      }, {
        ui.glyph({ name = clientIcon(app.name), size = 14, color = "on_surface_variant" }),
        ui.label({ text = app.name, fontSize = 13, maxLines = 1, flexGrow = 1 }),
        ui.label({
          text = app.pid and ("PID " .. app.pid) or "",
          fontSize = 10,
          color = "on_surface_variant",
          maxLines = 1,
          visible = app.pid ~= nil,
        }),
      }))
    end
  end
  return ui.column({ gap = 2 }, rows)
end

render = function()
  if not isOpen then
    return
  end

  local stopping = isStopping()
  syncTickers()
  local message = action and action.message or ""
  panel.render(ui.column({
    gap = 10,
    padding = PANEL_PADDING,
    flexGrow = 1,
  }, {
    header(),
    ui.separator({}),
    ui.label({ text = "Sharing clients", fontSize = 13, fontWeight = "bold" }),
    appList(),
    ui.label({
      text = message,
      fontSize = 11,
      color = action and action.success == false and "error" or "on_surface_variant",
      visible = message ~= "",
      maxLines = 2,
    }),
    ui.button({
      glyph = stopping and busyGlyph() or "player-stop",
      text = stopping and "Stopping…" or "Stop sharing",
      variant = "destructive",
      enabled = state.active and not stopping,
      height = 44,
      onClick = "onStop",
    }),
  }))
end

noctalia.state.watch("screencast_status", function(value)
  if type(value) == "table" then
    state = value
    if not state.active and isStopping() then
      stoppingSince = nil
      action = { action = "stop", success = true, message = "Screen sharing stopped" }
    end
    render()
  end
end)

noctalia.state.watch("screencast_action", function(value)
  if type(value) == "table" then
    stoppingSince = nil
    action = value
    render()
  end
end)

function onOpen(_context)
  isOpen = true
  state = noctalia.state.get("screencast_status") or state
  action = nil
  stoppingSince = nil
  render()
end

function onClose()
  isOpen = false
  stoppingSince = nil
  panel.setNeedsFrameTick(false)
  panel.setWantsSecondTicks(false)
end

function onConfigChanged()
  render()
end

function update()
  if not isOpen or not isStopping() then
    panel.setWantsSecondTicks(false)
    return
  end
  if checkStopTimeout() then
    render()
  end
end

function onFrameTick(deltaMs)
  if not isOpen or not isStopping() or not animationsEnabled() then
    syncTickers()
    return
  end
  if checkStopTimeout() then
    render()
    return
  end
  busyElapsedMs += tonumber(deltaMs) or SPIN_STEP_MS
  if busyElapsedMs >= SPIN_STEP_MS then
    busyElapsedMs = busyElapsedMs % SPIN_STEP_MS
    busyRotation = (busyRotation + SPIN_DEG_STEP) % 360
    render()
  end
end

function onStop()
  if state.active and not isStopping() then
    stoppingSince = noctalia.nowMs()
    busyElapsedMs = 0
    action = { action = "stop", success = nil, message = "Stopping screen sharing…" }
    render()
    sendCommand("stop")
  end
end
