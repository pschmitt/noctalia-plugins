--!nonstrict
-- Show the return action only for confirmed incoming input in the local
-- daemon snapshot. The service runs the host helper to release input.

local STATUS_KEY = "lan_mouse_status"
local COMMAND_KEY = "lan_mouse_cmd"
local ACTION_KEY = "lan_mouse_action"

local state = noctalia.state.get(STATUS_KEY) or { serviceActive = false, incoming = false, incomingFrom = nil }
local pendingNonce = nil
local commandNonce = 0

local render

local function onGoBack()
  if pendingNonce ~= nil then
    return
  end
  commandNonce += 1
  local nonce = noctalia.nowMs() + commandNonce
  pendingNonce = nonce
  render()
  noctalia.state.set(COMMAND_KEY, { n = nonce, action = "go_back" })
end

render = function()
  local renderer = desktopWidget or barWidget
  if renderer == nil then
    return
  end

  -- Always commit the *same* row node (same type/props) and toggle its own
  -- `visible` prop, rather than swapping between two differently-shaped
  -- trees, and empty children while hidden.
  local visible = state.serviceActive == true and state.controlKnown == true and state.incoming == true
  local pending = pendingNonce ~= nil
  renderer.render(ui.row({
    gap = 6,
    align = "center",
    padding = 8,
    fill = "surface_container/0.4",
    radius = 12,
    visible = visible,
    onClick = onGoBack,
  }, visible and {
    ui.glyph({ name = "mouse", size = 14, color = "on_surface_variant" }),
    ui.label({
      text = pending and "Bringing back…" or ("Bring input back" .. (state.incomingFrom and (" (" .. state.incomingFrom .. ")") or "")),
      fontSize = 11,
      color = "on_surface_variant",
    }),
  } or {}))
end

noctalia.state.watch(STATUS_KEY, function(value)
  if type(value) ~= "table" then
    return
  end
  state = value
  if pendingNonce ~= nil and (not state.serviceActive or not state.incoming) then
    pendingNonce = nil
  end
  render()
end)

noctalia.state.watch(ACTION_KEY, function(value)
  if type(value) == "table" and value.action == "go_back" and pendingNonce ~= nil and value.n == pendingNonce then
    pendingNonce = nil
    render()
  end
end)

render()
