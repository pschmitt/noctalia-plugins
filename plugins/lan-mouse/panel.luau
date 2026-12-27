--!nonstrict
-- Lan Mouse details panel — opened by clicking the bar widget.
--
-- Read-only status plus one real action per peer (toggle its lan-mouse
-- connection via `lan-mouse cli activate`/`deactivate`), plus one action for
-- the local service as a whole (start/stop `lan-mouse.service`, with optional
-- command overrides) -- the service owns polling and command execution, the
-- panel renders state and dispatches commands with optimistic pending feedback.

local PANEL_PADDING = 14
local STATUS_KEY = "lan_mouse_status"
local COMMAND_KEY = "lan_mouse_cmd"
local ACTION_KEY = "lan_mouse_action"
local SERVICE_TIMEOUT_MS = 6000
local PEER_TIMEOUT_MS = 5000
local SPIN_STEP_MS = 50
local SPIN_DEG_STEP = 30

local state = noctalia.state.get(STATUS_KEY) or { away = false, peerName = nil, peers = {} }
local isOpen = false
local commandNonce = 0
local pendingService = nil -- { targetActive = bool, since = ms, n = nonce }
local pendingPeers = {} -- [peer.id] = { targetActive = bool, since = ms, n = nonce }
local busyRotation = 0
local busyElapsedMs = 0

local render
local controlService
local openGui

local function animationsEnabled()
  return noctalia.getConfig("animations_enabled") ~= false
end

local function anyBusy()
  return pendingService ~= nil or next(pendingPeers) ~= nil
end

local function sendCommand(payload)
  commandNonce += 1
  local nonce = noctalia.nowMs() + commandNonce
  payload.n = nonce
  noctalia.state.set(COMMAND_KEY, payload)
  return nonce
end

local function busyGlyph()
  if animationsEnabled() then
    return ui.glyph({ name = "loader-2", rotation = busyRotation })
  end
  return "hourglass"
end

local function expirePending(now)
  local changed = false
  if pendingService and now - pendingService.since >= SERVICE_TIMEOUT_MS then
    pendingService = nil
    changed = true
  end
  for id, entry in pairs(pendingPeers) do
    if now - entry.since >= PEER_TIMEOUT_MS then
      pendingPeers[id] = nil
      changed = true
    end
  end
  return changed
end

local function syncTickers()
  local busy = isOpen and anyBusy()
  local animated = animationsEnabled()
  panel.setNeedsFrameTick(busy and animated)
  panel.setWantsSecondTicks(busy and not animated)
end

local function statusLabel()
  if not state.serviceActive then
    return "Lan Mouse isn't running", "error"
  end
  if not state.controlKnown then
    return state.pendingPeer and ("Waiting for " .. state.pendingPeer .. "…") or "Input state unknown", "on_surface_variant"
  end
  if state.away then
    return "Sending input to " .. (state.peerName or "a peer"), "primary"
  end
  if state.incoming then
    return "Receiving from " .. (state.incomingFrom or "a peer"), "primary"
  end
  return "Input is local", "primary"
end

local function header()
  local text, color = statusLabel()
  local stopping = pendingService ~= nil and pendingService.targetActive == false
  local starting = pendingService ~= nil and pendingService.targetActive == true
  return ui.row({ gap = 8, align = "center" }, {
    ui.image({ path = "assets/lan-mouse.svg", width = 32, height = 32, fit = "contain" }),
    ui.column({ gap = 1, flexGrow = 1 }, {
      ui.label({ text = "Lan Mouse", fontSize = 15, fontWeight = "bold" }),
      ui.row({ align = "center", gap = 5 }, {
        ui.box({ width = 8, height = 8, radius = 4, fill = color }),
        ui.label({ text = text, fontSize = 11, color = color, maxLines = 1 }),
      }),
    }),
    state.serviceActive and ui.row({ gap = 2, align = "center" }, {
      ui.button({
        glyph = "external-link",
        variant = "ghost",
        tooltip = "Open Lan Mouse",
        onClick = openGui,
      }),
      ui.button({
        glyph = stopping and busyGlyph() or "power",
        variant = "ghost",
        tooltip = stopping and "Stopping…" or "Stop Lan Mouse",
        enabled = not stopping and not starting,
        onClick = controlService,
      }),
    }) or ui.button({
      glyph = "settings",
      variant = "ghost",
      tooltip = "Plugin settings",
      onClick = function() noctalia.openSettings() end,
    }),
  })
end

controlService = function()
  if pendingService ~= nil then
    return
  end
  local start = state.serviceActive ~= true
  local nonce = sendCommand({ action = "control_service", start = start })
  pendingService = { targetActive = start, since = noctalia.nowMs(), n = nonce }
  busyElapsedMs = 0
  render()
end

openGui = function()
  sendCommand({ action = "open_gui" })
  isOpen = false
  panel.setNeedsFrameTick(false)
  panel.setWantsSecondTicks(false)
  panel.close()
end

local function toggle(peer)
  if pendingPeers[peer.id] ~= nil then
    return
  end
  local activate = peer.active ~= true
  local nonce = sendCommand({
    action = "toggle_peer",
    peerId = peer.id,
    peerName = peer.hostname,
    activate = activate,
  })
  pendingPeers[peer.id] = { targetActive = activate, since = noctalia.nowMs(), n = nonce }
  busyElapsedMs = 0
  render()
end

local function peerList()
  local peers = state.peers or {}
  local rows = {}
  if #peers == 0 then
    table.insert(rows, ui.label({
      text = "No peers configured",
      fontSize = 12,
      color = "on_surface_variant",
    }))
  else
    for _, peer in ipairs(peers) do
      local remoteLabel = peer.connected and "Connected" or "Disconnected"
      local remoteColor = peer.connected and "primary" or "on_surface_variant"
      local pendingEntry = pendingPeers[peer.id]
      local peerPending = pendingEntry ~= nil
      local peerActive = peerPending and pendingEntry.targetActive or (peer.active == true)
      local buttonText = peerPending and (pendingEntry.targetActive and "Enabling…" or "Disabling…") or nil
      if not peerPending and not peerActive then
        buttonText = "Enable"
      end
      table.insert(rows, ui.column({
        key = "peer-" .. tostring(peer.id),
        gap = 7,
        padding = 8,
        fill = "surface_container/0.5",
        radius = 8,
      }, {
        ui.row({ gap = 8, align = "center" }, {
          ui.glyph({
            name = peerActive and "plug-connected" or "plug",
            size = 15,
            color = peerActive and "primary" or "on_surface_variant",
          }),
          ui.label({ text = peer.hostname, fontSize = 13, maxLines = 1, flexGrow = 1 }),
          ui.box({ width = 6, height = 6, radius = 3, fill = remoteColor }),
          ui.label({ text = remoteLabel, fontSize = 10, color = remoteColor, maxLines = 1 }),
        }),
        ui.row({ gap = 6, align = "center" }, {
          ui.label({ text = "Position", fontSize = 10, color = "on_surface_variant" }),
          ui.label({ text = peer.position, fontSize = 11, flexGrow = 1 }),
          ui.button({
            text = buttonText,
            glyph = peerPending and busyGlyph() or (peerActive and "plug-off" or nil),
            tooltip = peerActive and "Disable" or "Enable",
            variant = peerActive and "outline" or "primary",
            enabled = not peerPending,
            onClick = function() toggle(peer) end,
          }),
        }),
      }))
    end
  end
  return ui.column({ gap = 8 }, rows)
end

local function stoppedContent()
  local starting = pendingService ~= nil and pendingService.targetActive == true
  local busy = pendingService ~= nil
  return ui.column({ gap = 14, paddingV = 8, align = "center", justify = "center" }, {
    ui.button({
      text = starting and "Starting…" or "Start Lan Mouse",
      glyph = starting and busyGlyph() or "player-play",
      variant = "primary",
      enabled = not busy,
      onClick = controlService,
    }),
    ui.button({
      text = "Open Lan Mouse",
      variant = "outline",
      onClick = openGui,
    }),
  })
end

local function runningContent()
  return ui.column({ gap = 8 }, {
    ui.label({ text = "Peers", fontSize = 13, fontWeight = "bold" }),
    peerList(),
  })
end

render = function()
  if not isOpen then
    return
  end
  syncTickers()
  panel.render(ui.column({
    gap = 10,
    padding = PANEL_PADDING,
    flexGrow = 1,
  }, {
    header(),
    ui.separator({}),
    state.serviceActive and runningContent() or stoppedContent(),
  }))
end

noctalia.state.watch(STATUS_KEY, function(value)
  if type(value) ~= "table" then
    return
  end
  state = value
  if pendingService and (state.serviceActive == true) == pendingService.targetActive then
    pendingService = nil
  end
  if next(pendingPeers) ~= nil then
    local byId = {}
    for _, peer in ipairs(state.peers or {}) do
      byId[peer.id] = peer
    end
    for id, entry in pairs(pendingPeers) do
      local peer = byId[id]
      if not peer or (peer.active == true) == entry.targetActive then
        pendingPeers[id] = nil
      end
    end
  end
  render()
end)

noctalia.state.watch(ACTION_KEY, function(value)
  if type(value) ~= "table" then
    return
  end
  local changed = false
  if value.action == "control_service" and pendingService and value.n == pendingService.n and not value.ok then
    pendingService = nil
    changed = true
  elseif value.action == "toggle_peer" and value.peerId ~= nil then
    local entry = pendingPeers[value.peerId]
    if entry and value.n == entry.n and not value.ok then
      pendingPeers[value.peerId] = nil
      changed = true
    end
  end
  if changed then
    render()
  end
end)

function onOpen(_context)
  isOpen = true
  state = noctalia.state.get(STATUS_KEY) or state
  expirePending(noctalia.nowMs())
  render()
end

function onClose()
  isOpen = false
  panel.setNeedsFrameTick(false)
  panel.setWantsSecondTicks(false)
end

function onConfigChanged()
  render()
end

function update()
  if not isOpen or not anyBusy() then
    panel.setWantsSecondTicks(false)
    return
  end
  if expirePending(noctalia.nowMs()) then
    render()
  end
end

function onFrameTick(deltaMs)
  if not isOpen or not anyBusy() or not animationsEnabled() then
    syncTickers()
    return
  end
  local expired = expirePending(noctalia.nowMs())
  if not anyBusy() then
    render()
    return
  end
  busyElapsedMs += tonumber(deltaMs) or SPIN_STEP_MS
  if busyElapsedMs >= SPIN_STEP_MS or expired then
    busyElapsedMs = busyElapsedMs % SPIN_STEP_MS
    busyRotation = (busyRotation + SPIN_DEG_STEP) % 360
    render()
  end
end
