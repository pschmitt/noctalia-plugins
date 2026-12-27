--!nonstrict

local STATE_KEY = "mickey_input_state"
local COMMAND_KEY = "mickey_command"
local ACTION_KEY = "mickey_action"
local FRAME_STEP_MS = 33

local input = noctalia.state.get(STATE_KEY) or { mode = "local" }
local phase = "idle"
local elapsed = 0
local frameAccum = 0
local plateauSettled = false
local commandNonce = 0
local pendingNonce = nil
local render

local function animationsEnabled()
  return noctalia.getConfig("animations_enabled") ~= false
end

local function setPhase(nextPhase)
  phase = nextPhase
  elapsed = 0
  frameAccum = 0
  plateauSettled = false
  if nextPhase ~= "recalling" then
    pendingNonce = nil
  end
  desktopWidget.setNeedsFrameTick(animationsEnabled() and (phase == "recalling" or phase == "returned"))
  render()
end

local function recall()
  if input.mode ~= "recallable" or phase == "recalling" then
    return
  end

  commandNonce += 1
  local nonce = noctalia.nowMs() + commandNonce
  pendingNonce = nonce
  setPhase("recalling")
  noctalia.state.set(COMMAND_KEY, { n = nonce, action = "recall" })
end

render = function()
  local returned = phase == "returned"
  -- Only this PC's own input on another computer can be brought back. While
  -- another computer is in use with its own input ("away"), this PC's pointer
  -- is still here, so there is nothing to show.
  if input.mode ~= "recallable" and not returned then
    desktopWidget.setVisible(false)
    return
  end

  local pending = phase == "recalling"
  local failed = phase == "failed"
  local animated = animationsEnabled()
  local fade = if returned and animated then math.clamp((650 - elapsed) / 180, 0, 1) else 1
  local destination = input.destination and "On " .. input.destination or "On another computer"
  local children = {
    ui.image({ path = "mickey.png", width = 32, height = 32, fit = "contain" }),
    ui.column({ gap = 2, align = "start" }, {
      ui.label({
        text = if returned then "Input is back" else "Input away",
        fontSize = 12,
        fontWeight = "semibold",
        color = "on_surface",
      }),
      ui.label({
        text = destination,
        visible = not returned,
        fontSize = 10,
        maxWidth = 165,
        maxLines = 1,
        color = "on_surface_variant",
      }),
    }),
  }

  if returned then
    table.insert(children, ui.glyph({
      name = "check",
      size = 18,
      color = "primary",
      scale = if animated then 1 + 0.15 * math.sin(math.pi * math.clamp(elapsed / 220, 0, 1)) else 1,
    }))
  elseif input.mode == "recallable" then
    table.insert(children, ui.row({
      paddingH = 10,
      paddingV = 7,
      gap = 6,
      align = "center",
      radius = 11,
      fill = "primary_container",
      onClick = recall,
    }, {
      ui.glyph({
        name = "arrow-left",
        size = 12,
        color = "on_primary_container",
        translateX = if pending and animated then -2 * (1 - math.cos(elapsed * math.pi / 180)) else 0,
      }),
      ui.label({
        text = if pending then "Bringing back…" elseif failed then "Try again" else "Bring back",
        fontSize = 10,
        fontWeight = "semibold",
        color = "on_primary_container",
      }),
    }))
  end

  desktopWidget.render(ui.row({
    gap = 12,
    opacity = fade,
    translateY = 4 * (1 - fade),
    align = "center",
    paddingH = 12,
    paddingV = 9,
    radius = 18,
    fill = "surface_container",
    border = "outline_variant",
    borderWidth = 1,
  }, children))
  desktopWidget.setVisible(true)
end

noctalia.state.watch(STATE_KEY, function(value)
  input = value or { mode = "local" }
  if phase == "recalling" and input.mode == "local" then
    if input.connected and animationsEnabled() then
      setPhase("returned")
    else
      setPhase("idle")
    end
  elseif (phase == "returned" and input.mode ~= "local")
      or (phase == "failed" and input.mode ~= "recallable") then
    setPhase("idle")
  else
    render()
  end
end)

noctalia.state.watch(ACTION_KEY, function(value)
  if type(value) ~= "table" or value.action ~= "recall" then
    return
  end
  if phase == "recalling" and pendingNonce ~= nil and value.n == pendingNonce and not value.ok then
    setPhase("failed")
  end
end)

function onConfigChanged()
  if not animationsEnabled() and phase == "returned" then
    setPhase("idle")
    return
  end
  desktopWidget.setNeedsFrameTick(animationsEnabled() and (phase == "recalling" or phase == "returned"))
  render()
end

function onFrameTick(deltaMs)
  if not animationsEnabled() or (phase ~= "recalling" and phase ~= "returned") then
    desktopWidget.setNeedsFrameTick(false)
    return
  end
  local dt = tonumber(deltaMs) or 0
  elapsed += dt
  if phase == "returned" then
    if elapsed >= 650 then
      setPhase("idle")
      return
    end
    -- Skip redundant renders during the static 220..470 ms plateau.
    if elapsed >= 220 and elapsed < 470 then
      if not plateauSettled then
        plateauSettled = true
        frameAccum = 0
        render()
      end
      return
    end
    frameAccum += dt
    if frameAccum >= FRAME_STEP_MS then
      frameAccum = frameAccum % FRAME_STEP_MS
      render()
    end
  elseif phase == "recalling" then
    if elapsed >= 3200 then
      setPhase(if input.mode == "recallable" then "failed" else "idle")
      return
    end
    frameAccum += dt
    if frameAccum >= FRAME_STEP_MS then
      frameAccum = frameAccum % FRAME_STEP_MS
      render()
    end
  end
end

render()
